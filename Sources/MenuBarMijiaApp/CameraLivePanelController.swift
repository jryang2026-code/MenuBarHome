import AppKit
import AVFoundation
import AVKit
import MijiaCore
import Observation
import os
import SwiftUI

// MARK: - Floating Live Camera Window Controller (#97)

/// Borderless, resizable floating `NSPanel` that stays visible across Spaces and full-screen apps.
final class CameraFloatingPanel: NSPanel {
    var onCancel: (() -> Void)?

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    override func cancelOperation(_ sender: Any?) {
        onCancel?()
    }

    /// A nonactivating panel ignores the click that would make it key, so the first click on
    /// the close button never reached the SwiftUI action.
    override func sendEvent(_ event: NSEvent) {
        if event.type == .leftMouseDown {
            if !isKeyWindow {
                makeKey()
            }
        }
        super.sendEvent(event)
    }
}

extension CameraWindowFrame {
    init(_ rect: NSRect) {
        self.init(x: rect.origin.x, y: rect.origin.y, width: rect.size.width, height: rect.size.height)
    }

    var nsRect: NSRect {
        NSRect(x: x, y: y, width: width, height: height)
    }
}

@Observable
@MainActor
public final class CameraLivePanelController: NSObject, NSWindowDelegate {
    public static let shared = CameraLivePanelController()

    public static let compactSize = NSSize(
        width: CameraLivePanelMetrics.compactWidth,
        height: CameraLivePanelMetrics.compactHeight
    )
    public static let expandedSize = NSSize(width: 640, height: 420)
    private static let frameStorageKey = "camera_live_panel_frame_v1"

    public internal(set) var activeDeviceId: String?
    public internal(set) var streamSource: CameraStreamSource?
    public private(set) var isLoadingStream = false
    public private(set) var errorMessage: String?
    public private(set) var snapshotImage: NSImage?
    enum SnapshotFrameStatus: Equatable {
        case waiting
        case live
        case unavailable(lastReceivedAt: Date?)
    }
    private(set) var snapshotFrameStatus: SnapshotFrameStatus = .waiting
    public var isPinnedOnTop = true {
        didSet { syncWindowLevel() }
    }
    /// Rotation is a mounting preference per camera, so switching cameras keeps each one upright.
    public private(set) var videoRotations: [String: Int] = [:]
    /// Audio-capable streams (HLS) always start muted; sound is an explicit listen-only opt-in
    /// with microphone capture disabled (#445).
    public var isMuted = true
    /// Detected from the active stream without an extra network call (`nil` while probing).
    public private(set) var detectedAudioTrack: Bool?
    public var isExpandedSize = true
    /// The window fills the screen's visible frame until the user restores it.
    public private(set) var isMaximized = false
    private var frameBeforeMaximize: NSRect?
    public var isShowingURLConfig = false
    public var customURLInput = ""

    /// Shown inside the picture when the user asks why the video-only stream has no mute control.
    public internal(set) var videoOnlyNotice: String?
    var videoOnlyNoticeTask: Task<Void, Never>?

    /// Fixed clock for deterministic previews; nil in production.
    var demoTimestampOverride: Date?

    /// Disabled in unit tests so opening the camera panel does not steal focus from the terminal.
    public var presentsActively = true

    weak var store: HomeStore?
    private(set) var panelWindow: CameraFloatingPanel?
    var sharingPrivacy: ScreenSharingPrivacy = .shared
    private var resolveTask: Task<Void, Never>?
    private var cancelledResolveTask: Task<Void, Never>?
    private(set) var snapshotLoopTask: Task<Void, Never>?
    private var snapshotExpiryTask: Task<Void, Never>?
    @ObservationIgnored private var lastSnapshotFrameReceivedAt: Date?
    private var streamLoopGeneration: UInt64 = 0
    private var mjpegSession: URLSession?
    private(set) var closeReleaseTask: Task<Void, Never>?
    private var closeReleaseGeneration = 0
    private var pendingStopTasks: [String: Task<Void, Never>] = [:]
    private var pendingStopGenerations: [String: Int] = [:]
    private var activeCameraEntityID: String?
    var mjpegStableWindow: Duration = .seconds(10)
    var mjpegStallTimeout: Duration = .seconds(15)
    var mjpegWatchdogInterval: Duration = .seconds(1)
    var mjpegRetryBackoff: Duration = .milliseconds(900)
    var mjpegMaxAttempts = 4
    var mjpegMaxReconnects = 6
    var terminationTimeout: Duration = .seconds(3)
    /// Test seam for the quit timeout. Production sleeps for `terminationTimeout`.
    var terminationSleep: @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    /// Remembered window frame. Tests pass a private suite so parallel runs do not share one key.
    var frameDefaults: UserDefaults = .standard
    var consumeMJPEGOverride: (@MainActor (URL, @escaping @MainActor (NSImage) -> Void) async -> Void)?
    var fetchSnapshotFrameOverride: (@MainActor (URL) async -> NSImage?)?
    var snapshotExpirySleep: @MainActor (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    var pendingStopCount: Int { pendingStopTasks.count }
    private(set) var terminationTask: Task<Void, Never>?
    private var isClosing = false
    private(set) var streamAllowsLoopback = false
    private let mjpegSessionLock = OSAllocatedUnfairLock<URLSession?>(initialState: nil)
    private let snapshotSession: URLSession = {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.connectionProxyDictionary = [:]
        cfg.timeoutIntervalForRequest = 6
        cfg.waitsForConnectivity = false
        return URLSession(configuration: cfg, delegate: HARedirectBlockingDelegate.shared, delegateQueue: nil)
    }()

    override init() {
        super.init()
    }

    deinit {
        let lingeringMJPEG = mjpegSessionLock.withLock { session -> URLSession? in
            let current = session
            session = nil
            return current
        }
        lingeringMJPEG?.invalidateAndCancel()
        snapshotSession.invalidateAndCancel()
    }

    public func install(with store: HomeStore) {
        self.store = store
        store.onOpenCameraLiveView = { [weak self] device in
            self?.present(device: device)
        }
        store.onMiAccountDisabled = { [weak self] _, deviceIds in
            self?.tearDownDevices(deviceIds)
        }
        store.onHAConnectionDisabled = { [weak self] deviceIds in
            self?.tearDownDevices(deviceIds)
        }
    }

    func tearDownDevices(_ deviceIds: Set<String>) {
        guard !deviceIds.isEmpty else { return }
        for id in deviceIds {
            pendingStopTasks.removeValue(forKey: id)?.cancel()
            pendingStopGenerations.removeValue(forKey: id)
        }
        if let active = activeDeviceId, deviceIds.contains(active) {
            closePanel()
            activeDeviceId = nil
            activeCameraEntityID = nil
        }
    }

    public var isVisible: Bool {
        panelWindow?.isVisible == true
    }

    public var currentDevice: SmartDevice? {
        guard let id = activeDeviceId else { return nil }
        return store?.devices.first(where: { $0.id == id })
    }

    private static func cameraEntityID(for device: SmartDevice) -> String? {
        guard case .camera(let spec) = device.kind else { return nil }
        return spec.entityId
    }

    /// A backend handoff can change the entity id while the canonical device id stays the same.
    public func handleCameraEntityChange(_ entityID: String?) {
        guard let entityID, entityID != activeCameraEntityID else { return }
        reloadStream()
    }

    public func present(device: SmartDevice) {
        guard let store else { return }
        guard case .camera(let spec) = device.kind, spec.supportsLiveView else { return }
        guard device.isOnline else {
            store.showToast(
                L10n.tr("\(device.name) 当前离线", "\(device.name) is offline"),
                isError: true
            )
            return
        }
        closeReleaseGeneration &+= 1
        closeReleaseTask?.cancel()
        closeReleaseTask = nil

        let previousDeviceId = activeDeviceId
        let canReuseHotStream = (
            previousDeviceId == device.id
            && errorMessage == nil
            && (streamSource != nil || isLoadingStream)
        )
        if let previousDeviceId, !canReuseHotStream {
            stopStreamTasks()
            if previousDeviceId != device.id {
                scheduleStopCameraStream(for: previousDeviceId)
            }
            isMuted = true
            detectedAudioTrack = nil
        }

        activeDeviceId = device.id
        activeCameraEntityID = Self.cameraEntityID(for: device)
        customURLInput = store.cameraCustomStreamURL(for: device.id) ?? ""
        isShowingURLConfig = false

        if let existing = panelWindow, !sharingPrivacy.windowMatchesPreference(existing) {
            existing.orderOut(nil)
            existing.contentView = nil
            panelWindow = nil
        }
        let panel = panelWindow ?? makePanel(sharingPrivacy: sharingPrivacy)
        panelWindow = panel
        panel.appearance = MenuBarPanelController.preferredAppearance()
        if !(panel.contentView is NSHostingView<CameraLivePanelView>) {
            let hosting = NSHostingView(rootView: CameraLivePanelView(controller: self, store: store))
            hosting.frame = NSRect(origin: .zero, size: panel.frame.size)
            hosting.autoresizingMask = [.width, .height]
            hosting.wantsLayer = true
            hosting.layer?.cornerRadius = 14
            hosting.layer?.masksToBounds = true
            panel.contentView = hosting
        }
        syncWindowLevel()
        if !panel.isVisible {
            let initialSize = isExpandedSize ? Self.expandedSize : Self.compactSize
            panel.setFrame(initialFrame(for: initialSize), display: true)
            // The frame is no longer the maximized rect, so the flag and the saved
            // small rect leave together. Order-out does not do this: the frame is unchanged.
            isMaximized = false
            frameBeforeMaximize = nil
        }
        if presentsActively {
            panel.alphaValue = 1
            panel.hasShadow = true
            panel.orderFrontRegardless()
        } else {
            panel.alphaValue = 0
            panel.hasShadow = false
            panel.orderFront(nil)
        }
        if !canReuseHotStream {
            reloadStream()
        }
    }

    public func closePanel() {
        closePanel(releasingStreams: true)
    }

    private func closePanel(releasingStreams: Bool) {
        guard !isClosing else { return }
        isClosing = true
        defer { isClosing = false }

        closeReleaseTask?.cancel()
        setURLFieldActive(false)
        storePanelFrame()
        isMaximized = false
        frameBeforeMaximize = nil
        closeReleaseGeneration &+= 1
        let releaseGeneration = closeReleaseGeneration
        let closingDeviceId = activeDeviceId
        let store = self.store
        stopStreamTasks()
        isMuted = true
        panelWindow?.orderOut(nil)
        panelWindow?.contentView = nil

        guard releasingStreams else {
            closeReleaseTask = nil
            return
        }
        closeReleaseTask = Task { @MainActor [weak self] in
            guard let store, let closingDeviceId else {
                if self?.closeReleaseGeneration == releaseGeneration {
                    self?.closeReleaseTask = nil
                }
                return
            }
            guard let self else { return }
            let generationMatches = self.closeReleaseGeneration == releaseGeneration
            if CameraCloseRelease.shouldStop(
                deviceID: closingDeviceId,
                activeDeviceID: self.activeDeviceId,
                generationMatches: generationMatches
            ) {
                await store.stopCameraStream(for: closingDeviceId)
            }
            if self.closeReleaseGeneration == releaseGeneration {
                self.closeReleaseTask = nil
            }
        }
    }

    public var needsAsyncTerminationCleanup: Bool {
        activeDeviceId != nil
            || closeReleaseTask != nil
            || !pendingStopTasks.isEmpty
    }

    public func prepareForTermination(
        onComplete: (@MainActor () -> Void)? = nil
    ) -> NSApplication.TerminateReply {
        guard needsAsyncTerminationCleanup else {
            return .terminateNow
        }
        var didComplete = false
        let completeOnce: @MainActor () -> Void = {
            guard !didComplete else { return }
            didComplete = true
            onComplete?()
        }
        terminationTask?.cancel()
        terminationTask = Task<Void, Never> { @MainActor [weak self] in
            guard let self else {
                completeOnce()
                return
            }
            await self.shutdownForTermination()
            completeOnce()
        }
        return .terminateLater
    }

    public func handleApplicationWillTerminate() {
        _ = prepareForTermination()
    }

    public func shutdownForTermination() async {
        let previousCloseTask = closeReleaseTask
        let pendingTasks = Array(pendingStopTasks.values)
        let closingDeviceId = activeDeviceId
        let store = self.store
        closePanel()
        activeDeviceId = nil
        let currentCloseTask = closeReleaseTask
        closeReleaseTask = nil
        pendingStopTasks.removeAll()

        let timeout = terminationTimeout
        let sleep = terminationSleep
        let (raceStream, raceContinuation) = AsyncStream<Void>.makeStream()
        let drainTask = Task<Void, Never> { @MainActor in
            await previousCloseTask?.value
            await currentCloseTask?.value
            for pendingTask in pendingTasks {
                await pendingTask.value
            }
            if let store, let closingDeviceId {
                await store.stopCameraStream(for: closingDeviceId)
            }
            raceContinuation.yield()
            raceContinuation.finish()
        }
        let timeoutTask = Task<Void, Never> {
            try? await sleep(timeout)
            raceContinuation.yield()
            raceContinuation.finish()
        }
        for await _ in raceStream {
            break
        }
        timeoutTask.cancel()
        drainTask.cancel()
        previousCloseTask?.cancel()
        currentCloseTask?.cancel()
        for pendingTask in pendingTasks {
            pendingTask.cancel()
        }
        closeReleaseTask = nil
    }

    /// `snapshotImage`, `isLoadingStream`, and `errorMessage` are `private(set)`, so the
    /// preview seam in the other file cannot assign them itself.
    func setViewportPreview(isLoading: Bool, errorText: String?) {
        snapshotImage = nil
        isLoadingStream = isLoading
        errorMessage = errorText
    }

    private func stopStreamTasks() {
        videoOnlyNoticeTask?.cancel()
        videoOnlyNoticeTask = nil
        videoOnlyNotice = nil
        if let resolveTask {
            resolveTask.cancel()
            cancelledResolveTask = resolveTask
            self.resolveTask = nil
        }
        snapshotLoopTask?.cancel()
        snapshotLoopTask = nil
        snapshotExpiryTask?.cancel()
        snapshotExpiryTask = nil
        lastSnapshotFrameReceivedAt = nil
        snapshotFrameStatus = .waiting
        streamLoopGeneration &+= 1
        setMJPEGSession(nil)
        detectedAudioTrack = nil
        snapshotImage = nil
        streamSource = nil
        streamAllowsLoopback = false
        isLoadingStream = false
    }

    func storePanelFrame() {
        guard let panel = panelWindow else { return }
        let frame = CameraWindowFrames.frameToRemember(
            isMaximized: isMaximized,
            saved: frameBeforeMaximize.map { CameraWindowFrame($0) },
            current: CameraWindowFrame(panel.frame)
        )
        guard let frame else { return }
        frameDefaults.set(NSStringFromRect(frame.nsRect), forKey: Self.frameStorageKey)
    }

    private func scheduleStopCameraStream(for deviceID: String) {
        guard let store else { return }
        let prior = pendingStopTasks[deviceID]
        let generation = (pendingStopGenerations[deviceID] ?? 0) &+ 1
        pendingStopGenerations[deviceID] = generation
        pendingStopTasks[deviceID] = Task { @MainActor [weak self] in
            await prior?.value
            await store.stopCameraStream(for: deviceID)
            if self?.pendingStopGenerations[deviceID] == generation {
                self?.pendingStopTasks.removeValue(forKey: deviceID)
            }
        }
    }

    var currentAudioStatus: CameraLiveAudioStatus {
        CameraLiveAudioStatus(
            streamSource: streamSource,
            detectedAudioTrack: detectedAudioTrack,
            isMuted: isMuted
        )
    }

    func updateActiveStreamAudioAvailable(_ available: Bool?) {
        detectedAudioTrack = available
    }

    public func toggleMute() {
        isMuted.toggle()
    }

    public func togglePinnedOnTop() {
        isPinnedOnTop.toggle()
    }

    public func userReloadStream() {
        reloadStream()
    }

    public func showVideoOnlyNotice() {
        videoOnlyNotice = L10n.tr(
            "此画面流仅传输视频，没有音轨（MJPEG、抓拍及无音轨流仅支持画面）",
            "This stream is video only and has no audio track (MJPEG, snapshots, and video-only streams have no sound)"
        )
        videoOnlyNoticeTask?.cancel()
        videoOnlyNoticeTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(4))
            guard !Task.isCancelled else { return }
            self?.videoOnlyNotice = nil
        }
    }

    public func videoRotation(for deviceID: String?) -> Int {
        guard let deviceID else { return 0 }
        return videoRotations[deviceID] ?? 0
    }

    public func rotateVideo() {
        guard let deviceID = activeDeviceId else { return }
        videoRotations[deviceID] = CameraVideoRotation.next(videoRotations[deviceID] ?? 0)
    }

    public func toggleExpandedSize() {
        guard let panel = panelWindow else {
            isMaximized = false
            frameBeforeMaximize = nil
            isExpandedSize.toggle()
            return
        }
        let anchor = CameraWindowFrames.anchorBeforeSizeToggle(
            isMaximized: isMaximized,
            saved: frameBeforeMaximize.map { CameraWindowFrame($0) },
            current: CameraWindowFrame(panel.frame)
        )
        isMaximized = false
        frameBeforeMaximize = nil
        isExpandedSize.toggle()
        let targetSize = isExpandedSize ? Self.expandedSize : Self.compactSize
        let newOrigin = NSPoint(
            x: anchor.x + anchor.width - targetSize.width,
            y: anchor.y + anchor.height - targetSize.height
        )
        let screenFrame = (panel.screen ?? NSScreen.main)?.visibleFrame
            ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let clampedX = min(max(newOrigin.x, screenFrame.minX + 12), screenFrame.maxX - targetSize.width - 12)
        let clampedY = min(max(newOrigin.y, screenFrame.minY + 12), screenFrame.maxY - targetSize.height - 12)
        let nextFrame = NSRect(origin: NSPoint(x: clampedX, y: clampedY), size: targetSize)
        panel.setFrame(nextFrame, display: true, animate: presentsActively)
    }

    public func toggleMaximized() {
        guard let panel = panelWindow else { return }
        if isMaximized {
            if let frameBeforeMaximize {
                panel.setFrame(frameBeforeMaximize, display: true, animate: presentsActively)
            }
            isMaximized = false
            frameBeforeMaximize = nil
            return
        }
        guard let screen = panel.screen ?? NSScreen.main else { return }
        frameBeforeMaximize = panel.frame
        panel.setFrame(screen.visibleFrame, display: true, animate: presentsActively)
        isMaximized = true
    }

    public func setURLFieldActive(_ active: Bool) {
        if active, presentsActively {
            panelWindow?.makeKeyAndOrderFront(nil)
            NSApp.activate()
        }
    }

    public func saveCustomStreamURL() {
        guard let store, store.supportsCustomCameraStreams, let id = activeDeviceId else { return }
        store.setCameraCustomStreamURL(customURLInput, for: id)
        isShowingURLConfig = false
        setURLFieldActive(false)
        reloadStream()
    }

    public func clearCustomStreamURL() {
        guard let store, store.supportsCustomCameraStreams, let id = activeDeviceId else { return }
        customURLInput = ""
        store.setCameraCustomStreamURL(nil, for: id)
        isShowingURLConfig = false
        setURLFieldActive(false)
        reloadStream()
    }

    public func reloadStream(preservingMute: Bool = false) {
        if !preservingMute {
            isMuted = true
        }
        stopStreamTasks()
        errorMessage = nil

        guard let store, let device = currentDevice, case .camera(let spec) = device.kind, spec.supportsLiveView else {
            return
        }
        activeCameraEntityID = spec.entityId
        guard spec.isOn else {
            scheduleStopCameraStream(for: device.id)
            return
        }

        isLoadingStream = true
        let deviceId = device.id
        let priorResolveTask = cancelledResolveTask
        cancelledResolveTask = nil
        resolveTask = Task { @MainActor [weak self] in
            await priorResolveTask?.value
            guard let self else { return }
            await self.closeReleaseTask?.value
            await self.pendingStopTasks[deviceId]?.value
            guard !Task.isCancelled, self.activeDeviceId == deviceId else { return }
            do {
                let resolved = try await store.resolveCameraStream(for: deviceId)
                guard !Task.isCancelled, self.activeDeviceId == deviceId else { return }
                let allowsLoopback: Bool
                switch resolved {
                case .hls(let url), .mjpeg(let url), .snapshot(let url):
                    allowsLoopback = try await self.validatePlaybackURL(url, for: deviceId)
                case .demo:
                    allowsLoopback = false
                }
                guard !Task.isCancelled, self.activeDeviceId == deviceId else { return }
                self.streamAllowsLoopback = allowsLoopback
                self.streamSource = resolved
                self.isLoadingStream = false
                switch resolved {
                case .snapshot(let url):
                    self.startSnapshotLoop(url: url, deviceId: deviceId)
                case .mjpeg(let url):
                    self.startMJPEGStream(url: url, deviceId: deviceId)
                case .hls, .demo:
                    break
                }
            } catch {
                guard !Task.isCancelled, self.activeDeviceId == deviceId else { return }
                self.isLoadingStream = false
                self.errorMessage = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            }
        }
    }

    private func startSnapshotLoop(url: URL, deviceId targetDeviceID: String) {
        snapshotLoopTask?.cancel()
        streamLoopGeneration &+= 1
        let loopGeneration = streamLoopGeneration
        armSnapshotExpiry(generation: loopGeneration, deviceID: targetDeviceID)
        snapshotLoopTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let pollInterval: Duration = .milliseconds(900)
            let maximumRetryDelay: Duration = .seconds(10)
            var nextPollDelay = pollInterval
            while !Task.isCancelled,
                  self.isVisible,
                  self.streamLoopGeneration == loopGeneration,
                  self.activeDeviceId == targetDeviceID {
                let img: NSImage?
                if let override = self.fetchSnapshotFrameOverride {
                    img = await override(url)
                } else {
                    img = await self.fetchSnapshotFrame(from: url, for: targetDeviceID)
                }
                guard !Task.isCancelled,
                      self.streamLoopGeneration == loopGeneration,
                      self.activeDeviceId == targetDeviceID else { return }
                if let img {
                    self.snapshotImage = img
                    self.lastSnapshotFrameReceivedAt = Date()
                    if self.snapshotFrameStatus != .live { self.snapshotFrameStatus = .live }
                    self.armSnapshotExpiry(generation: loopGeneration, deviceID: targetDeviceID)
                    nextPollDelay = pollInterval
                }
                try? await Task.sleep(for: nextPollDelay)
                if img == nil { nextPollDelay = min(nextPollDelay * 2, maximumRetryDelay) }
            }
        }
    }

    // The expiry runs independently of a fetch so an in-flight request cannot leave the old
    // frame marked live. Use a monotonic sleep; the wall clock is only used for the label.
    private func armSnapshotExpiry(generation: UInt64, deviceID: String) {
        snapshotExpiryTask?.cancel()
        let sleep = snapshotExpirySleep
        snapshotExpiryTask = Task { @MainActor [weak self] in
            guard !Task.isCancelled else { return }
            do {
                try await sleep(.seconds(6))
            } catch {
                return
            }
            guard !Task.isCancelled,
                  let self,
                  self.streamLoopGeneration == generation,
                  self.activeDeviceId == deviceID else { return }
            self.snapshotExpiryTask = nil
            self.snapshotFrameStatus = .unavailable(lastReceivedAt: self.lastSnapshotFrameReceivedAt)
        }
    }

    private func startMJPEGStream(url: URL, deviceId targetDeviceID: String) {
        snapshotLoopTask?.cancel()
        streamLoopGeneration &+= 1
        let loopGeneration = streamLoopGeneration
        snapshotLoopTask = Task { @MainActor [weak self] in
            guard let self else { return }
            var attempts = 0
            var totalReconnects = 0
            while !Task.isCancelled,
                  self.streamLoopGeneration == loopGeneration,
                  self.activeDeviceId == targetDeviceID,
                  attempts < self.mjpegMaxAttempts,
                  totalReconnects < self.mjpegMaxReconnects {
                attempts += 1
                totalReconnects += 1
                let attemptStartedAt = ContinuousClock.now
                var frameCount = 0
                var firstFrameAt: ContinuousClock.Instant?
                var lastFrameAt: ContinuousClock.Instant?
                let stallTimeout = self.mjpegStallTimeout
                let pollInterval = self.mjpegWatchdogInterval
                let handleFrame: @MainActor (NSImage) -> Void = { [weak self] image in
                    guard !Task.isCancelled,
                          let self,
                          self.streamLoopGeneration == loopGeneration,
                          self.activeDeviceId == targetDeviceID else { return }
                    let now = ContinuousClock.now
                    frameCount += 1
                    if firstFrameAt == nil {
                        firstFrameAt = now
                    }
                    lastFrameAt = now
                    self.snapshotImage = image
                }
                let watchdog = Task { @MainActor [weak self] in
                    while !Task.isCancelled {
                        try? await Task.sleep(for: pollInterval)
                        guard !Task.isCancelled,
                              let self,
                              self.streamLoopGeneration == loopGeneration,
                              self.activeDeviceId == targetDeviceID else { return }
                        let reference = lastFrameAt ?? attemptStartedAt
                        if ContinuousClock.now - reference >= stallTimeout {
                            self.setMJPEGSession(nil)
                            return
                        }
                    }
                }
                var policyBlockedError: Error?
                if let override = self.consumeMJPEGOverride {
                    await override(url, handleFrame)
                } else {
                    do {
                        _ = try await self.validatePlaybackURL(url, for: targetDeviceID)
                        guard !Task.isCancelled,
                              self.streamLoopGeneration == loopGeneration,
                              self.activeDeviceId == targetDeviceID else {
                            watchdog.cancel()
                            return
                        }
                        await self.consumeMJPEGConnection(
                            url: url,
                            deviceId: targetDeviceID,
                            loopGeneration: loopGeneration,
                            onFrame: handleFrame
                        )
                    } catch {
                        if error is HAEndpointResolutionError || (error as? URLError)?.code == .badURL {
                            policyBlockedError = error
                        }
                    }
                }
                watchdog.cancel()
                guard !Task.isCancelled,
                      self.streamLoopGeneration == loopGeneration,
                      self.activeDeviceId == targetDeviceID else { return }
                if let policyBlockedError {
                    self.setMJPEGSession(nil)
                    self.snapshotImage = nil
                    self.streamSource = nil
                    self.streamAllowsLoopback = false
                    self.errorMessage = (policyBlockedError as? LocalizedError)?.errorDescription ?? policyBlockedError.localizedDescription
                    self.scheduleStopCameraStream(for: targetDeviceID)
                    return
                }
                if frameCount >= 2,
                   let firstFrameAt,
                   let lastFrameAt,
                   (lastFrameAt - firstFrameAt) >= self.mjpegStableWindow {
                    attempts = 0
                    totalReconnects = 0
                }
                try? await Task.sleep(for: self.mjpegRetryBackoff)
            }
            guard !Task.isCancelled,
                  self.streamLoopGeneration == loopGeneration,
                  self.activeDeviceId == targetDeviceID else { return }
            self.setMJPEGSession(nil)
            self.snapshotImage = nil
            self.streamSource = nil
            self.errorMessage = L10n.tr(
                "实时画面连接中断，请检查摄像机与电脑是否在同一局域网或点击重试",
                "Live stream disconnected. Check that the camera and Mac are on the same LAN, or click Retry"
            )
            self.scheduleStopCameraStream(for: targetDeviceID)
        }
    }

    public func desensitizedDiagnosticsReport() -> String {
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "dev"
        #if arch(arm64)
        let arch = "arm64"
        #else
        let arch = "x86_64"
        #endif
        let dev = currentDevice
        let backend = store.map { $0.deviceBackend(for: dev?.id ?? "").rawValue } ?? "unknown"
        let region = backend == HomeBackend.xiaomiCloud.rawValue ? (store?.miCloudRegion.rawValue ?? "cn") : "n/a"
        let model = (dev?.model ?? "").isEmpty ? "unknown" : (dev?.model ?? "unknown")
        let hasStreamEntity: Bool
        let hasSnapshotPath: Bool
        let isAwake: Bool
        if let dev, case .camera(let spec) = dev.kind {
            hasStreamEntity = !(spec.streamEntityId ?? "").isEmpty
            hasSnapshotPath = !(spec.snapshotPath ?? "").isEmpty
            isAwake = spec.isOn
        } else {
            hasStreamEntity = false
            hasSnapshotPath = false
            isAwake = false
        }
        let hasCustomURL = !(store?.cameraCustomStreamURL(for: activeDeviceId ?? "") ?? "").isEmpty
        let streamMode: String
        switch streamSource {
        case .hls?: streamMode = "hls"
        case .mjpeg?: streamMode = "mjpeg"
        case .snapshot?: streamMode = "snapshot"
        case .demo?: streamMode = "demo"
        case nil: streamMode = "none"
        }
        let audioSupport: String
        switch currentAudioStatus {
        case .audio(let muted):
            audioSupport = muted ? "hls-muted" : "hls-unmuted"
        case .hidden:
            audioSupport = streamSource == nil ? "none" : "probing"
        case .videoOnly:
            audioSupport = "video-only"
        }
        let rawError = errorMessage ?? "none"
        let redactedError = Self.redactDiagnosticsText(rawError)
        return [
            "MenuBarHome Camera Diagnostics",
            "version: \(version) (macOS \(arch))",
            "backend: \(backend) (region: \(region))",
            "camera_info: \(model)",
            "online: \(dev?.isOnline ?? false), awake: \(isAwake)",
            "stream_entity: \(hasStreamEntity), snapshot_path: \(hasSnapshotPath), custom_url: \(hasCustomURL)",
            "stream_mode: \(streamMode), audio_support: \(audioSupport)",
            "error: \(redactedError)",
        ].joined(separator: "\n")
    }

    private static let diagnosticsRedactionRules: [(NSRegularExpression, String)] = [
        (try! NSRegularExpression(pattern: #"\b\d{1,3}(?:\.\d{1,3}){3}\b"#), "<ip>"),
        (try! NSRegularExpression(pattern: #"https?://[^\s\)]+"#), "<url>"),
        (try! NSRegularExpression(pattern: #"\b[0-9a-fA-F]{16,}\b"#), "<redacted>"),
    ]

    private static func redactDiagnosticsText(_ raw: String) -> String {
        diagnosticsRedactionRules.reduce(raw) { current, rule in
            rule.0.stringByReplacingMatches(
                in: current,
                range: NSRange(location: 0, length: (current as NSString).length),
                withTemplate: rule.1
            )
        }
    }

    public func copyDesensitizedDiagnostics() {
        let report = desensitizedDiagnosticsReport()
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(report, forType: .string)
        store?.showToast(
            L10n.tr("已复制脱敏摄像机诊断报告", "Copied desensitized camera diagnostics")
        )
    }

    private func setMJPEGSession(_ session: URLSession?) {
        let previous = mjpegSession
        mjpegSession = session
        mjpegSessionLock.withLock { $0 = session }
        if let previous, previous !== session {
            previous.invalidateAndCancel()
        }
    }

    private func clearMJPEGSessionIfMatching(_ session: URLSession) {
        if mjpegSession === session {
            mjpegSession = nil
        }
        mjpegSessionLock.withLock { current in
            if current === session {
                current = nil
            }
        }
    }

    private func validatePlaybackURL(_ url: URL, for deviceId: String?) async throws -> Bool {
        let custom = deviceId.flatMap { store?.cameraCustomStreamURL(for: $0) }
        if await HAPlaintextConsent.isAllowedLoopbackStreamURL(url, customStreamURL: custom) {
            return true
        }
        try await HAPlaintextConsent.validateConnectionAddress(url)
        return false
    }

    private func consumeMJPEGConnection(
        url: URL,
        deviceId targetDeviceID: String,
        loopGeneration: UInt64,
        onFrame: @escaping @MainActor (NSImage) -> Void
    ) async {
        guard !Task.isCancelled,
              streamLoopGeneration == loopGeneration,
              activeDeviceId == targetDeviceID else { return }
        setMJPEGSession(nil)
        do {
            _ = try await validatePlaybackURL(url, for: targetDeviceID)
        } catch {
            return
        }
        guard !Task.isCancelled,
              streamLoopGeneration == loopGeneration,
              activeDeviceId == targetDeviceID else { return }
        let cfg = URLSessionConfiguration.ephemeral
        cfg.connectionProxyDictionary = [:]
        cfg.timeoutIntervalForRequest = 25
        cfg.timeoutIntervalForResource = 0
        cfg.waitsForConnectivity = false

        let resumeGuard = MJPEGContinuationGuard()
        let delegate = MJPEGStreamDelegate(
            onFrame: { image in
                Task { @MainActor in
                    onFrame(image)
                }
            },
            onComplete: { [weak self] completedSession, _ in
                completedSession.invalidateAndCancel()
                Task { @MainActor [weak self] in
                    self?.clearMJPEGSessionIfMatching(completedSession)
                }
                resumeGuard.resumeOnce()
            }
        )
        let session = URLSession(configuration: cfg, delegate: delegate, delegateQueue: nil)
        setMJPEGSession(session)
        var req = HAPlaintextConsent.authorizedURLRequest(for: url)
        req.cachePolicy = .reloadIgnoringLocalCacheData
        let task = session.dataTask(with: req)

        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                resumeGuard.install(continuation)
                task.resume()
            }
        } onCancel: {
            session.invalidateAndCancel()
            Task { @MainActor [weak self] in
                self?.clearMJPEGSessionIfMatching(session)
            }
            resumeGuard.resumeOnce()
        }
        session.invalidateAndCancel()
        clearMJPEGSessionIfMatching(session)
    }

    private func fetchSnapshotFrame(from url: URL, for deviceId: String) async -> NSImage? {
        var comps = URLComponents(url: url, resolvingAgainstBaseURL: false)
        var items = comps?.queryItems ?? []
        items.append(URLQueryItem(name: "_t", value: String(Int(Date().timeIntervalSince1970 * 1000))))
        comps?.queryItems = items
        let targetURL = comps?.url ?? url

        var req = HAPlaintextConsent.authorizedURLRequest(for: targetURL)
        req.cachePolicy = .reloadIgnoringLocalCacheData
        let isHADevice = store?.deviceBackend(for: deviceId) == .homeAssistant
        let matchesHAOrigin = store.map {
            HAPlaintextConsent.matchesServerOrigin(targetURL, serverBaseURL: $0.activeHAServerURLString)
                || HAPlaintextConsent.matchesServerOrigin(targetURL, serverBaseURL: $0.serverURLString)
        } ?? false
        let hasCustomURL = !(store?.cameraCustomStreamURL(for: deviceId) ?? "").isEmpty
        if isHADevice, !hasCustomURL, !matchesHAOrigin {
            return nil
        }
        if req.value(forHTTPHeaderField: "Authorization") == nil,
           let store, isHADevice, matchesHAOrigin,
           targetURL.query?.contains("token=") != true,
           HAPlaintextConsent.allowsToken(to: targetURL.absoluteString, defaults: store.userDefaults) {
            let token = store.loadHAToken().trimmingCharacters(in: .whitespacesAndNewlines)
            if !token.isEmpty {
                req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            }
        }
        do {
            _ = try await validatePlaybackURL(targetURL, for: deviceId.isEmpty ? nil : deviceId)
        } catch {
            return nil
        }
        guard let (data, resp) = try? await snapshotSession.data(for: req),
              let http = resp as? HTTPURLResponse,
              (200..<300).contains(http.statusCode),
              let image = NSImage(data: data) else {
            return nil
        }
        return image
    }

    func makePanel(sharingPrivacy: ScreenSharingPrivacy = .shared) -> CameraFloatingPanel {
        let panel = CameraFloatingPanel(
            contentRect: NSRect(origin: .zero, size: Self.expandedSize),
            styleMask: [.borderless, .resizable, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.isFloatingPanel = true
        panel.level = .floating
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.becomesKeyOnlyIfNeeded = true
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.isMovableByWindowBackground = true
        sharingPrivacy.register(panel)
        panel.minSize = NSSize(width: CameraLivePanelMetrics.compactWidth, height: 204)
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.delegate = self
        panel.contentView = nil
        panel.onCancel = { [weak self] in
            self?.closePanel()
        }
        return panel
    }

    private func syncWindowLevel() {
        let pinnedLevel = NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue + 1)
        guard let panel = panelWindow else { return }
        panel.isFloatingPanel = isPinnedOnTop
        panel.level = isPinnedOnTop ? pinnedLevel : .normal
        panel.collectionBehavior = isPinnedOnTop
            ? [.canJoinAllSpaces, .fullScreenAuxiliary]
            : [.managed]
    }

    private func initialFrame(for size: NSSize) -> NSRect {
        let visible = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        if let saved = frameDefaults.string(forKey: Self.frameStorageKey) {
            let rect = NSRectFromString(saved)
            if rect.width >= CameraLivePanelMetrics.compactWidth, rect.height >= 200 {
                let x = min(max(rect.minX, visible.minX + 12), visible.maxX - size.width - 12)
                let y = min(max(rect.minY, visible.minY + 12), visible.maxY - size.height - 12)
                let candidate = NSRect(origin: NSPoint(x: x, y: y), size: size)
                if let menuPanel = MenuBarPanelController.shared.panelWindow,
                   menuPanel.isVisible,
                   candidate.intersects(menuPanel.frame) {
                    let leftX = max(visible.minX + 12, menuPanel.frame.minX - size.width - 12)
                    return NSRect(origin: NSPoint(x: leftX, y: y), size: size)
                }
                return candidate
            }
        }
        if let menuPanel = MenuBarPanelController.shared.panelWindow, menuPanel.isVisible {
            let x = max(visible.minX + 12, menuPanel.frame.minX - size.width - 12)
            let y = min(max(menuPanel.frame.maxY - size.height, visible.minY + 12), visible.maxY - size.height - 12)
            return NSRect(origin: NSPoint(x: x, y: y), size: size)
        }
        let x = visible.maxX - size.width - 24
        let y = visible.maxY - size.height - 48
        return NSRect(origin: NSPoint(x: x, y: y), size: size)
    }
}

private final class MJPEGContinuationGuard: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Void, Never>?
    private var didResume = false

    func install(_ continuation: CheckedContinuation<Void, Never>) {
        lock.lock()
        if didResume {
            lock.unlock()
            continuation.resume()
        } else {
            self.continuation = continuation
            lock.unlock()
        }
    }

    func resumeOnce() {
        lock.lock()
        didResume = true
        let cont = continuation
        continuation = nil
        lock.unlock()
        cont?.resume()
    }
}

private final class MJPEGStreamDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var buffer = Data()
    private let onFrame: @Sendable (NSImage) -> Void
    private let onComplete: @Sendable (URLSession, Error?) -> Void

    init(
        onFrame: @escaping @Sendable (NSImage) -> Void,
        onComplete: @escaping @Sendable (URLSession, Error?) -> Void
    ) {
        self.onFrame = onFrame
        self.onComplete = onComplete
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        HARedirectBlockingDelegate.shared.urlSession(
            session,
            task: task,
            willPerformHTTPRedirection: response,
            newRequest: request,
            completionHandler: completionHandler
        )
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            completionHandler(.cancel)
        } else {
            completionHandler(.allow)
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        var latestImage: NSImage?
        lock.lock()
        buffer.append(data)
        let soi = Data([0xFF, 0xD8, 0xFF])
        let eoi = Data([0xFF, 0xD9])
        while let startRange = buffer.range(of: soi),
              let endRange = buffer.range(of: eoi, in: startRange.upperBound..<buffer.endIndex) {
            let frameData = buffer.subdata(in: startRange.lowerBound..<endRange.upperBound)
            buffer.removeSubrange(buffer.startIndex..<endRange.upperBound)
            if let image = NSImage(data: frameData) {
                latestImage = image
            }
        }
        if buffer.count > 4_000_000 {
            buffer.removeAll(keepingCapacity: true)
        }
        lock.unlock()
        if let latestImage {
            onFrame(latestImage)
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        onComplete(session, error)
    }
}

// MARK: - AVPlayerView Wrapper (HLS + Native macOS PiP)

struct CameraHLSPlayerView: NSViewRepresentable {
    let url: URL
    let isMuted: Bool
    var allowsLoopback: Bool = false
    var onAudioAvailabilityChanged: (@MainActor (Bool?) -> Void)? = nil

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeNSView(context: Context) -> AVPlayerView {
        let view = AVPlayerView()
        view.controlsStyle = .inline
        view.allowsPictureInPicturePlayback = true
        view.videoGravity = .resizeAspect
        context.coordinator.currentURL = url
        context.coordinator.currentAllowsLoopback = allowsLoopback
        guard let built = CameraHLSPlayerFactory.makePlayerItem(url: url, allowsLoopback: allowsLoopback) else {
            return view
        }
        let player = AVPlayer(playerItem: built.item)
        player.isMuted = isMuted
        view.player = player
        context.coordinator.observe(
            item: built.item,
            relay: built.relay,
            onAudioAvailabilityChanged: onAudioAvailabilityChanged
        )
        player.play()
        return view
    }

    func updateNSView(_ nsView: AVPlayerView, context: Context) {
        nsView.player?.isMuted = isMuted
        guard context.coordinator.currentURL != url
            || context.coordinator.currentAllowsLoopback != allowsLoopback else {
            return
        }
        context.coordinator.currentURL = url
        context.coordinator.currentAllowsLoopback = allowsLoopback
        context.coordinator.clearObservations()
        nsView.player?.pause()
        guard let built = CameraHLSPlayerFactory.makePlayerItem(url: url, allowsLoopback: allowsLoopback) else {
            nsView.player = nil
            return
        }
        let player = AVPlayer(playerItem: built.item)
        player.isMuted = isMuted
        context.coordinator.observe(
            item: built.item,
            relay: built.relay,
            onAudioAvailabilityChanged: onAudioAvailabilityChanged
        )
        nsView.player = player
        player.play()
    }

    static func dismantleNSView(_ nsView: AVPlayerView, coordinator: Coordinator) {
        coordinator.clearObservations()
        nsView.player?.pause()
        nsView.player = nil
    }

    @MainActor
    final class Coordinator {
        var currentURL: URL?
        var currentAllowsLoopback: Bool?
        private var relay: CameraHLSLoopbackRelay?
        private var statusObservation: NSKeyValueObservation?
        private var tracksObservation: NSKeyValueObservation?
        private var observationGeneration: UInt64 = 0

        func observe(
            item: AVPlayerItem,
            relay: CameraHLSLoopbackRelay?,
            onAudioAvailabilityChanged: (@MainActor (Bool?) -> Void)?
        ) {
            clearObservations()
            self.relay = relay
            observationGeneration &+= 1
            let generation = observationGeneration
            let report: @MainActor (AVPlayerItem?) -> Void = { [weak self] item in
                guard let self, self.observationGeneration == generation, let item else { return }
                let hasAudio = item.tracks.contains { $0.assetTrack?.mediaType == .audio }
                if hasAudio {
                    onAudioAvailabilityChanged?(true)
                } else if item.status == .readyToPlay || item.status == .failed || !item.tracks.isEmpty {
                    onAudioAvailabilityChanged?(false)
                } else {
                    onAudioAvailabilityChanged?(nil)
                }
            }
            tracksObservation = item.observe(\.tracks, options: [.initial, .new]) { [weak item] _, _ in
                Task { @MainActor in report(item) }
            }
            statusObservation = item.observe(\.status, options: [.initial, .new]) { [weak item] _, _ in
                Task { @MainActor in report(item) }
            }
        }

        func clearObservations() {
            observationGeneration &+= 1
            statusObservation?.invalidate()
            statusObservation = nil
            tracksObservation?.invalidate()
            tracksObservation = nil
            relay?.stop()
            relay = nil
        }
    }
}

// MARK: - Live HUD Audio Status (#29)

enum CameraVideoRotation {
    static func next(_ degrees: Int) -> Int {
        ((degrees % 360) + 360 + 90) % 360
    }

    /// A quarter turn swaps width and height; scaling by this factor keeps the picture inside
    /// the viewport instead of letting the rotated bounds clip.
    static func fitScale(degrees: Int, in size: CGSize) -> CGFloat {
        let normalized = ((degrees % 360) + 360) % 360
        guard normalized == 90 || normalized == 270, size.width > 0, size.height > 0 else {
            return 1
        }
        return min(size.width / size.height, size.height / size.width)
    }
}

/// What the live HUD can say about sound for the stream on screen (#445).
/// HLS streams expose audio only when an audio track is detected.
/// MJPEG, snapshot, demo, and video-only streams stay `.videoOnly`.
enum CameraLiveAudioStatus: Equatable {
    case hidden
    case videoOnly
    case audio(isMuted: Bool)

    init(
        streamSource: CameraStreamSource?,
        detectedAudioTrack: Bool? = nil,
        isMuted: Bool
    ) {
        switch streamSource {
        case nil:
            self = .hidden
        case .hls?:
            if detectedAudioTrack == true {
                self = .audio(isMuted: isMuted)
            } else if detectedAudioTrack == false {
                self = .videoOnly
            } else {
                self = .hidden
            }
        case .mjpeg?, .snapshot?, .demo?:
            self = .videoOnly
        }
    }
}

/// Mute toggle for an HLS stream, or the "video only" status for every frame-based source.
/// The status is clickable only to explain why there is no audio. Split from the panel so the
/// two states can be snapshotted without an AVPlayerView (#29).
struct CameraLiveAudioStatusView: View {
    let status: CameraLiveAudioStatus
    var isCompact: Bool = false
    var onExplainVideoOnly: () -> Void = {}
    let onToggleMute: () -> Void

    var body: some View {
        switch status {
        case .hidden:
            EmptyView()
        case .videoOnly:
            if isCompact {
                CameraHUDIconButton(
                    symbol: "speaker.slash",
                    isActive: false,
                    accessibilityLabel: L10n.tr("仅画面", "Video only"),
                    help: videoOnlyHelp,
                    action: onExplainVideoOnly
                )
            } else {
                Button(action: onExplainVideoOnly) {
                    videoOnlyBadge
                }
                .buttonStyle(.plain)
                .help(videoOnlyHelp)
            }
        case .audio(let isMuted):
            let muteLabel = isMuted
                ? L10n.tr("开启声音", "Unmute audio")
                : L10n.tr("关闭声音", "Mute audio")
            CameraHUDIconButton(
                symbol: isMuted ? "speaker.slash.fill" : "speaker.wave.2.fill",
                isActive: !isMuted,
                accessibilityLabel: muteLabel,
                help: muteLabel,
                action: onToggleMute
            )
            .accessibilityHint(Text(L10n.tr("仅收听摄像机声音，不开启麦克风", "Listen-only camera audio; microphone remains off")))
        }
    }

    private var videoOnlyBadge: some View {
        HStack(spacing: 3) {
            Image(systemName: "speaker.slash")
                .font(.system(size: 11, weight: .semibold))
            Text(L10n.tr("仅画面", "Video only"))
                .font(.system(size: 11, weight: .semibold))
                .lineLimit(1)
        }
        .foregroundStyle(.white.opacity(0.72))
        .padding(.horizontal, 6)
        .padding(.vertical, 3)
        .background(Capsule().fill(Color.white.opacity(0.10)))
        .fixedSize(horizontal: true, vertical: false)
        .contentShape(Capsule())
    }

    private var videoOnlyHelp: String {
        L10n.tr(
            "当前视频流仅传输画面，不含音轨；点击查看说明",
            "This stream is video only and has no audio track; click for details"
        )
    }
}

/// Shared 24 pt HUD glyph so the circular button and the overflow menu label draw and measure
/// identically.
struct CameraHUDGlyph: View {
    let symbol: String
    var isActive = false

    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(isActive ? Color.cyan : Color.white.opacity(0.82))
            .frame(width: 24, height: 24)
            .background(
                Circle()
                    .fill(isActive ? Color.cyan.opacity(0.20) : Color.white.opacity(0.10))
            )
    }
}

/// Circular HUD button shared by the live-window controls.
private struct CameraHUDIconButton: View {
    let symbol: String
    let isActive: Bool
    let accessibilityLabel: String
    let help: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            CameraHUDGlyph(symbol: symbol, isActive: isActive)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(accessibilityLabel))
        .help(help)
    }
}

enum CameraStreamWaitCopy {
    static var mjpeg: String {
        L10n.tr(
            "正在接收 MJPEG 画面流…",
            "Receiving the MJPEG picture stream…"
        )
    }
}

/// A still ring stands in for the spinner when Reduce Motion is on. An indeterminate
/// `ProgressView` advances with the clock, so a snapshot of a connecting stream would differ
/// on every capture.
private struct CameraStreamWait: View {
    let text: String
    var spacing: CGFloat = 8
    var weight: Font.Weight = .regular
    var regularControl = false
    var reduceMotion: Bool

    var body: some View {
        VStack(spacing: spacing) {
            if reduceMotion {
                Circle()
                    .strokeBorder(Color.white.opacity(0.55), lineWidth: 2)
                    .frame(width: 16, height: 16)
                    .accessibilityHidden(true)
            } else if regularControl {
                ProgressView()
                    .controlSize(.regular)
            } else {
                ProgressView()
            }
            Text(text)
                .font(.system(size: 12, weight: weight))
                .foregroundStyle(.white.opacity(0.75))
        }
    }
}

// MARK: - Floating Camera Panel SwiftUI Content

struct CameraLivePanelView: View {
    @Bindable var controller: CameraLivePanelController
    let store: HomeStore
    @Environment(\.effectiveReduceMotion) private var reduceMotion
    @State private var demoTick: Int = 0

    private var device: SmartDevice? {
        controller.currentDevice
    }

    private var cameraSpec: CameraSpec? {
        guard let dev = device, case .camera(let spec) = dev.kind else { return nil }
        return spec
    }

    var body: some View {
        let _ = store.effectiveLanguage
        VStack(spacing: 0) {
            topHUDBar

            if store.supportsCustomCameraStreams, controller.isShowingURLConfig {
                customURLBar
            }

            ZStack {
                Color(red: 0.05, green: 0.07, blue: 0.11)
                // Below the content so buttons in empty/error states stay clickable; video and
                // still frames ignore hits and let drags fall through to it.
                WindowDragArea(onDoubleClick: { controller.toggleExpandedSize() })
                viewportContent
                if let notice = controller.videoOnlyNotice {
                    videoOnlyNoticeBanner(notice)
                        .padding(.horizontal, 10)
                        .padding(.bottom, 10)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
                        .animation(AppleMotion.resolve(.valueChange, reduceMotion: reduceMotion), value: controller.videoOnlyNotice)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .clipped()

            if let spec = cameraSpec {
                bottomControlsBar(spec: spec)
            }
        }
        .background(Color(red: 0.08, green: 0.10, blue: 0.15).opacity(0.96))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(Color.white.opacity(0.16), lineWidth: 1)
        )
        .preferredColorScheme(.dark)
        .onChange(of: cameraSpec?.isOn) { _, _ in
            controller.reloadStream()
        }
        .onChange(of: cameraSpec?.entityId) { _, newValue in
            controller.handleCameraEntityChange(newValue)
        }
    }

    private var topHUDBar: some View {
        CameraTitleBarLayout(spacing: 6) {
            titleCluster
            toolbarTrailing
        }
        .padding(.vertical, 8)
        .background {
            ZStack {
                Color.black.opacity(0.42)
                WindowDragArea()
            }
        }
    }

    private var titleCluster: some View {
        HStack(spacing: 6) {
            Circle()
                .fill(statusDotColor)
                .frame(width: 8, height: 8)
                .shadow(color: statusDotColor.opacity(0.75), radius: 4)

            cameraTitle
                .layoutPriority(1)

            if controller.isExpandedSize, let room = device?.roomName, !room.isEmpty {
                Text(L10n.displayRoomName(room))
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.72))
                    .lineLimit(1)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Capsule().fill(Color.white.opacity(0.12)))
            }
        }
        .padding(.leading, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var toolbarTrailing: some View {
        HStack(spacing: 4) {
            CameraLiveAudioStatusView(
                status: controller.currentAudioStatus,
                isCompact: !controller.isExpandedSize,
                onExplainVideoOnly: { controller.showVideoOnlyNotice() }
            ) {
                controller.toggleMute()
            }

            CameraHUDIconButton(
                symbol: controller.isPinnedOnTop ? "pin.fill" : "pin.slash",
                isActive: controller.isPinnedOnTop,
                accessibilityLabel: controller.isPinnedOnTop
                    ? L10n.tr("取消置顶", "Unpin")
                    : L10n.tr("置顶小窗", "Pin window"),
                help: controller.isPinnedOnTop
                    ? L10n.tr("已置顶（全屏看电视时保持最前）", "Pinned on top (stays above full-screen video)")
                    : L10n.tr("点击置顶小窗", "Pin window on top")
            ) {
                controller.togglePinnedOnTop()
            }

            CameraHUDIconButton(
                symbol: "rotate.right",
                isActive: controller.videoRotation(for: device?.id) != 0,
                accessibilityLabel: L10n.tr("旋转画面", "Rotate picture"),
                help: controller.videoRotation(for: device?.id) == 0
                    ? L10n.tr("顺时针旋转画面 90°（四次恢复）", "Rotate picture 90° clockwise (four clicks restore)")
                    : L10n.tr(
                        "再旋转 90°（当前 \(controller.videoRotation(for: device?.id))°）",
                        "Rotate another 90° (now \(controller.videoRotation(for: device?.id))°)"
                    )
            ) {
                controller.rotateVideo()
            }

            CameraHUDIconButton(
                symbol: controller.isMaximized
                    ? "arrow.down.right.and.arrow.up.left"
                    : "arrow.up.left.and.arrow.down.right",
                isActive: controller.isMaximized,
                accessibilityLabel: controller.isMaximized
                    ? L10n.tr("恢复窗口大小", "Restore window size")
                    : L10n.tr("最大化画面窗口", "Maximize camera window"),
                help: controller.isMaximized
                    ? L10n.tr("恢复窗口大小", "Restore window size")
                    : L10n.tr("最大化画面窗口", "Maximize camera window")
            ) {
                controller.toggleMaximized()
            }

            toolbarOverflowMenu

            CameraHUDIconButton(
                symbol: "xmark",
                isActive: false,
                accessibilityLabel: L10n.tr("关闭摄像头小窗", "Close camera window"),
                help: L10n.tr("关闭摄像头小窗", "Close camera window")
            ) {
                controller.closePanel()
            }
        }
        .padding(.trailing, 12)
    }

    private func videoOnlyNoticeBanner(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 11, weight: .medium))
            .foregroundStyle(.white.opacity(0.92))
            .multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .background(Capsule().fill(Color.black.opacity(0.72)))
            .overlay(Capsule().strokeBorder(Color.white.opacity(0.18), lineWidth: 1))
            .allowsHitTesting(false)
    }

    private var toolbarOverflowMenu: some View {
        let hasCustomURL = !(store.cameraCustomStreamURL(for: device?.id ?? "") ?? "").isEmpty
        return Menu {
            Button {
                controller.toggleExpandedSize()
            } label: {
                Label(
                    controller.isExpandedSize
                        ? L10n.tr("切换为角落迷你小窗", "Switch to compact mini window")
                        : L10n.tr("放大实时画面窗口", "Expand live view window"),
                    systemImage: controller.isExpandedSize
                        ? "arrow.down.right.and.arrow.up.left"
                        : "arrow.up.left.and.arrow.down.right"
                )
            }
            if store.supportsCustomCameraStreams {
                Button {
                    controller.isShowingURLConfig.toggle()
                    controller.setURLFieldActive(controller.isShowingURLConfig)
                } label: {
                    Label(
                        L10n.tr("配置流地址", "Stream address"),
                        systemImage: hasCustomURL || controller.isShowingURLConfig ? "checkmark" : "link"
                    )
                }
            }
            Button {
                controller.userReloadStream()
            } label: {
                Label(L10n.tr("重新连接", "Reconnect"), systemImage: "arrow.clockwise")
            }
        } label: {
            CameraHUDGlyph(symbol: "ellipsis")
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .accessibilityLabel(Text(L10n.tr("画面操作", "Picture controls")))
        .help(L10n.tr("画面操作", "Picture controls"))
    }

    private var cameraTitle: some View {
        Text(device?.name ?? L10n.tr("智能摄像机", "Smart Camera"))
            .font(.system(size: 12.5, weight: .semibold))
            .foregroundStyle(.white)
            .lineLimit(1)
    }

    private var customURLBar: some View {
        HStack(spacing: 6) {
            Image(systemName: "network")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.secondary)

            TextField(
                L10n.tr("输入 HLS (.m3u8) / MJPEG / 抓拍 URL", "Enter HLS (.m3u8) / MJPEG / snapshot URL"),
                text: $controller.customURLInput
            )
            .textFieldStyle(.plain)
            .font(.system(size: 11.5, design: .monospaced))
            .foregroundStyle(.white)
            .onSubmit {
                controller.saveCustomStreamURL()
            }

            Button(L10n.tr("连接", "Connect")) {
                controller.saveCustomStreamURL()
            }
            .buttonStyle(PillActionButtonStyle(isSelected: true, tintColor: .cyan))

            if !(store.cameraCustomStreamURL(for: device?.id ?? "") ?? "").isEmpty {
                Button(L10n.tr("清除", "Clear")) {
                    controller.clearCustomStreamURL()
                }
                .buttonStyle(PillActionButtonStyle(tintColor: .secondary))
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background(Color.white.opacity(0.08))
    }

    @ViewBuilder
    private var viewportContent: some View {
        if let spec = cameraSpec, !spec.isOn {
            VStack(spacing: 10) {
                Image(systemName: "moon.zzz.fill")
                    .font(.system(size: 32, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.65))
                Text(L10n.tr("摄像机处于物理休眠状态", "Camera is in sleep mode"))
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.9))
                if spec.powerWritable {
                    Button {
                        if let dev = device {
                            _ = store.togglePrimary(dev)
                        }
                    } label: {
                        Label(L10n.tr("唤醒镜头并观看实时画面", "Wake Camera & Watch Live"), systemImage: "video.fill")
                    }
                    .buttonStyle(PillActionButtonStyle(isSelected: true, tintColor: .cyan))
                }
            }
            .padding(20)
        } else if controller.isLoadingStream {
            CameraStreamWait(
                text: L10n.tr("正在连接摄像机实时流…", "Connecting to live camera stream…"),
                spacing: 10,
                weight: .medium,
                regularControl: true,
                reduceMotion: reduceMotion
            )
        } else if let source = controller.streamSource {
            switch source {
            case .hls(let url):
                rotatedMedia {
                    CameraHLSPlayerView(
                        url: url,
                        isMuted: controller.isMuted,
                        allowsLoopback: controller.streamAllowsLoopback
                    ) { available in
                        guard controller.streamSource == .hls(url) else { return }
                        controller.updateActiveStreamAudioAvailable(available)
                    }
                }
            case .mjpeg, .snapshot:
                ZStack(alignment: controller.snapshotImage == nil ? .center : .bottom) {
                    if let img = controller.snapshotImage {
                        rotatedMedia {
                            Image(nsImage: img)
                                .resizable()
                                .aspectRatio(contentMode: .fit)
                                .allowsHitTesting(false)
                        }
                    }

                    if case .snapshot = source,
                       case .unavailable(let lastReceivedAt) = controller.snapshotFrameStatus {
                        snapshotUnavailableNotice(lastReceivedAt: lastReceivedAt)
                    } else if controller.snapshotImage == nil {
                        let waitText = if case .mjpeg = source {
                            CameraStreamWaitCopy.mjpeg
                        } else {
                            L10n.tr("正在拉取实时抓拍帧…", "Fetching live snapshot frames…")
                        }
                        CameraStreamWait(text: waitText, reduceMotion: reduceMotion)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            case .demo:
                rotatedMedia {
                    demoLiveCanvas
                }
            }
        } else if let err = controller.errorMessage {
            VStack(spacing: 10) {
                Image(systemName: "video.badge.waveform")
                    .font(.system(size: 28, weight: .semibold))
                    .foregroundStyle(.orange)
                Text(err)
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(.white.opacity(0.88))
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 18)

                HStack(spacing: 8) {
                    if store.supportsCustomCameraStreams {
                        Button {
                            controller.isShowingURLConfig = true
                            controller.setURLFieldActive(true)
                        } label: {
                            Label(L10n.tr("填写 HLS / MJPEG 流地址", "Set HLS / MJPEG Stream URL"), systemImage: "link.badge.plus")
                        }
                        .buttonStyle(PillActionButtonStyle(isSelected: true, tintColor: .cyan))
                    }

                    Button {
                        controller.userReloadStream()
                    } label: {
                        Label(L10n.tr("重试", "Retry"), systemImage: "arrow.clockwise")
                    }
                    .buttonStyle(PillActionButtonStyle(tintColor: .secondary))

                    Button {
                        controller.copyDesensitizedDiagnostics()
                    } label: {
                        Label(L10n.tr("复制诊断", "Copy Diagnostics"), systemImage: "doc.on.clipboard")
                    }
                    .buttonStyle(PillActionButtonStyle(tintColor: .secondary))
                }
            }
            .padding(16)
        }
    }

    private var videoRotationDegrees: Int {
        controller.videoRotation(for: device?.id)
    }

    /// Rotates only the picture. Loading and error states stay upright so their text remains
    /// readable while a P2P stream is still connecting.
    private func rotatedMedia<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        let media = content()
        return GeometryReader { proxy in
            media
                .frame(width: proxy.size.width, height: proxy.size.height)
                .rotationEffect(.degrees(Double(videoRotationDegrees)))
                .scaleEffect(
                    CameraVideoRotation.fitScale(degrees: videoRotationDegrees, in: proxy.size)
                )
        }
        .clipped()
        .animation(AppleMotion.resolve(.valueChange, reduceMotion: reduceMotion), value: videoRotationDegrees)
    }

    private var demoLiveCanvas: some View {
        let isNight = cameraSpec?.nightShot?.lowercased() == "on"
        return ZStack {
            LinearGradient(
                colors: isNight
                    ? [Color(red: 0.04, green: 0.14, blue: 0.10), Color(red: 0.02, green: 0.08, blue: 0.06)]
                    : [Color(red: 0.09, green: 0.16, blue: 0.28), Color(red: 0.05, green: 0.09, blue: 0.17)],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )

            // Stylized room/crib silhouette & live scanline pulse
            VStack(spacing: 14) {
                HStack(spacing: 4) {
                    HStack(spacing: 5) {
                        Circle()
                            .fill(Color.green)
                            .frame(width: 6, height: 6)
                        Text(isNight ? "LIVE · IR NIGHT 2K" : "LIVE · 2K HDR · 25fps")
                            .font(.system(size: 11, weight: .bold, design: .monospaced))
                            .foregroundStyle(.white.opacity(0.92))
                    }
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3.5)
                    .background(Capsule().fill(Color.black.opacity(0.45)))

                    Spacer(minLength: 4)

                    Text(Self.timestampString(controller: controller, tick: demoTick))
                        .font(.system(size: 11, weight: .semibold, design: .monospaced))
                        .foregroundStyle(.white.opacity(0.85))
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3.5)
                        .background(Capsule().fill(Color.black.opacity(0.45)))
                }

                Spacer()

                VStack(spacing: 8) {
                    Image(systemName: isNight ? "moon.stars.fill" : "video.fill")
                        .font(.system(size: 36, weight: .medium))
                        .foregroundStyle(isNight ? Color.green.opacity(0.85) : Color.cyan.opacity(0.85))

                    Text(
                        L10n.tr(
                            "\(device?.name ?? L10n.tr("客厅摄像机", "Living Room Camera")) · 实时看护小窗预览",
                            "\(device?.name ?? "Living Room Camera") · Live Floating Monitor"
                        )
                    )
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.white)

                    Text(
                        cameraSpec?.isMotionDetectionOn == true
                            ? L10n.tr("AI 移动与看护侦测中 · 画面正常", "AI Motion & Baby Watch Active · Clear")
                            : L10n.tr("实时画面流已就绪 · 支持跨桌面全屏置顶", "Live feed active · Pinned above full-screen apps")
                    )
                    .font(.system(size: 11))
                    .foregroundStyle(.white.opacity(0.70))
                }

                Spacer()
            }
            .padding(14)
        }
        .task {
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard case .demo = controller.streamSource else { break }
                demoTick &+= 1
            }
        }
    }

    private func bottomControlsBar(spec: CameraSpec) -> some View {
        CameraControlBarView(spec: spec, device: device, store: store, controller: controller)
    }

    private func snapshotUnavailableNotice(lastReceivedAt: Date?) -> some View {
        VStack(spacing: 4) {
            Label(
                lastReceivedAt == nil
                    ? L10n.tr("未收到抓拍画面 · 正在重试", "No snapshot frames · Retrying")
                    : L10n.tr("抓拍已中断 · 正在重试", "Snapshots interrupted · Retrying"),
                systemImage: "exclamationmark.triangle"
            )
            .font(.system(size: DesignTokens.TypeSize.caption, weight: .semibold))
            .foregroundStyle(.white)
            if let lastReceivedAt {
                HStack(spacing: 4) {
                    Text(L10n.tr("最后收到：", "Last received:"))
                    Text(lastReceivedAt, format: .dateTime.hour().minute().second())
                        .monospacedDigit()
                }
                .font(.system(size: DesignTokens.TypeSize.caption))
                .foregroundStyle(.white.opacity(0.85))
            }
            Button(L10n.tr("立即重连", "Reconnect now")) {
                controller.userReloadStream()
            }
            .buttonStyle(PillActionButtonStyle(tintColor: .orange))
        }
        .padding(8)
        .frame(maxWidth: .infinity)
        .background(Color.black.opacity(0.82), in: RoundedRectangle(cornerRadius: 8))
        .padding(8)
    }

    private var statusDotColor: Color {
        guard let spec = cameraSpec, spec.isOn else { return .gray }
        if controller.isLoadingStream { return .orange }
        if case .snapshot = controller.streamSource {
            return controller.snapshotFrameStatus == .live ? .green : .orange
        }
        if controller.streamSource != nil { return .green }
        return .orange
    }

    private static func timestampString(controller: CameraLivePanelController, tick: Int) -> String {
        let _ = tick
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return formatter.string(from: controller.demoTimestampOverride ?? Date())
    }
}

// MARK: - Window Dragging & Live Chrome Layout

/// Lets a borderless panel be dragged from SwiftUI regions. `NSHostingView` swallows mouse-down,
/// so `isMovableByWindowBackground` alone never moves the camera window.
struct WindowDragArea: NSViewRepresentable {
    var onDoubleClick: (() -> Void)?

    func makeNSView(context: Context) -> WindowDragView {
        let view = WindowDragView()
        view.onDoubleClick = onDoubleClick
        return view
    }

    func updateNSView(_ nsView: WindowDragView, context: Context) {
        nsView.onDoubleClick = onDoubleClick
    }
}

final class WindowDragView: NSView {
    var onDoubleClick: (() -> Void)?

    override var mouseDownCanMoveWindow: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) {
        if event.clickCount == 2, let onDoubleClick {
            onDoubleClick()
            return
        }
        window?.performDrag(with: event)
    }
}

struct CameraTitleBarSplit: Equatable {
    var leadingWidth: CGFloat
    var trailingWidth: CGFloat

    static func split(barWidth: CGFloat, trailingIdeal: CGFloat, spacing: CGFloat) -> CameraTitleBarSplit {
        let gap = min(max(0, spacing), max(0, barWidth))
        let available = max(0, barWidth - gap)
        let half = available / 2
        let trailing = min(max(0, trailingIdeal), half)
        let leading = available - trailing
        return CameraTitleBarSplit(leadingWidth: leading, trailingWidth: trailing)
    }
}

enum CameraLivePanelMetrics {
    static let compactWidth: CGFloat = 360
    static let compactHeight: CGFloat = 244
}

struct CameraTitleBarLayout: Layout {
    var spacing: CGFloat = 6

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width ?? CameraLivePanelMetrics.compactWidth
        let split = split(for: width, subviews: subviews)
        let leadingHeight = subviews.first.map {
            $0.sizeThatFits(ProposedViewSize(width: split.leadingWidth, height: proposal.height)).height
        } ?? 0
        let trailingHeight = subviews.count > 1
            ? subviews[1].sizeThatFits(ProposedViewSize(width: split.trailingWidth, height: proposal.height)).height
            : 0
        return CGSize(width: width, height: max(leadingHeight, trailingHeight))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard subviews.count == 2 else { return }
        let split = split(for: bounds.width, subviews: subviews)
        subviews[0].place(
            at: CGPoint(x: bounds.minX, y: bounds.midY),
            anchor: .leading,
            proposal: ProposedViewSize(width: split.leadingWidth, height: bounds.height)
        )
        subviews[1].place(
            at: CGPoint(x: bounds.maxX, y: bounds.midY),
            anchor: .trailing,
            proposal: ProposedViewSize(width: split.trailingWidth, height: bounds.height)
        )
    }

    private func split(for width: CGFloat, subviews: Subviews) -> CameraTitleBarSplit {
        let trailingIdeal = subviews.count > 1 ? subviews[1].sizeThatFits(.unspecified).width : 0
        return CameraTitleBarSplit.split(barWidth: width, trailingIdeal: trailingIdeal, spacing: spacing)
    }
}

struct CameraControlBar: Equatable {
    struct Power: Equatable {
        var title: String
        var isSelected: Bool
        var symbol: String
    }

    struct Item: Equatable, Identifiable {
        var id: String
        var title: String
        var isSelected: Bool
        var action: Action
    }

    enum Action: Equatable {
        case toggleMotion
        case setNightShot(String)
    }

    var power: Power?
    var moreItems: [Item]

    init(spec: CameraSpec) {
        if spec.powerWritable {
            power = Power(
                title: spec.isOn ? L10n.tr("镜头 开", "Lens on") : L10n.tr("镜头 关", "Lens off"),
                isSelected: spec.isOn,
                symbol: spec.isOn ? "video.fill" : "video.slash"
            )
        } else {
            power = nil
        }
        var more: [Item] = []
        if spec.motionDetectionEntityId != nil {
            more.append(Item(
                id: "motion",
                title: L10n.tr("移动侦测", "Motion detection"),
                isSelected: spec.isMotionDetectionOn == true,
                action: .toggleMotion
            ))
        }
        for mode in spec.availableNightShots {
            more.append(Item(
                id: "night.\(mode)",
                title: SmartDevice.localizeNightShot(mode),
                isSelected: spec.nightShot == mode,
                action: .setNightShot(mode)
            ))
        }
        moreItems = more
    }
}

struct CameraControlBarView: View {
    let spec: CameraSpec
    let device: SmartDevice?
    let store: HomeStore
    let controller: CameraLivePanelController

    var body: some View {
        let bar = CameraControlBar(spec: spec)
        let motion = bar.moreItems.filter { if case .toggleMotion = $0.action { return true }; return false }
        let night = bar.moreItems.filter { if case .setNightShot = $0.action { return true }; return false }
        HStack(spacing: 6) {
            if let power = bar.power {
                Button {
                    guard let device else { return }
                    _ = store.togglePrimary(device)
                } label: {
                    Label(power.title, systemImage: power.symbol)
                }
                .buttonStyle(PillActionButtonStyle(isSelected: power.isSelected, tintColor: .cyan))
                .accessibilityAddTraits(power.isSelected ? AccessibilityTraits.isSelected : AccessibilityTraits())
                .accessibilityRemoveTraits(power.isSelected ? AccessibilityTraits() : AccessibilityTraits.isSelected)
            }

            if !bar.moreItems.isEmpty {
                Menu {
                    ForEach(motion) { item in menuButton(item) }
                    if !motion.isEmpty, !night.isEmpty { Divider() }
                    ForEach(night) { item in menuButton(item) }
                } label: {
                    CameraMenuPillLabel(title: L10n.tr("更多 ▾", "More ▾"))
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
            }

            Spacer(minLength: 0)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.black.opacity(0.45))
    }

    private func menuButton(_ item: CameraControlBar.Item) -> some View {
        Button {
            guard let device else { return }
            switch item.action {
            case .toggleMotion:
                store.setCameraMotionDetection(device.id, enabled: !item.isSelected)
            case .setNightShot(let mode):
                store.setCameraNightShot(device.id, mode: mode)
            }
        } label: {
            if item.isSelected {
                Label(item.title, systemImage: "checkmark")
            } else {
                Text(item.title)
            }
        }
    }
}

struct CameraMenuPillLabel: View {
    let title: String

    var body: some View {
        Text(title)
            .font(.system(size: DesignTokens.TypeSize.caption, weight: .semibold))
            .foregroundStyle(Color.primary.opacity(0.88))
            .lineLimit(1)
            .padding(.horizontal, 10.5)
            .padding(.vertical, 5)
            .background {
                Capsule(style: .continuous)
                    .fill(Color.primary.opacity(0.14))
            }
            .overlay {
                Capsule(style: .continuous)
                    .strokeBorder(Color.white.opacity(0.28), lineWidth: DesignTokens.hairline)
            }
    }
}
