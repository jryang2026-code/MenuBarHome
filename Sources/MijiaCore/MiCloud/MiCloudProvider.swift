import Foundation
import os

/// `HomeProvider` that talks to Xiaomi cloud directly (no Home Assistant): discovers devices and
/// rooms, loads MIoT specs, polls properties and maps `DeviceCommand`s to MIoT writes.
public actor MiCloudProvider: HomeProvider {
    public static let capabilities: Set<HomeProviderCapability> = [
        .readSnapshot, .control, .scenes, .cameras,
    ]

    public typealias APIFactory = @Sendable (MiSession) -> any MiCloudAPI

    private let logger = Logger(subsystem: "com.jryang1997.MenuBarMijia", category: "MiCloudProvider")
    /// The one account this provider polls; nil keeps the legacy single-session behaviour.
    private let account: MiAccount?
    private let sessionLoader: @Sendable () -> MiSession?
    private let apiFactory: APIFactory
    private let specSource: any MiotSpecSource
    private let localClient: LocalMiIOClient?
    private let topologyCache: MiTopologyCache?
    private var manualScenes: [MiCloudScene] = [] {
        didSet { if manualScenes != oldValue { synthesis = nil } }
    }
    private var lastSceneRefresh: Date?
    private var runningScenes: Set<String> = []
    private let lanFailureThreshold: Int
    private let lanCooldownDuration: TimeInterval
    private let broadcastSweepMinInterval: TimeInterval
    private let now: @Sendable () -> Date
    /// Poll interval while the panel is open; see `PollingPolicy` for the rest (#26).
    private let pollInterval: Duration
    private let closedPollInterval: Duration
    private let deviceRefreshEveryPolls: Int
    private let followUpDelay: Duration
    private let selectedHomeLoader: @Sendable () -> String?

    struct LANEndpointBinding: Equatable, Sendable {
        var cloudIP: String
        var discoveredIP: String?
        var token: String
        var effectiveIP: String { (discoveredIP?.isEmpty == false) ? discoveredIP! : cloudIP }
        var usedBroadcastRecovery: Bool { (discoveredIP?.isEmpty == false) ? discoveredIP != cloudIP : false }

        mutating func reconcile(newCloudIP: String, newToken: String) -> Bool {
            if newToken != token {
                cloudIP = newCloudIP; discoveredIP = nil; token = newToken
                return true
            }
            if newCloudIP == cloudIP { return false }
            if newCloudIP.isEmpty {
                if discoveredIP == nil { cloudIP = "" }
                return false
            }
            cloudIP = newCloudIP
            if discoveredIP == newCloudIP { discoveredIP = nil; return false }
            discoveredIP = nil
            return true
        }
    }

    struct LANTransportDebugState: Equatable, Sendable {
        var transportSucceeded: Bool
        var isCoolingDown: Bool
        var consecutiveFailures: Int
        var lastRTTMs: Int?
        var usedBroadcastRecovery: Bool
        var effectiveIP: String?
    }

    private struct LANHealthState: Sendable {
        var consecutiveFailures: Int = 0
        var cooldownUntil: Date?
        var lastRTTMs: Int?
        var lastErrorWasLocalNetworkDenied: Bool = false
        var localMiotUnsupported: Bool = false
    }

    private let eventStreamTokens = EventStreamTokenGenerator()
    private var activeEventStreamToken: UInt64 = 0
    private var continuation: AsyncStream<HomeProviderEvent>.Continuation?
    /// Whether the last status sent to the store was `.connected`; a transient read failure
    /// reports a disconnect that the next successful poll must clear (#201 review).
    private var lastReportedConnected = false
    private var loopTask: Task<Void, Never>?
    private var api: (any MiCloudAPI)?
    private var session: MiSession? { didSet { synthesis = nil } }
    /// A rejection is reported once; later failures must not re-open the re-auth prompt.
    private var didReportSessionExpired = false
    /// The credential the cloud already refused. A Mi service token has no client-side refresh, so
    /// another request with it can only 401 again, and a repeated write would reach the device twice.
    /// Polling, wake refreshes and commands stay off until `serviceToken` changes (a new scan) or the
    /// account signs out.
    private var rejectedSession: MiSession? { didSet { synthesis = nil } }
    private var followUpTasks: [UUID: Task<Void, Never>] = [:]
    private var lanHealthByDid: [String: LANHealthState] = [:]
    private var lanBindingsByDid: [String: LANEndpointBinding] = [:]
    private var didSeedLANBindingsFromCache = false
    private var lastBroadcastSweepAt: Date?
    private var lastRefreshBroadcastSweepAt: Date?
    private var refreshSweepPending = false
    private var isLocalNetworkDenied = false
    private var sharedHomeDids: Set<String> = []
    private var doorbellBaselineTime: [String: Date] = [:]
    private var lastDoorbellTimestamp: [String: Date] = [:]
    private var lastSavedTopology: CachedMiTopology?
    private var cloudRetryNotBefore: Date?
    private var cloudBackoffSeconds: Double = 2
    private var lastCloudError: (any Error)?
    private var lanSucceededDids: Set<String> = []
    private var lanTransportSucceededDids: Set<String> = []
    private var everObservedPropDids: Set<String> = []
    private var hasLiveTopologyRefresh = false

    private var devices: [MiDeviceRecord] = [] {
        didSet { if devices != oldValue { invalidateTopology() } }
    }
    private var rooms: [MiRoom] = [] {
        didSet { if rooms != oldValue { invalidateTopology() } }
    }
    /// Light-group did → member dids, refreshed with the device list (#189).
    private var groupMembersByGroup: [String: [String]] = [:] {
        didSet { if groupMembersByGroup != oldValue { synthesis = nil } }
    }
    private var specsByModel: [String: MiotDeviceSpec] = [:] { didSet { invalidateTopology() } }
    /// Models currently served by the read-only fallback; retried on every device-list refresh (#30).
    private var fallbackSpecModels: Set<String> = []
    private var values: [MiotPropKey: JSONValue] = [:]
    private var propertyCaptureEpochs: [MiotPropKey: ContinuousClock.Instant] = [:]
    private var synthesis: MiotSynthesizer.Synthesis?
    private var synthesisSelection: String?
    private var synthesisLanguage = L10n.currentLanguage
    private var changedDids: Set<String> = []
    private var refreshedDids: Set<String> = []
    private var published = SynthesizedHome()
    private var lightGroups = DeviceSynthesizer.LightGroups(SynthesizedHome())
    private var addresses: [[String]] = []
    private var readers: [String: [Int]] = [:]
    private var capturesByDid: [String: ContinuousClock.Instant] = [:]
    private var cacheCreatedEpoch = ContinuousClock.now
    /// Lights whose `mode` write the cloud rejected as unsupported; their scene chips are hidden.
    private var effectsUnsupported: Set<String> = [] { didSet { synthesis = nil } }

    private var pollingContext = PollingContext()
    private var lastFullPollAt: ContinuousClock.Instant?
    private var lastWakePollAt: ContinuousClock.Instant?
    private var lastPolledSelection: String?
    private enum PendingLANRetry: Equatable {
        case devices(Set<String>)
        case all

        mutating func merge(_ deviceId: String?) {
            switch (self, deviceId) {
            case (.all, _), (_, nil):
                self = .all
            case (.devices(var ids), let id?):
                ids.insert(id)
                self = .devices(ids)
            }
        }
    }

    private var wakePollPending = false
    private var pendingRefreshAfterPoll = false
    private var pendingLANRetry: PendingLANRetry?
    private var isPolling = false
    private var isShutDown = false
    private var homeGeneration: UInt64
    private var pollEpoch: UInt64 = 0
    private var activePollTask: Task<Void, any Error>?
    private var isInErrorBackoff = false
    private static let wakeRefreshCooldown: Duration = .seconds(1)
    /// The loop's current wait; cancelling it makes the loop re-check `pollingContext` right away.
    private var waitTask: Task<Void, Never>?
    private var pollsSinceContextChange = 0
    /// Set on wake or unlock: poll once right away, however recent the last poll was.
    private var pollRequested = false

    private enum PollAbort: Error {
        case superseded
    }

    private enum PollOperation: Sendable {
        case initialDiscoverAndPoll
        case periodicPoll(refreshedTopology: Bool, shouldRefreshDeviceList: Bool)
        case immediateRefresh
        case homeSwitch
        case lanRetry(PendingLANRetry)
    }

    var isShutDownForTesting: Bool { isShutDown }

    func lanTransportState(for did: String) -> LANTransportDebugState {
        let health = lanHealthByDid[did], binding = lanBindingsByDid[did]
        let coolingDown = health?.cooldownUntil.map { now() < $0 } ?? false
        return LANTransportDebugState(
            transportSucceeded: lanTransportSucceededDids.contains(did) && !coolingDown,
            isCoolingDown: coolingDown,
            consecutiveFailures: health?.consecutiveFailures ?? 0,
            lastRTTMs: health?.lastRTTMs,
            usedBroadcastRecovery: binding?.usedBroadcastRecovery ?? false,
            effectiveIP: binding?.effectiveIP
        )
    }

    public init(
        account: MiAccount? = nil,
        sessionLoader: @escaping @Sendable () -> MiSession? = { MiSessionStore.loadAccounts().first?.session },
        apiFactory: @escaping APIFactory = { MiCloudClient(session: $0) },
        specSource: any MiotSpecSource = MiotSpecStore(),
        localClient: LocalMiIOClient? = LocalMiIOClient(),
        topologyCache: MiTopologyCache? = nil,
        lanFailureThreshold: Int = 3,
        lanCooldownDuration: TimeInterval = 30,
        broadcastSweepMinInterval: TimeInterval = 60,
        now: @escaping @Sendable () -> Date = { Date() },
        pollInterval: Duration = PollingPolicy.panelOpenInterval,
        closedPollInterval: Duration = PollingPolicy.panelClosedInterval,
        deviceRefreshEveryPolls: Int = 20,
        followUpDelay: Duration = .milliseconds(800),
        selectedHomeLoader: @escaping @Sendable () -> String? = { UserDefaults.standard.string(forKey: MiCloudProvider.selectedHomeKey) },
        initialHomeGeneration: UInt64 = 0
    ) {
        self.account = account
        self.sessionLoader = sessionLoader
        self.apiFactory = apiFactory
        self.specSource = specSource
        self.localClient = localClient
        self.topologyCache = topologyCache
        self.lanFailureThreshold = max(1, lanFailureThreshold)
        self.lanCooldownDuration = max(0, lanCooldownDuration)
        self.broadcastSweepMinInterval = max(0, broadcastSweepMinInterval)
        self.now = now
        self.pollInterval = pollInterval
        self.closedPollInterval = closedPollInterval
        self.deviceRefreshEveryPolls = max(1, deviceRefreshEveryPolls)
        self.followUpDelay = followUpDelay
        self.selectedHomeLoader = selectedHomeLoader
        self.homeGeneration = initialHomeGeneration
        self.lastPolledSelection = selectedHomeLoader()
    }

    public nonisolated func events() -> AsyncStream<HomeProviderEvent> {
        let token = eventStreamTokens.next()
        return AsyncStream { continuation in
            Task { await self.attach(continuation, token: token) }
        }
    }

    nonisolated func makeDeferredEventStreamForTesting() -> (
        stream: AsyncStream<HomeProviderEvent>,
        attach: @Sendable () async -> Void
    ) {
        let token = eventStreamTokens.next()
        let (stream, continuation) = AsyncStream<HomeProviderEvent>.makeStream()
        return (stream, { await self.attach(continuation, token: token) })
    }

    private func attach(_ cont: AsyncStream<HomeProviderEvent>.Continuation, token: UInt64) {
        guard !isShutDown, token > activeEventStreamToken else {
            cont.finish()
            return
        }
        activeEventStreamToken = token
        let previous = continuation
        continuation = cont
        previous?.finish()
        start()
    }

    public func start() {
        guard !isShutDown else { return }
        restartLoop()
    }

    /// Stops polling, local/cloud clients, timers, and finishes the event stream; used when switching backends.
    public func shutdown() async {
        guard !isShutDown else { return }
        isShutDown = true
        pollEpoch &+= 1
        activePollTask?.cancel()
        activePollTask = nil
        for task in channelWriteTasks.values { task.cancel() }
        for entry in pendingChannelWrites.values.joined() { entry.reply.resume(throwing: MiIOError.shutDown) }
        pendingChannelWrites.removeAll()
        pendingLANRetry = nil
        pendingRefreshAfterPoll = false
        loopTask?.cancel()
        loopTask = nil
        waitTask?.cancel()
        waitTask = nil
        for task in followUpTasks.values {
            task.cancel()
        }
        followUpTasks.removeAll()
        doorbellBaselineTime.removeAll()
        lastDoorbellTimestamp.removeAll()
        await localClient?.shutdown()
        await api?.shutdown()
        api = nil
        continuation?.finish()
        continuation = nil
    }

    public func switchMiHome(generation: UInt64) async {
        guard !isShutDown else { return }
        if generation < homeGeneration { return }
        homeGeneration = generation
        pollEpoch &+= 1
        let epoch = pollEpoch

        // Cancel in-flight work for the previous home immediately so the new home never queues behind it.
        activePollTask?.cancel()
        activePollTask = nil
        isPolling = false
        if isInErrorBackoff {
            waitTask?.cancel()
        }
        pendingRefreshAfterPoll = false
        pendingLANRetry = nil
        wakePollPending = false
        lastWakePollAt = nil
        for task in followUpTasks.values { task.cancel() }
        followUpTasks.removeAll()

        if let rejected = rejectedSession {
            guard let current = currentSession(), !current.sharesCredentials(with: rejected) else {
                emitSnapshot(closesAwayGap: false)
                return
            }
            restartLoop()
            return
        }

        let selected = selectedHomeLoader()
        if selected == Self.otherAccountHomeSentinel {
            lastPolledSelection = selected
            emitSnapshot(closesAwayGap: false)
            return
        }

        guard let api else {
            restartLoop()
            return
        }

        // If we already have topology + polled values for this home, publish them immediately
        // while refreshing in the background.
        let hasKnownScopeTopology = !devices.isEmpty && (
            selected == nil || Self.homeOptions(from: rooms).contains(where: { $0.id == selected })
        )
        if hasKnownScopeTopology, lastReportedConnected, hasValuesForScope() {
            emitSnapshot(closesAwayGap: false)
        }

        if let lastCloudError, !MiCloudClient.isRateLimitError(lastCloudError) {
            cloudRetryNotBefore = nil
        }
        prepareLocalNetworkRetryOnRefresh()
        lastFullPollAt = .now
        await runAdHocPoll(api, epoch: epoch, operation: .homeSwitch)
    }

    public func refreshNow() async {
        guard !isShutDown else { return }
        if let rejected = rejectedSession {
            // A wake refresh cannot revive a refused Mi token: only a scan that changed the stored
            // serviceToken may poll again, and that credential rebuilds the loop from scratch.
            guard let current = currentSession(), !current.sharesCredentials(with: rejected) else { return }
            restartLoop()
            return
        }
        let selectionChanged = selectedHomeLoader() != lastPolledSelection
        if selectionChanged {
            await switchMiHome(generation: homeGeneration)
            return
        }
        guard let api else {
            restartLoop()
            return
        }
        let withinWakeCooldown = wakePollPending
            || (lastWakePollAt.map { ContinuousClock.now - $0 < Self.wakeRefreshCooldown } ?? false)
        if isPolling {
            if !withinWakeCooldown {
                pendingRefreshAfterPoll = true
                refreshSweepPending = true
            }
            return
        }
        if withinWakeCooldown, !devices.isEmpty, lastReportedConnected {
            return
        }
        // After switching homes, devices of a home never polled would flash as off; wait for their values.
        if !devices.isEmpty, lastReportedConnected, hasValuesForScope() {
            emitSnapshot(closesAwayGap: false)
        }
        refreshSweepPending = true
        prepareLocalNetworkRetryOnRefresh()
        if let lastCloudError, !MiCloudClient.isRateLimitError(lastCloudError) {
            cloudRetryNotBefore = nil
        }
        await runAdHocPoll(api, epoch: pollEpoch, operation: .immediateRefresh)
    }

    public func retryLAN(deviceId: String?) async {
        guard !isShutDown else { return }
        if let rejected = rejectedSession {
            guard let current = currentSession(), !current.sharesCredentials(with: rejected) else { return }
            clearLANCooldownForRetry(targetDids: resolvedTargetDids(for: deviceId.map { .devices([$0]) } ?? .all))
            lastBroadcastSweepAt = nil
            lastWakePollAt = nil
            restartLoop()
            return
        }
        let request: PendingLANRetry = deviceId.map { .devices([$0]) } ?? .all
        guard let api else {
            clearLANCooldownForRetry(targetDids: resolvedTargetDids(for: request))
            lastBroadcastSweepAt = nil
            lastWakePollAt = nil
            restartLoop()
            return
        }
        if isPolling {
            // Keep existing cooldown state untouched until the in-flight poll completes so its
            // snapshot cannot transiently flip the device to `.cloud` before the retry runs.
            if pendingLANRetry != nil {
                pendingLANRetry?.merge(deviceId)
            } else {
                pendingLANRetry = request
            }
            return
        }
        await runAdHocPoll(api, epoch: pollEpoch, operation: .lanRetry(request))
    }

    private func resolvedTargetDids(for retry: PendingLANRetry) -> Set<String>? {
        switch retry {
        case .all:
            return nil
        case .devices(let deviceIds):
            var targetDids = deviceIds
            for record in devices where deviceIds.contains(record.did) {
                targetDids.insert(record.miotDid)
            }
            for deviceId in deviceIds {
                if let members = groupMembersByGroup[deviceId] {
                    targetDids.formUnion(members)
                    for record in devices where members.contains(record.did) {
                        targetDids.insert(record.miotDid)
                    }
                }
            }
            return targetDids
        }
    }

    private func hasActiveLANEndpointInScope(dids: Set<String>? = nil) -> Bool {
        guard localClient != nil else { return false }
        let scopedDevices = scopedDevicesAndRooms().devices
        for record in scopedDevices {
            if let dids, !dids.contains(record.did), !dids.contains(record.miotDid) {
                continue
            }
            if lanEndpoint(for: record) != nil {
                return true
            }
        }
        return false
    }

    private func clearLANCooldownForRetry(targetDids: Set<String>?) {
        for did in targetDids ?? Set(lanHealthByDid.keys) {
            guard var state = lanHealthByDid[did] else { continue }
            state.cooldownUntil = nil
            state.consecutiveFailures = 0
            state.localMiotUnsupported = false
            refreshedDids.insert(did)
            lanHealthByDid[did] = state
        }
    }

    private func ensurePollCurrent(_ expectedEpoch: UInt64?) throws {
        if let expectedEpoch, pollEpoch != expectedEpoch {
            throw PollAbort.superseded
        }
        if isShutDown { throw CancellationError() }
        try Task.checkCancellation()
    }

    private func executeLANRetry(
        _ api: any MiCloudAPI,
        retry: PendingLANRetry,
        expectedEpoch: UInt64? = nil
    ) async throws {
        let targetDids = resolvedTargetDids(for: retry)
        clearLANCooldownForRetry(targetDids: targetDids)
        lastBroadcastSweepAt = nil
        lastWakePollAt = nil
        prepareLocalNetworkRetryOnRefresh()

        let targetKeys = pollPlan().keys(for: targetDids)
        if !targetKeys.isEmpty, hasActiveLANEndpointInScope(dids: targetDids) {
            try await poll(api, dids: targetDids, allowBroadcastSweepOnFailure: true, expectedEpoch: expectedEpoch)
            return
        }

        if let lastCloudError, !MiCloudClient.isRateLimitError(lastCloudError) {
            cloudRetryNotBefore = nil
        }
        try await discover(api, expectedEpoch: expectedEpoch)
        try await poll(api, dids: nil, allowBroadcastSweepOnFailure: true, expectedEpoch: expectedEpoch)
    }

    private func runAdHocPoll(_ api: any MiCloudAPI, epoch: UInt64, operation: PollOperation) async {
        do {
            try await runTrackedPoll(api, epoch: epoch, operation: operation)
            guard pollEpoch == epoch, !isShutDown else { return }
            reportConnected()
        } catch PollAbort.superseded {
            return
        } catch is CancellationError {
            return
        } catch MiCloudError.sessionExpired {
            guard pollEpoch == epoch, !isShutDown else { return }
            clearExpiredSnapshot()
            report(MiCloudError.sessionExpired)
        } catch {
            guard pollEpoch == epoch, !isShutDown else { return }
            report(error)
        }
    }

    private func restartLoop() {
        guard !isShutDown else { return }
        pollEpoch &+= 1
        activePollTask?.cancel()
        activePollTask = nil
        isPolling = false
        loopTask?.cancel()
        loopTask = Task { await self.runLoop() }
    }

    private func runLoop() async {
        guard !isShutDown, !Task.isCancelled else { return }
        guard let session = account?.session ?? sessionLoader() else {
            api = nil
            continuation?.yield(.statusChanged(.disconnected(MiCloudError.notLoggedIn.localizedDescription)))
            return
        }
        if self.session?.sharesCredentials(with: session) != true {
            manualScenes = topologyCache?.load(for: session)?.manualScenes ?? []
            lastSceneRefresh = nil
        }
        self.session = session
        clearRejectionIfCredentialChanged(session)
        // Stop before any cloud call: this credential is the one the server refused and a Mi token
        // cannot refresh itself, so every request until a new scan can only 401 again. Replay the
        // rejected/disconnected state so a re-subscribing stream never stalls silently.
        if isRejected(session) {
            lastReportedConnected = false
            continuation?.yield(.statusChanged(.disconnected(MiCloudError.sessionExpired.localizedDescription)))
            clearExpiredSnapshot()
            return
        }
        // The declaration is already stored, so a relaunch only reports it; no cloud call, no event.
        if session.expiryState(at: Date()) == .expired {
            api = nil
            topologyCache?.remove(accountID: MiAccount(session: session).id)
            continuation?.yield(.statusChanged(.disconnected(MiCloudError.sessionExpired.localizedDescription)))
            devices = []
            rooms = []
            manualScenes = []
            values = [:]
            propertyCaptureEpochs.removeAll()
            capturesByDid.removeAll()
            cacheCreatedEpoch = .now
            emitSnapshot()
            return
        }
        let api = apiFactory(session)
        self.api = api
        var backoff: Double = 2

        while !Task.isCancelled && !isShutDown {
            continuation?.yield(.statusChanged(.connecting))
            lastReportedConnected = false
            do {
                do {
                    let initialEpoch = pollEpoch
                    try await runTrackedPoll(api, epoch: initialEpoch, operation: .initialDiscoverAndPoll)
                    reportConnected()
                } catch PollAbort.superseded {
                    // A home switch took over the initial fetch; wait for it and continue steady polling.
                }
                backoff = 2
                var polls = 1
                while !Task.isCancelled && !isShutDown {
                    try await waitForNextPoll()
                    guard !Task.isCancelled && !isShutDown else { return }
                    let cycleEpoch = pollEpoch
                    let refreshedTopologyInPoll = isCloudAllowed && (!hasLiveTopologyRefresh || cloudRetryNotBefore != nil)
                    let nextPolls = polls + 1
                    let shouldRefreshDeviceList = !refreshedTopologyInPoll && isCloudAllowed && (nextPolls % deviceRefreshEveryPolls == 0)
                    do {
                        try await runTrackedPoll(
                            api,
                            epoch: cycleEpoch,
                            operation: .periodicPoll(
                                refreshedTopology: refreshedTopologyInPoll,
                                shouldRefreshDeviceList: shouldRefreshDeviceList
                            )
                        )
                        polls = nextPolls
                        reportConnected()
                    } catch PollAbort.superseded {
                        continue
                    }
                }
            } catch is CancellationError {
                return
            } catch MiCloudError.sessionExpired {
                if isShutDown { return }
                clearExpiredSnapshot()
                report(MiCloudError.sessionExpired)
                return
            } catch {
                if Task.isCancelled || isShutDown { return }
                wakePollPending = false
                report(error)
                let throttled = MiCloudClient.isRateLimitError(error)
                let delay: TimeInterval
                if throttled, let client = api as? MiCloudClient {
                    delay = max(2, min(client.readCooldown, 900))
                } else {
                    if throttled { backoff = max(backoff, 60) }
                    delay = backoff
                    backoff = min(backoff * 2, throttled ? 900 : 60)
                }
                isInErrorBackoff = true
                await sleepUntilWoken(for: .seconds(delay))
                isInErrorBackoff = false
                await waitWhilePaused()
            }
        }
    }

    private func executePollBody(_ api: any MiCloudAPI, epoch: UInt64, operation: PollOperation) async throws {
        try ensurePollCurrent(epoch)
        switch operation {
        case .initialDiscoverAndPoll:
            try await discover(api, expectedEpoch: epoch)
            try await poll(api, dids: nil, expectedEpoch: epoch)
        case .periodicPoll(let refreshedTopology, let shouldRefreshDeviceList):
            if refreshedTopology {
                try await discover(api, expectedEpoch: epoch)
            }
            try await poll(api, dids: nil, expectedEpoch: epoch)
            if shouldRefreshDeviceList {
                do {
                    try await refreshDeviceList(api, expectedEpoch: epoch)
                    try ensurePollCurrent(epoch)
                    clearCloudBackoff()
                } catch PollAbort.superseded {
                    throw PollAbort.superseded
                } catch is CancellationError {
                    if pollEpoch != epoch { throw PollAbort.superseded }
                    throw CancellationError()
                } catch MiCloudError.sessionExpired {
                    throw MiCloudError.sessionExpired
                } catch {
                    try ensurePollCurrent(epoch)
                    scheduleCloudBackoff(for: error)
                    if lanSucceededDids.isEmpty {
                        throw error
                    }
                    emitSnapshot(closesAwayGap: false)
                }
            }
        case .immediateRefresh:
            try await discover(api, expectedEpoch: epoch)
            try await poll(api, dids: nil, expectedEpoch: epoch)
        case .homeSwitch:
            try await discover(api, expectedEpoch: epoch)
            try ensurePollCurrent(epoch)
            lastPolledSelection = selectedHomeLoader()
            // Publish the newly discovered device list immediately before slower property/status reads.
            emitSnapshot(closesAwayGap: false)
            try await poll(api, dids: nil, expectedEpoch: epoch)
        case .lanRetry(let retry):
            try await executeLANRetry(api, retry: retry, expectedEpoch: epoch)
        }
        try ensurePollCurrent(epoch)
        reportConnected()
    }

    private func runTrackedPoll(
        _ api: any MiCloudAPI,
        epoch: UInt64,
        operation: PollOperation
    ) async throws {
        guard pollEpoch == epoch, !isShutDown else { throw PollAbort.superseded }
        isPolling = true
        let task = Task<Void, any Error> {
            defer {
                if self.pollEpoch == epoch {
                    self.activePollTask = nil
                }
            }
            try await self.executePollBody(api, epoch: epoch, operation: operation)
        }
        activePollTask = task
        defer {
            if activePollTask == task {
                activePollTask = nil
            }
            if activePollTask == nil && pollEpoch == epoch {
                isPolling = false
                pendingRefreshAfterPoll = false
                pendingLANRetry = nil
            }
        }
        var pendingError: (any Error)?
        do {
            try await withTaskCancellationHandler {
                try await task.value
            } onCancel: {
                task.cancel()
            }
            if activePollTask == task {
                activePollTask = nil
            }
            try ensurePollCurrent(epoch)
        } catch PollAbort.superseded {
            throw PollAbort.superseded
        } catch is CancellationError {
            if pollEpoch != epoch { throw PollAbort.superseded }
            throw CancellationError()
        } catch MiCloudError.sessionExpired {
            guard pollEpoch == epoch, !isShutDown else { throw PollAbort.superseded }
            throw MiCloudError.sessionExpired
        } catch {
            guard pollEpoch == epoch, !isShutDown else { throw PollAbort.superseded }
            pendingError = error
        }

        while !Task.isCancelled && !isShutDown && pollEpoch == epoch {
            let retryValue = pendingLANRetry
            if let retryValue {
                pendingLANRetry = nil
                pendingError = nil
                if case .all = retryValue { pendingRefreshAfterPoll = false }
            } else if pendingError == nil, pendingRefreshAfterPoll {
                pendingRefreshAfterPoll = false
            } else {
                break
            }
            do {
                if let retryValue {
                    try await executeLANRetry(api, retry: retryValue, expectedEpoch: epoch)
                } else {
                    try await poll(api, dids: nil, expectedEpoch: epoch)
                }
            } catch PollAbort.superseded {
                throw PollAbort.superseded
            } catch is CancellationError {
                if pollEpoch != epoch { throw PollAbort.superseded }
                throw CancellationError()
            } catch MiCloudError.sessionExpired {
                throw MiCloudError.sessionExpired
            } catch {
                pendingError = error
            }
        }

        guard pollEpoch == epoch, !isShutDown else { throw PollAbort.superseded }
        if let pendingError {
            throw pendingError
        }
    }

    private func performCloudCall<T: Sendable>(_ body: () async throws -> T) async throws -> T {
        // Xiaomi issues no refresh token, so the same rejected credential can only 401 again:
        // a retry cannot succeed and a write would be sent twice. The credential is latched here
        // and every later call, wake refresh and command is refused until a new scan replaces it.
        if isSessionRejected { throw MiCloudError.sessionExpired }
        do {
            return try await body()
        } catch MiCloudError.sessionExpired {
            guard !Task.isCancelled && !isShutDown else { throw CancellationError() }
            if let rejected = session ?? currentSession() { latchRejection(rejected) }
            throw MiCloudError.sessionExpired
        }
    }

    /// The credential this provider would send today: a per-account child keeps its captured
    /// account, the legacy single-session provider re-reads its loader.
    private func currentSession() -> MiSession? {
        account?.session ?? sessionLoader()
    }

    private func isRejected(_ candidate: MiSession?) -> Bool {
        guard let candidate, let rejectedSession else { return false }
        return candidate.sharesCredentials(with: rejectedSession)
    }

    private var isSessionRejected: Bool {
        guard rejectedSession != nil else { return false }
        return isRejected(currentSession())
    }

    /// Keeps the refused credential out of every later request and sends the one re-auth event;
    /// a repeat must not re-open a prompt the user has already answered.
    private func latchRejection(_ rejected: MiSession) {
        rejectedSession = rejected
        guard !didReportSessionExpired else { return }
        didReportSessionExpired = true
        continuation?.yield(.sessionExpired(rejected))
    }

    /// Lifts the stop once the stored credential is no longer the rejected one (a second scan).
    private func clearRejectionIfCredentialChanged(_ candidate: MiSession) {
        guard let rejected = rejectedSession, !candidate.sharesCredentials(with: rejected) else { return }
        rejectedSession = nil
        didReportSessionExpired = false
    }

    // MARK: Polling Rhythm (#26)

    /// Called by the app when the panel opens or closes, the Mac sleeps or wakes, the screen locks, or
    /// Low Power Mode changes. Opening the panel or waking up polls right away if the data is older
    /// than the new interval.
    /// Declared `async` so it wins over the protocol's no-op default in async callers.
    public func setPollingContext(_ context: PollingContext) async {
        guard !isShutDown, context != pollingContext else { return }
        logger.info("Mi cloud polling: \(context.description, privacy: .public) (\(self.pollsSinceContextChange, privacy: .public) polls since last change)")
        if context.systemActive && !pollingContext.systemActive {
            pollRequested = true
            wakePollPending = true
            refreshSweepPending = true
        } else if !context.systemActive {
            wakePollPending = false
            lastWakePollAt = nil
        }
        pollingContext = context
        pollsSinceContextChange = 0
        waitTask?.cancel()
    }

    private var currentInterval: Duration? {
        PollingPolicy.interval(for: pollingContext, panelOpen: pollInterval, panelClosed: closedPollInterval)
    }

    /// Sleeps until the next poll is due. A context change wakes it to re-check, so the panel
    /// opening after a minute polls at once, and closing it stretches the wait.
    private func waitForNextPoll() async throws {
        while true {
            try Task.checkCancellation()
            if let running = activePollTask {
                _ = try? await running.value
                if activePollTask == running {
                    await Task.yield()
                }
                continue
            }
            guard let interval = currentInterval else {
                await sleepUntilWoken(for: nil)
                continue
            }
            if pollRequested { return }
            let remaining = (lastFullPollAt ?? .now).advanced(by: interval) - ContinuousClock.now
            guard remaining > .zero else { return }
            await sleepUntilWoken(for: remaining)
        }
    }

    private func waitWhilePaused() async {
        while !Task.isCancelled, currentInterval == nil {
            await sleepUntilWoken(for: nil)
        }
    }

    /// Sleeps for `duration` (an hour when nil), returning early on `setPollingContext` or cancellation.
    private func sleepUntilWoken(for duration: Duration?) async {
        let sleeper = Task<Void, Never> { _ = try? await Task.sleep(for: duration ?? .seconds(3600)) }
        waitTask = sleeper
        await withTaskCancellationHandler {
            await sleeper.value
        } onCancel: {
            sleeper.cancel()
        }
        waitTask = nil
    }

    /// Drops the cached home so an expired account stops contributing devices to the merged panel.
    private func clearExpiredSnapshot() {
        api = nil
        if let session {
            topologyCache?.remove(accountID: MiAccount(session: session).id)
        }
        lastSavedTopology = nil
        manualScenes = []
        lastSceneRefresh = nil
        lanBindingsByDid.removeAll()
        lanHealthByDid.removeAll()
        didSeedLANBindingsFromCache = false
        lastBroadcastSweepAt = nil
        lastRefreshBroadcastSweepAt = nil
        refreshSweepPending = false
        pendingLANRetry = nil
        updateLocalNetworkDenied(false)
        lanSucceededDids.removeAll()
        lanTransportSucceededDids.removeAll()
        everObservedPropDids.removeAll()
        cloudRetryNotBefore = nil
        lastCloudError = nil
        hasLiveTopologyRefresh = false
        guard account != nil else { return }
        devices = []
        rooms = []
        sharedHomeDids.removeAll()
        values = [:]
        propertyCaptureEpochs.removeAll()
        capturesByDid.removeAll()
        cacheCreatedEpoch = .now
        emitSnapshot()
    }

    private var isCloudAllowed: Bool {
        guard let retryAt = cloudRetryNotBefore else { return true }
        return now() >= retryAt
    }

    private func scheduleCloudBackoff(for error: any Error) {
        let throttled = MiCloudClient.isRateLimitError(error)
        if throttled, let client = api as? MiCloudClient {
            cloudRetryNotBefore = now().addingTimeInterval(client.readCooldown)
            lastCloudError = error
            return
        }
        if throttled {
            cloudBackoffSeconds = max(cloudBackoffSeconds, 60)
        }
        cloudRetryNotBefore = now().addingTimeInterval(cloudBackoffSeconds)
        lastCloudError = error
        cloudBackoffSeconds = min(cloudBackoffSeconds * 2, throttled ? 900 : 60)
    }

    private func clearCloudBackoff() {
        cloudRetryNotBefore = nil
        cloudBackoffSeconds = 2
        lastCloudError = nil
    }

    private func report(_ error: any Error) {
        let message = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        logger.error("Mi cloud error: \(message, privacy: .public)")
        lastReportedConnected = false
        if (error as? MiCloudError) == .sessionExpired, let rejected = session ?? currentSession() {
            latchRejection(rejected)
        }
        continuation?.yield(.statusChanged(.disconnected(message)))
    }

    /// Clears a disconnect reported by a failed poll after the cloud answers again.
    private func reportConnected() {
        guard !lastReportedConnected else { return }
        lastReportedConnected = true
        continuation?.yield(.statusChanged(.connected))
    }

    // MARK: Discovery & Polling

    private func seedTopologyFromCache(for session: MiSession) async -> Bool {
        guard let cached = topologyCache?.load(for: session), !cached.devices.isEmpty else {
            return false
        }
        devices = cached.devices
        rooms = cached.rooms
        manualScenes = cached.manualScenes
        groupMembersByGroup = cached.groupMembersByGroup
        lastSavedTopology = cached
        didSeedLANBindingsFromCache = true
        reconcileLANEndpoints(devices, seededDiscoveredIPs: cached.discoveredLANIPsByDid)
        await loadMissingSpecs()
        return true
    }

    private func discover(_ api: any MiCloudAPI, expectedEpoch: UInt64? = nil) async throws {
        try ensurePollCurrent(expectedEpoch)
        if devices.isEmpty, !hasLiveTopologyRefresh, let session, await seedTopologyFromCache(for: session) {
            try ensurePollCurrent(expectedEpoch)
            emitSnapshot(closesAwayGap: false, markAllTelemetryStale: true)
        }
        if !devices.isEmpty && !isCloudAllowed {
            return
        }
        do {
            // Rooms first: they name the shared-home devices the unfiltered device list leaves out (#134).
            let outcome = try await performCloudCall { try await MiCloudDiscovery.rooms(api) }
            try ensurePollCurrent(expectedEpoch)
            let fetchedRooms = outcome.error == nil ? outcome.rooms : nil
            let roomsError = outcome.error
            let loggedRooms = fetchedRooms ?? rooms
            logger.info("Mi cloud rooms: \(loggedRooms.count, privacy: .public), homes: \(Self.homeOptions(from: loggedRooms).count, privacy: .public)")
            try await refreshDeviceList(
                api,
                roomsOverride: fetchedRooms,
                retryUnresolved: true,
                refreshScenes: false,
                expectedEpoch: expectedEpoch
            )
            try ensurePollCurrent(expectedEpoch)
            if roomsError == nil {
                try await refreshManualScenes(api)
                try ensurePollCurrent(expectedEpoch)
                persistTopologyIfNeeded()
            }
            // An account whose only devices live in a home shared with it has an empty device list until
            // `homeRooms()` names that home. Reporting connected + empty hides that failure, so a broken
            // room list surfaces as the error it is (#76, #67). An account with direct devices still
            // degrades to 全屋, which is what the room-less snapshot is for.
            if devices.isEmpty, let roomsError { throw roomsError }
        } catch PollAbort.superseded {
            throw PollAbort.superseded
        } catch is CancellationError {
            if let expectedEpoch, pollEpoch != expectedEpoch { throw PollAbort.superseded }
            throw CancellationError()
        } catch MiCloudError.sessionExpired {
            throw MiCloudError.sessionExpired
        } catch {
            try ensurePollCurrent(expectedEpoch)
            if devices.isEmpty, localClient != nil, let session, await seedTopologyFromCache(for: session) {
                try ensurePollCurrent(expectedEpoch)
                scheduleCloudBackoff(for: error)
                return
            }
            if !devices.isEmpty, (!lanSucceededDids.isEmpty || hasActiveLANEndpointInScope()) {
                scheduleCloudBackoff(for: error)
                return
            }
            throw error
        }
    }

    /// Room dids the by-did lookup returned nothing for (IR remotes, removed devices); the periodic
    /// refresh skips them so it does not spend a request on them every time.
    private var unresolvedRoomDids: Set<String> = []

    private func refreshManualScenes(_ api: any MiCloudAPI) async throws {
        let started = now()
        guard lastSceneRefresh.map({ started.timeIntervalSince($0) >= 600 }) ?? true,
              let session else { return }

        var seen = Set<String>()
        var refreshed: [MiCloudScene] = []
        for room in rooms where !room.homeId.isEmpty && !seen.contains(room.homeId) {
            guard let owner = MiCloudScene.ownerUid(for: room, userId: session.userId),
                  !owner.isEmpty else { continue }
            seen.insert(room.homeId)
            do {
                refreshed += try await performCloudCall {
                    try await api.manualScenes(homeId: room.homeId, ownerUid: owner)
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch MiCloudError.sessionExpired {
                throw MiCloudError.sessionExpired
            } catch {
                refreshed += manualScenes.filter { $0.homeId == room.homeId && $0.ownerUid == owner }
            }
        }
        lastSceneRefresh = started
        manualScenes = refreshed
    }

    private func refreshDeviceList(
        _ api: any MiCloudAPI,
        roomsOverride: [MiRoom]? = nil,
        retryUnresolved: Bool = false,
        refreshScenes: Bool = true,
        expectedEpoch: UInt64? = nil
    ) async throws {
        try ensurePollCurrent(expectedEpoch)
        let currentRooms = roomsOverride ?? rooms
        let previousUnresolved = (roomsOverride != nil && roomsOverride != rooms) ? [] : unresolvedRoomDids
        let outcome = try await performCloudCall {
            try await MiCloudDiscovery.devices(
                api,
                rooms: currentRooms,
                retryUnresolved: retryUnresolved,
                previousUnresolved: previousUnresolved
            )
        }
        try ensurePollCurrent(expectedEpoch)
        unresolvedRoomDids = outcome.unresolvedRoomDids
        rooms = outcome.rooms
        devices = outcome.devices
        if !didSeedLANBindingsFromCache {
            didSeedLANBindingsFromCache = true
            if let session, let cached = topologyCache?.load(for: session) {
                lastSavedTopology = cached
                reconcileLANEndpoints(cached.devices, seededDiscoveredIPs: cached.discoveredLANIPsByDid)
            }
        }
        reconcileLANEndpoints(devices)
        try await refreshGroupMembers(api)
        try ensurePollCurrent(expectedEpoch)
        if refreshScenes {
            try await refreshManualScenes(api)
            try ensurePollCurrent(expectedEpoch)
        }
        persistTopologyIfNeeded()
        hasLiveTopologyRefresh = true
        await loadMissingSpecs()
        try ensurePollCurrent(expectedEpoch)

        var unsupported: Set<String> = []
        var supported = 0
        for d in devices {
            if let spec = specsByModel[d.model], MiotSynthesizer.supportedServiceName(for: spec) != nil {
                supported += 1
            } else {
                unsupported.insert(d.model)
            }
        }
        let online = devices.filter(\.isOnline).count
        logger.info("Mi cloud devices: \(self.devices.count, privacy: .public) total, \(online, privacy: .public) online, \(supported, privacy: .public) supported")
        if !unsupported.isEmpty {
            logger.notice("Unsupported models (skipped): \(unsupported.sorted().joined(separator: ", "), privacy: .public)")
        }
    }

    /// Fetches light-group membership for the listed `group.*` cards so the panel can fold their
    /// member lights into one card (#189). A failed lookup clears the cache: showing a member
    /// twice beats hiding a light whose group query went stale.
    private func refreshGroupMembers(_ api: any MiCloudAPI) async throws {
        var seen: Set<String> = []
        let groupDids = devices.map(\.did).filter { $0.hasPrefix("group.") && seen.insert($0).inserted }
        guard !groupDids.isEmpty else {
            groupMembersByGroup = [:]
            return
        }
        do {
            groupMembersByGroup = try await performCloudCall {
                try await api.lightGroupMembers(groupDids: groupDids)
            }
        } catch MiCloudError.sessionExpired {
            throw MiCloudError.sessionExpired
        } catch {
            groupMembersByGroup = [:]
            logger.error("Light-group member lookup failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    /// Member did → owning group did for cards in `devices`, in device-list order. Members or groups
    /// outside this home are omitted, so switching homes cannot hide a light through a stale group.
    static func deviceGroupOwners(
        membersByGroup: [String: [String]],
        devices: [MiDeviceRecord]
    ) -> [String: String] {
        let listed = Set(devices.map(\.did))
        var owners: [String: String] = [:]
        for device in devices {
            guard device.did.hasPrefix("group."), let memberDids = membersByGroup[device.did] else { continue }
            for did in memberDids where listed.contains(did) && owners[did] == nil {
                owners[did] = device.did
            }
        }
        return owners
    }

    private struct SpecLoadOutcome: Sendable {
        let model: String
        let spec: MiotDeviceSpec?
        let errorDescription: String?
    }

    private func loadMissingSpecs() async {
        struct SpecRequest: Sendable {
            var specType: String?
            var name: String
        }
        var pending: [String: SpecRequest] = [:]
        for device in devices where (specsByModel[device.model] == nil || fallbackSpecModels.contains(device.model))
            && pending[device.model] == nil {
            pending[device.model] = SpecRequest(specType: device.specType, name: device.name)
        }
        guard !pending.isEmpty else { return }
        let source = specSource
        let entries = Array(pending)
        let maxConcurrency = 6
        let loaded = await withTaskGroup(of: SpecLoadOutcome.self) { group in
            var iterator = entries.makeIterator()
            func enqueueNext() {
                guard let (model, request) = iterator.next() else { return }
                let specType = request.specType
                let name = request.name
                group.addTask {
                    do {
                        if let spec = try await source.spec(model: model, specType: specType) {
                            return SpecLoadOutcome(model: model, spec: spec, errorDescription: nil)
                        }
                    } catch {
                        return SpecLoadOutcome(
                            model: model,
                            spec: MiotFallbackSpec.infer(model: model, name: name),
                            errorDescription: error.localizedDescription
                        )
                    }
                    return SpecLoadOutcome(
                        model: model,
                        spec: MiotFallbackSpec.infer(model: model, name: name),
                        errorDescription: nil
                    )
                }
            }
            for _ in 0..<min(maxConcurrency, entries.count) {
                enqueueNext()
            }
            var out: [SpecLoadOutcome] = []
            for await result in group {
                out.append(result)
                enqueueNext()
            }
            return out
        }
        for outcome in loaded {
            if let spec = outcome.spec {
                specsByModel[outcome.model] = spec
                if Self.isFallbackSpec(spec) {
                    fallbackSpecModels.insert(outcome.model)
                } else {
                    fallbackSpecModels.remove(outcome.model)
                }
            }
            if let error = outcome.errorDescription {
                logger.error("Spec load failed for \(outcome.model, privacy: .public): \(error, privacy: .public); using the read-only fallback")
            }
        }
    }

    /// The bundled fallback table tags every URN with `fallback` as its vendor segment (#30), so a
    /// guessed spec cannot masquerade as a released one and stop the retry.
    static func isFallbackSpec(_ spec: MiotDeviceSpec) -> Bool {
        spec.type.split(separator: ":").dropFirst(5).first == "fallback"
    }

    private struct HybridPropReadOutcome {
        let values: [MiotPropKey: JSONValue]
        let completedKeys: [MiotPropKey]
        let lanSucceededDids: Set<String>
        let lanTransportSucceededDids: Set<String>
        let cloudError: (any Error)?
    }

    /// Reads the selected home's devices only (all homes when none is selected) (#26).
    @discardableResult
    private func poll(
        _ api: any MiCloudAPI,
        dids: Set<String>?,
        allowBroadcastSweepOnFailure: Bool = false,
        expectedEpoch: UInt64? = nil
    ) async throws -> Set<MiotPropKey> {
        let outcome = try await pollOutcome(
            api,
            dids: dids,
            allowBroadcastSweepOnFailure: allowBroadcastSweepOnFailure,
            expectedEpoch: expectedEpoch
        )
        if let cloudError = outcome.cloudError {
            throw cloudError
        }
        return outcome.freshKeys
    }

    private func pollOutcome(
        _ api: any MiCloudAPI,
        dids: Set<String>?,
        allowBroadcastSweepOnFailure: Bool = false,
        expectedEpoch: UInt64? = nil
    ) async throws -> (freshKeys: Set<MiotPropKey>, cloudError: (any Error)?) {
        try ensurePollCurrent(expectedEpoch)
        let allowCooldownSweep: Bool
        if dids == nil {
            lastPolledSelection = selectedHomeLoader()
            pendingRefreshAfterPoll = false
            allowCooldownSweep = refreshSweepPending
            refreshSweepPending = false
        } else {
            allowCooldownSweep = false
        }
        let plan = pollPlan()
        let keys = plan.keys(for: dids)
        var freshKeys: Set<MiotPropKey> = []
        func markFullPollCompleted() {
            lastFullPollAt = .now
            if wakePollPending {
                wakePollPending = false
                lastWakePollAt = .now
            }
            pollRequested = false
            pollsSinceContextChange += 1
        }
        if !keys.isEmpty {
            let pollCapturedEpoch = ContinuousClock.now
            let outcome = try await fetchPropsHybrid(
                api: api,
                keys: keys,
                recordByDid: plan.records,
                allowCooldownSweep: allowCooldownSweep,
                allowBroadcastSweepOnFailure: allowBroadcastSweepOnFailure
            )
            try ensurePollCurrent(expectedEpoch)
            if dids == nil {
                lanSucceededDids = outcome.lanSucceededDids
                refreshedDids.formUnion(lanTransportSucceededDids.symmetricDifference(outcome.lanTransportSucceededDids))
                lanTransportSucceededDids = outcome.lanTransportSucceededDids
            } else if let dids {
                lanSucceededDids.subtract(dids)
                lanSucceededDids.formUnion(outcome.lanSucceededDids)
                refreshedDids.formUnion(dids)
                lanTransportSucceededDids.subtract(dids)
                lanTransportSucceededDids.formUnion(outcome.lanTransportSucceededDids)
            }
            let freshValues = outcome.values.filter {
                propertyCaptureEpochs[$0.key].map { $0 <= pollCapturedEpoch } ?? true
            }
            freshKeys = Set(freshValues.keys)
            everObservedPropDids.formUnion(outcome.values.keys.map(\.did))
            let requestedLocks = outcome.completedKeys.filter(plan.lockKeys.contains).filter {
                propertyCaptureEpochs[$0].map { $0 <= pollCapturedEpoch } ?? true
            }
            for key in freshKeys.union(requestedLocks) {
                propertyCaptureEpochs[key] = pollCapturedEpoch
                refreshedDids.insert(key.did)
                capturesByDid[key.did] = max(capturesByDid[key.did] ?? pollCapturedEpoch, pollCapturedEpoch)
            }
            let clearedCachedLock = requestedLocks.contains { outcome.values[$0] == nil && values[$0] != nil }
            // Keep changes across awaits and partial failures until an emission consumes them.
            changedDids.formUnion(Self.applyPropRead(&values, fresh: freshValues, requestedLockKeys: requestedLocks))
            if let cloudError = outcome.cloudError {
                if lanSucceededDids.isEmpty {
                    if !outcome.values.isEmpty || clearedCachedLock {
                        emitSnapshot(closesAwayGap: false)
                    }
                    return (freshKeys, cloudError)
                }
                if dids == nil { markFullPollCompleted() }
                emitSnapshot(closesAwayGap: false)
                return (freshKeys, nil)
            }
        } else if dids == nil {
            lanSucceededDids = []
            refreshedDids.formUnion(lanTransportSucceededDids)
            lanTransportSucceededDids = []
        }
        if dids == nil,
           lanSucceededDids.isEmpty,
           !isCloudAllowed || !hasLiveTopologyRefresh,
           let lastCloudError {
            return (freshKeys, lastCloudError)
        }
        if dids == nil {
            if isCloudAllowed {
                clearCloudBackoff()
                try await pollDoorbellEvents(api, scopedDevices: plan.devices)
                try ensurePollCurrent(expectedEpoch)
            }
            markFullPollCompleted()
        }
        try ensurePollCurrent(expectedEpoch)
        emitSnapshot(closesAwayGap: dids == nil && cloudRetryNotBefore == nil)
        return (freshKeys, nil)
    }

    private func fetchPropsHybrid(
        api: any MiCloudAPI,
        keys: [MiotPropKey],
        recordByDid: [String: MiDeviceRecord],
        allowCooldownSweep: Bool = false,
        allowBroadcastSweepOnFailure: Bool = false
    ) async throws -> HybridPropReadOutcome {
        let cloudAllowed = isCloudAllowed
        guard let localClient else {
            if !cloudAllowed, let lastCloudError {
                throw lastCloudError
            }
            do {
                let cloudValues = try await performCloudCall {
                    try await api.getProps(keys)
                }
                clearCloudBackoff()
                everObservedPropDids.formUnion(cloudValues.keys.map(\.did))
                return HybridPropReadOutcome(
                    values: cloudValues,
                    completedKeys: keys,
                    lanSucceededDids: [],
                    lanTransportSucceededDids: [],
                    cloudError: nil
                )
            } catch is CancellationError {
                throw CancellationError()
            } catch MiCloudError.sessionExpired {
                throw MiCloudError.sessionExpired
            } catch {
                scheduleCloudBackoff(for: error)
                throw error
            }
        }

        var lanEndpoints: [String: MiIODeviceEndpoint] = [:]
        var lanKeysByDid: [String: [MiotPropKey]] = [:]
        var cooldownSweepKeysByDid: [String: [MiotPropKey]] = [:]
        var cloudKeys: [MiotPropKey] = []

        for key in keys {
            if let record = recordByDid[key.did], let endpoint = lanEndpoint(for: record) {
                lanEndpoints[key.did] = endpoint
                lanKeysByDid[key.did, default: []].append(key)
            } else if allowCooldownSweep,
                      let record = recordByDid[key.did],
                      lanEligibleEndpointIgnoringCooldown(for: record) != nil {
                cooldownSweepKeysByDid[key.did, default: []].append(key)
            } else {
                cloudKeys.append(key)
            }
        }

        struct LANPollResult: Sendable {
            let did: String
            let values: [MiotPropKey: JSONValue]?
            let rttMs: Int?
            let keys: [MiotPropKey]
            let error: (any Error)?
        }

        var combined: [MiotPropKey: JSONValue] = [:]
        var lanAnsweredKeys: [MiotPropKey] = []
        var pollLanSucceededDids: Set<String> = []
        var pollLanTransportSucceededDids: Set<String> = []
        var failedOutcomes: [LANPollResult] = []
        var shouldSweep = false
        if !lanKeysByDid.isEmpty {
            var remainingLANKeysByDid = lanKeysByDid
            var probeOutcome: LANPollResult?
            if isLocalNetworkDenied, let probeDid = remainingLANKeysByDid.keys.sorted().first,
               let probeKeys = remainingLANKeysByDid[probeDid], let probeEndpoint = lanEndpoints[probeDid] {
                do {
                    let resultValues = try await localClient.getProps(probeKeys, endpoint: probeEndpoint)
                    let rttMs = await localClient.lastRoundTripMs(for: probeDid)
                    probeOutcome = LANPollResult(did: probeDid, values: resultValues, rttMs: rttMs, keys: probeKeys, error: nil)
                    remainingLANKeysByDid.removeValue(forKey: probeDid)
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    if (error as? MiIOError) == .localNetworkDenied {
                        recordLANFailure(did: probeDid, error: error)
                        for did in remainingLANKeysByDid.keys where did != probeDid {
                            var state = lanHealthByDid[did] ?? LANHealthState()
                            state.lastErrorWasLocalNetworkDenied = true
                            state.cooldownUntil = nil
                            refreshedDids.insert(did)
                            lanHealthByDid[did] = state
                            lanSucceededDids.remove(did)
                            lanTransportSucceededDids.remove(did)
                        }
                        for (_, deviceKeys) in remainingLANKeysByDid {
                            cloudKeys.append(contentsOf: deviceKeys)
                        }
                        remainingLANKeysByDid.removeAll()
                    } else {
                        probeOutcome = LANPollResult(did: probeDid, values: nil, rttMs: nil, keys: probeKeys, error: error)
                        remainingLANKeysByDid.removeValue(forKey: probeDid)
                    }
                }
            }

            var lanResults = await withTaskGroup(of: LANPollResult.self) { group in
                for (did, deviceKeys) in remainingLANKeysByDid {
                    guard let endpoint = lanEndpoints[did] else { continue }
                    group.addTask {
                        do {
                            let result = try await localClient.getProps(deviceKeys, endpoint: endpoint)
                            let rttMs = await localClient.lastRoundTripMs(for: did)
                            return LANPollResult(did: did, values: result, rttMs: rttMs, keys: deviceKeys, error: nil)
                        } catch {
                            return LANPollResult(did: did, values: nil, rttMs: nil, keys: deviceKeys, error: error)
                        }
                    }
                }
                var out: [LANPollResult] = []
                for await item in group { out.append(item) }
                return out
            }
            if let probeOutcome {
                lanResults.insert(probeOutcome, at: 0)
            }

            let batchSawLocalNetworkDenied = lanResults.contains { ($0.error as? MiIOError) == .localNetworkDenied }
            let batchProvedPermissionGranted = !batchSawLocalNetworkDenied && lanResults.contains { outcome in
                guard let err = outcome.error else { return outcome.values != nil }
                return MiIOError.provesPacketCrossedPermissionBoundary(err)
            }
            if batchProvedPermissionGranted, isLocalNetworkDenied {
                updateLocalNetworkDenied(false)
            }
            for outcome in lanResults {
                if let err = outcome.error {
                    if err is CancellationError { throw CancellationError() }
                    recordLANFailure(
                        did: outcome.did,
                        error: err,
                        allowClearingDenied: !batchSawLocalNetworkDenied,
                        batchSawLocalNetworkDenied: batchSawLocalNetworkDenied
                    )
                    failedOutcomes.append(outcome)
                    if !batchSawLocalNetworkDenied,
                       (err as? MiIOError) != .localNetworkDenied,
                       !Self.isUnsupportedLocalMiot(err),
                       (allowBroadcastSweepOnFailure || (lanHealthByDid[outcome.did]?.consecutiveFailures ?? 0) >= lanFailureThreshold) { shouldSweep = true }
                } else if let resultValues = outcome.values {
                    let missingKeys = outcome.keys.filter { resultValues[$0] == nil }
                    recordLANSuccess(did: outcome.did, rttMs: outcome.rttMs, allowClearingDenied: !batchSawLocalNetworkDenied)
                    pollLanTransportSucceededDids.insert(outcome.did)
                    if !resultValues.isEmpty || outcome.keys.isEmpty {
                        pollLanSucceededDids.insert(outcome.did)
                    }
                    if !resultValues.isEmpty { combined.merge(resultValues) { _, new in new } }
                    // Even an all-nonzero reply completed the read attempt; keep its keys in
                    // completedKeys so failed cloud fallback still clears stale door-state claims.
                    lanAnsweredKeys.append(contentsOf: outcome.keys)
                    if !missingKeys.isEmpty {
                        cloudKeys.append(contentsOf: missingKeys)
                    }
                }
            }
            if batchSawLocalNetworkDenied {
                updateLocalNetworkDenied(true)
                shouldSweep = false
            }
        }

        var recoveredDids: Set<String> = []
        let sweepPermitted = allowCooldownSweep ? canRunRefreshBroadcastSweep() : canRunBroadcastSweep()
        if (shouldSweep || !cooldownSweepKeysByDid.isEmpty) && !isLocalNetworkDenied && sweepPermitted {
            var seenCandidateDids: Set<String> = []
            var retryKeysByDid: [String: [MiotPropKey]] = [:]
            var candidates: [MiIODeviceCandidate] = []
            for outcome in failedOutcomes where (outcome.error as? MiIOError) != .localNetworkDenied
                && !(outcome.error.map(Self.isUnsupportedLocalMiot) ?? false) {
                retryKeysByDid[outcome.did] = outcome.keys
                let token = lanBindingsByDid[outcome.did]?.token ?? recordByDid[outcome.did]?.token ?? ""
                if seenCandidateDids.insert(outcome.did).inserted, MiIOPacket.validateToken(token) != nil {
                    candidates.append(MiIODeviceCandidate(did: outcome.did, token: token))
                }
            }
            for did in cooldownSweepKeysByDid.keys.sorted() {
                if let cooldownKeys = cooldownSweepKeysByDid[did], retryKeysByDid[did] == nil {
                    retryKeysByDid[did] = cooldownKeys
                }
                let token = lanBindingsByDid[did]?.token ?? recordByDid[did]?.token ?? ""
                if seenCandidateDids.insert(did).inserted, MiIOPacket.validateToken(token) != nil {
                    candidates.append(MiIODeviceCandidate(did: did, token: token))
                }
            }
            if !candidates.isEmpty {
                let sweepTimestamp = now()
                lastBroadcastSweepAt = sweepTimestamp
                if allowCooldownSweep {
                    lastRefreshBroadcastSweepAt = sweepTimestamp
                }
                let candidateDidSet = Set(candidates.map(\.did))
                let excludedIPs = Set(pollLanTransportSucceededDids.compactMap { lanEndpoints[$0]?.ip })
                let knownNumericDids = Set(
                    devices.lazy
                        .filter { $0.splitParentDid == nil && !candidateDidSet.contains($0.miotDid) }
                        .compactMap { UInt64($0.miotDid) }
                )
                do {
                    let discovered = try await localClient.discoverEndpoints(
                        for: candidates,
                        excludedIPs: excludedIPs,
                        knownNumericDids: knownNumericDids
                    )
                    if !discovered.isEmpty {
                        applyBroadcastRecoveredEndpoints(discovered)
                        var completedPostSendRetryDids: Set<String> = []
                        for candidate in candidates where discovered[candidate.did] != nil {
                            let did = candidate.did
                            guard let retryKeys = retryKeysByDid[did],
                                  let record = recordByDid[did],
                                  let endpoint = lanEndpoint(for: record) else { continue }
                            do {
                                let retryValues = try await localClient.getProps(retryKeys, endpoint: endpoint)
                                completedPostSendRetryDids.insert(did)
                                recordLANSuccess(did: did, rttMs: await localClient.lastRoundTripMs(for: did))
                                pollLanTransportSucceededDids.insert(did)
                                if !retryValues.isEmpty || retryKeys.isEmpty {
                                    pollLanSucceededDids.insert(did)
                                }
                                recoveredDids.insert(did)
                                if !retryValues.isEmpty { combined.merge(retryValues) { _, new in new } }
                                lanAnsweredKeys.append(contentsOf: retryKeys)
                                cloudKeys.append(contentsOf: retryKeys.filter { retryValues[$0] == nil })
                            } catch is CancellationError { throw CancellationError() }
                            catch {
                                if (error as? MiIOError) == .localNetworkDenied {
                                    for remaining in candidates where !completedPostSendRetryDids.contains(remaining.did) {
                                        recordLANFailure(did: remaining.did, error: MiIOError.localNetworkDenied)
                                    }
                                    updateLocalNetworkDenied(true)
                                    break
                                }
                                if MiIOError.provesPacketCrossedPermissionBoundary(error) {
                                    completedPostSendRetryDids.insert(did)
                                }
                                recordLANFailure(did: did, error: error)
                            }
                        }
                    }
                } catch is CancellationError { throw CancellationError() }
                catch let error as MiIOError where error == .shutDown { throw error }
                catch let error as MiIOError where error == .localNetworkDenied {
                    for candidate in candidates {
                        recordLANFailure(did: candidate.did, error: MiIOError.localNetworkDenied)
                    }
                    updateLocalNetworkDenied(true)
                }
                catch { logger.debug("LAN broadcast sweep failed: \(error.localizedDescription, privacy: .public)") }
            }
        }
        for outcome in failedOutcomes where !recoveredDids.contains(outcome.did) {
            cloudKeys.append(contentsOf: outcome.keys)
        }
        for (did, cooldownKeys) in cooldownSweepKeysByDid where !recoveredDids.contains(did) {
            cloudKeys.append(contentsOf: cooldownKeys)
        }

        if !cloudKeys.isEmpty {
            if cloudAllowed {
                do {
                    let cloudValues = try await performCloudCall {
                        try await api.getProps(cloudKeys)
                    }
                    clearCloudBackoff()
                    combined.merge(cloudValues) { _, new in new }
                } catch is CancellationError {
                    throw CancellationError()
                } catch MiCloudError.sessionExpired {
                    throw MiCloudError.sessionExpired
                } catch {
                    scheduleCloudBackoff(for: error)
                    if combined.isEmpty && lanAnsweredKeys.isEmpty && pollLanSucceededDids.isEmpty {
                        throw error
                    }
                    return HybridPropReadOutcome(
                        values: combined,
                        completedKeys: lanAnsweredKeys,
                        lanSucceededDids: pollLanSucceededDids,
                        lanTransportSucceededDids: pollLanTransportSucceededDids,
                        cloudError: error
                    )
                }
            } else {
                if combined.isEmpty && lanAnsweredKeys.isEmpty && pollLanSucceededDids.isEmpty {
                    if let lastCloudError {
                        throw lastCloudError
                    }
                }
                return HybridPropReadOutcome(
                    values: combined,
                    completedKeys: lanAnsweredKeys,
                    lanSucceededDids: pollLanSucceededDids,
                    lanTransportSucceededDids: pollLanTransportSucceededDids,
                    cloudError: lastCloudError
                )
            }
        }
        return HybridPropReadOutcome(
            values: combined,
            completedKeys: keys,
            lanSucceededDids: pollLanSucceededDids,
            lanTransportSucceededDids: pollLanTransportSucceededDids,
            cloudError: nil
        )
    }

    // MARK: - Hybrid LAN Eligibility & Cooldown

    private func persistTopologyIfNeeded() {
        guard let topologyCache, let session else { return }
        if devices.isEmpty && manualScenes.isEmpty {
            topologyCache.remove(accountID: MiAccount(session: session).id)
            lastSavedTopology = nil
            return
        }
        var discoveredIPs: [String: String] = [:]
        for record in devices where record.splitParentDid == nil {
            let did = record.miotDid
            if let b = lanBindingsByDid[did], b.usedBroadcastRecovery, let ip = b.discoveredIP, LocalMiIOClient.isPrivateRFC1918IPv4(ip) {
                discoveredIPs[did] = ip
            }
        }
        guard lastSavedTopology?.devices != devices || lastSavedTopology?.rooms != rooms
            || lastSavedTopology?.manualScenes != manualScenes
            || lastSavedTopology?.groupMembersByGroup != groupMembersByGroup
            || lastSavedTopology?.discoveredLANIPsByDid != discoveredIPs else { return }
        let snapshot = CachedMiTopology(savedAt: now(), devices: devices, rooms: rooms, manualScenes: manualScenes, groupMembersByGroup: groupMembersByGroup, discoveredLANIPsByDid: discoveredIPs)
        topologyCache.save(snapshot, for: session)
        lastSavedTopology = snapshot
    }

    private func canRunBroadcastSweep() -> Bool {
        lastBroadcastSweepAt.map { now().timeIntervalSince($0) >= broadcastSweepMinInterval } ?? true
    }

    private func canRunRefreshBroadcastSweep() -> Bool {
        lastRefreshBroadcastSweepAt.map { now().timeIntervalSince($0) >= broadcastSweepMinInterval } ?? true
    }

    private func applyBroadcastRecoveredEndpoints(_ discovered: [String: String]) {
        for (did, newIP) in discovered where LocalMiIOClient.isPrivateRFC1918IPv4(newIP) {
            if var binding = lanBindingsByDid[did] {
                binding.discoveredIP = newIP; lanBindingsByDid[did] = binding
            } else if let record = devices.first(where: { $0.miotDid == did && $0.splitParentDid == nil }) ?? devices.first(where: { $0.miotDid == did }),
                      let token = record.token?.trimmingCharacters(in: .whitespacesAndNewlines), !token.isEmpty {
                lanBindingsByDid[did] = LANEndpointBinding(cloudIP: record.localIp?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "", discoveredIP: newIP, token: token)
            }
            refreshedDids.insert(did)
            lanHealthByDid[did] = LANHealthState()
        }
        persistTopologyIfNeeded()
    }

    private func updateLocalNetworkDenied(_ denied: Bool) {
        if !denied {
            for (did, var state) in lanHealthByDid where state.lastErrorWasLocalNetworkDenied {
                state.cooldownUntil = nil
                state.lastErrorWasLocalNetworkDenied = false
                refreshedDids.insert(did)
                lanHealthByDid[did] = state
            }
        }
        guard isLocalNetworkDenied != denied else { return }
        isLocalNetworkDenied = denied
        continuation?.yield(.localNetworkPermissionChanged(denied ? [.xiaomiLAN] : []))
    }

    private func prepareLocalNetworkRetryOnRefresh() {
        guard isLocalNetworkDenied else { return }
        for (did, var state) in lanHealthByDid where state.cooldownUntil != nil {
            state.cooldownUntil = nil
            refreshedDids.insert(did)
            lanHealthByDid[did] = state
        }
    }

    private func reconcileLANEndpoints(_ records: [MiDeviceRecord], seededDiscoveredIPs: [String: String] = [:]) {
        sharedHomeDids = Set(rooms.lazy.filter(\.isSharedHome).flatMap(\.dids))
        let activeDids = Set(records.map(\.miotDid))
        refreshedDids.formUnion(activeDids)
        for did in Array(lanBindingsByDid.keys) where !activeDids.contains(did) {
            lanBindingsByDid.removeValue(forKey: did)
            lanHealthByDid.removeValue(forKey: did)
        }
        for record in records where record.splitParentDid == nil {
            let did = record.miotDid
            let ip = record.localIp?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let token = record.token?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard !token.isEmpty, LocalMiIOClient.isLANEligiblePID(record.pid) else {
                lanBindingsByDid.removeValue(forKey: did); lanHealthByDid.removeValue(forKey: did); continue
            }
            let seeded = seededDiscoveredIPs[did]?.trimmingCharacters(in: .whitespacesAndNewlines)
            let validSeeded = (seeded.map(LocalMiIOClient.isPrivateRFC1918IPv4) == true && seeded != ip) ? seeded : nil
            if var binding = lanBindingsByDid[did] {
                if binding.reconcile(newCloudIP: ip, newToken: token) { lanHealthByDid.removeValue(forKey: did) }
                if let validSeeded, binding.discoveredIP == nil { binding.discoveredIP = validSeeded }
                lanBindingsByDid[did] = binding
            } else {
                lanBindingsByDid[did] = LANEndpointBinding(cloudIP: ip, discoveredIP: validSeeded, token: token)
            }
        }
    }

    private static func isUnsupportedLocalMiot(_ error: any Error) -> Bool {
        if case .unsupportedLocalMiot = error as? MiIOError { return true }
        return false
    }

    private func lanEligibleEndpointIgnoringCooldown(for record: MiDeviceRecord) -> MiIODeviceEndpoint? {
        let binding = lanBindingsByDid[record.miotDid]
        guard localClient != nil,
              lanHealthByDid[record.miotDid]?.localMiotUnsupported != true,
              record.isOnline,
              !record.isShared,
              !sharedHomeDids.contains(record.did),
              !sharedHomeDids.contains(record.miotDid),
              record.splitParentDid == nil,
              !record.did.hasPrefix("group."),
              LocalMiIOClient.isLANEligiblePID(record.pid),
              let ip = (binding?.effectiveIP ?? record.localIp)?.trimmingCharacters(in: .whitespacesAndNewlines),
              LocalMiIOClient.isPrivateRFC1918IPv4(ip),
              let token = (binding?.token ?? record.token)?.trimmingCharacters(in: .whitespacesAndNewlines),
              MiIOPacket.validateToken(token) != nil else {
            return nil
        }
        return MiIODeviceEndpoint(did: record.miotDid, ip: ip, token: token)
    }

    private func lanEndpoint(for record: MiDeviceRecord) -> MiIODeviceEndpoint? {
        guard let endpoint = lanEligibleEndpointIgnoringCooldown(for: record) else { return nil }
        if let cooldownUntil = lanHealthByDid[record.miotDid]?.cooldownUntil, now() < cooldownUntil {
            return nil
        }
        return endpoint
    }

    private func recordLANSuccess(did: String, rttMs: Int? = nil, allowClearingDenied: Bool = true) {
        let quantized = rttMs.map(DeviceTransportDiagnostics.quantizeRTT) ?? lanHealthByDid[did]?.lastRTTMs
        refreshedDids.insert(did)
        lanHealthByDid[did] = LANHealthState(consecutiveFailures: 0, cooldownUntil: nil, lastRTTMs: quantized, lastErrorWasLocalNetworkDenied: false, localMiotUnsupported: false)
        lanTransportSucceededDids.insert(did)
        if allowClearingDenied, isLocalNetworkDenied {
            updateLocalNetworkDenied(false)
        }
    }

    private func recordLANFailure(
        did: String,
        error: any Error,
        allowClearingDenied: Bool = true,
        batchSawLocalNetworkDenied: Bool = false
    ) {
        var state = lanHealthByDid[did] ?? LANHealthState()
        let crossedPermissionBoundary = MiIOError.provesPacketCrossedPermissionBoundary(error)
        let isDenied = (error as? MiIOError) == .localNetworkDenied
            || (batchSawLocalNetworkDenied && !crossedPermissionBoundary)
        if isDenied {
            state.lastErrorWasLocalNetworkDenied = true
            state.cooldownUntil = nil
            updateLocalNetworkDenied(true)
        } else if Self.isUnsupportedLocalMiot(error) {
            if allowClearingDenied, isLocalNetworkDenied {
                updateLocalNetworkDenied(false)
            }
            state.lastErrorWasLocalNetworkDenied = false
            state.localMiotUnsupported = true
            state.cooldownUntil = nil
            state.consecutiveFailures = 0
            logger.notice("Device \(did, privacy: .public) does not support local MIoT RPC; routing through Xiaomi Cloud: \(error.localizedDescription, privacy: .public)")
        } else {
            if allowClearingDenied, isLocalNetworkDenied, crossedPermissionBoundary {
                updateLocalNetworkDenied(false)
            }
            if !isLocalNetworkDenied || crossedPermissionBoundary {
                state.lastErrorWasLocalNetworkDenied = false
            }
            state.consecutiveFailures += 1
            if state.consecutiveFailures >= lanFailureThreshold {
                state.cooldownUntil = now().addingTimeInterval(lanCooldownDuration)
                logger.notice("LAN cooldown activated for \(did, privacy: .public) after \(state.consecutiveFailures, privacy: .public) failures: \(error.localizedDescription, privacy: .public)")
            }
        }
        refreshedDids.insert(did)
        lanHealthByDid[did] = state
        lanSucceededDids.remove(did)
        lanTransportSucceededDids.remove(did)
    }

    // MARK: - MIoT Doorbell Event Bridging

    static func doorbellEventTarget(for spec: MiotDeviceSpec) -> (siid: Int, eiid: Int)? {
        let prioritized = spec.services(named: "video-doorbell")
            + spec.services(named: "doorbell")
            + spec.services.filter { !["video-doorbell", "doorbell"].contains($0.shortName) }
        for service in prioritized {
            if let event = service.events.first(where: { ["doorbell-ring", "doorbell-press"].contains($0.shortName) }) {
                return (service.iid, event.iid)
            }
        }
        return nil
    }

    private static let maxDoorbellPollConcurrency = 4

    private struct DoorbellPollJob: Sendable {
        let index: Int
        let did, miotDid, eventKey, trackerKey: String
        let siid, eiid: Int
        let baseline: Date?
        let querySince, currentNow: Date
    }

    private func pollDoorbellEvents(_ api: any MiCloudAPI, scopedDevices: [MiDeviceRecord]) async throws {
        var seenTrackerKeys: Set<String> = []
        var jobs: [DoorbellPollJob] = []
        for record in scopedDevices where record.isOnline {
            guard let spec = specsByModel[record.model], let target = Self.doorbellEventTarget(for: spec) else { continue }
            let eventKey = "\(target.siid).\(target.eiid)"
            let trackerKey = "\(record.miotDid)#\(eventKey)"
            guard seenTrackerKeys.insert(trackerKey).inserted else { continue }
            let currentNow = now()
            let baseline = doorbellBaselineTime[trackerKey]
            let querySince = baseline.map { (lastDoorbellTimestamp[trackerKey] ?? $0).addingTimeInterval(-1) }
                ?? currentNow.addingTimeInterval(-3600)
            jobs.append(DoorbellPollJob(
                index: jobs.count, did: record.did, miotDid: record.miotDid, eventKey: eventKey,
                trackerKey: trackerKey, siid: target.siid, eiid: target.eiid, baseline: baseline,
                querySince: querySince, currentNow: currentNow
            ))
        }

        if !jobs.isEmpty {
            if isSessionRejected { throw MiCloudError.sessionExpired }
            let outcomes: [(DoorbellPollJob, Result<Date?, any Error>)]
            do {
                outcomes = try await withThrowingTaskGroup(of: (DoorbellPollJob, Result<Date?, any Error>).self) { group in
                    var next = 0
                    func enqueue() {
                        guard next < jobs.count else { return }
                        let job = jobs[next]; next += 1
                        group.addTask { try await Self.fetchDoorbellEvent(api: api, job: job) }
                    }
                    for _ in 0..<min(Self.maxDoorbellPollConcurrency, jobs.count) { enqueue() }
                    var collected = Array<(DoorbellPollJob, Result<Date?, any Error>)?>(repeating: nil, count: jobs.count)
                    while let pair = try await group.next() {
                        collected[pair.0.index] = pair
                        enqueue()
                    }
                    return collected.compactMap { $0 }
                }
            } catch MiCloudError.sessionExpired {
                guard !Task.isCancelled && !isShutDown else { throw CancellationError() }
                if let rejected = session ?? currentSession() { latchRejection(rejected) }
                throw MiCloudError.sessionExpired
            }

            for (job, outcome) in outcomes {
                switch outcome {
                case .success(let latest):
                    if let baseline = job.baseline {
                        doorbellBaselineTime[job.trackerKey] = job.currentNow
                        if let latest, latest > (lastDoorbellTimestamp[job.trackerKey] ?? baseline) {
                            lastDoorbellTimestamp[job.trackerKey] = latest
                            continuation?.yield(.doorbellRang(DoorbellRing(
                                deviceId: job.did,
                                entityId: "miot-event:\(job.miotDid):\(job.siid):\(job.eiid)",
                                firedAt: Self.iso8601String(from: latest)
                            )))
                        }
                    } else {
                        if let latest { lastDoorbellTimestamp[job.trackerKey] = latest }
                        doorbellBaselineTime[job.trackerKey] = job.currentNow
                    }
                case .failure(let error):
                    logger.notice("Doorbell event query failed for \(job.miotDid, privacy: .public): \(error.localizedDescription, privacy: .public)")
                }
            }
        }
        // A doorbell a closed type stopped polling keeps no baseline: otherwise a press that happened
        // while it was off replays as a fresh ring on the first poll after it comes back. The next
        // query after pruning establishes a new baseline instead.
        let polledDids = Set(scopedDevices.map(\.miotDid))
        for key in doorbellBaselineTime.keys where !polledDids.contains(key.split(separator: "#").first.map(String.init) ?? "") {
            doorbellBaselineTime.removeValue(forKey: key)
            lastDoorbellTimestamp.removeValue(forKey: key)
        }
    }

    private static func fetchDoorbellEvent(
        api: any MiCloudAPI, job: DoorbellPollJob
    ) async throws -> (DoorbellPollJob, Result<Date?, any Error>) {
        do {
            let latest = try await api.doorbellLatestEventTimestamp(
                did: job.miotDid, eventKey: job.eventKey, since: job.querySince, now: job.currentNow
            )
            return (job, .success(latest))
        } catch is CancellationError {
            throw CancellationError()
        } catch MiCloudError.sessionExpired {
            throw MiCloudError.sessionExpired
        } catch {
            return (job, .failure(error))
        }
    }

    private static let iso8601Style = Date.ISO8601FormatStyle(includingFractionalSeconds: true)

    private static func iso8601String(from date: Date) -> String {
        date.formatted(iso8601Style)
    }

    /// Successful reads replace cached values. A requested `door-state` that this round did not
    /// return is removed, so a per-item failure cannot keep rendering the previous security claim.
    @discardableResult
    static func applyPropRead(
        _ values: inout [MiotPropKey: JSONValue],
        fresh: [MiotPropKey: JSONValue],
        requestedLockKeys: [MiotPropKey]
    ) -> Set<String> {
        var changed: Set<String> = []
        for (key, value) in fresh {
            if values.updateValue(value, forKey: key) != value { changed.insert(key.did) }
        }
        for key in requestedLockKeys where fresh[key] == nil {
            if values.removeValue(forKey: key) != nil { changed.insert(key.did) }
        }
        return changed
    }

    /// Read addresses come from discovery and specs, even when a poll only returns one value.
    private struct PollPlan {
        let selection: String?
        let devices: [MiDeviceRecord]
        var records: [String: MiDeviceRecord] = [:]
        var lockKeys: Set<MiotPropKey> = []
        var keys: [MiotPropKey] = []
        var byDid: [String: [MiotPropKey]] = [:]

        func keys(for dids: Set<String>?) -> [MiotPropKey] {
            guard let dids else { return keys }
            if dids.count == 1, let did = dids.first { return byDid[did] ?? [] }
            return keys.filter { dids.contains($0.did) }
        }
    }

    private var currentPlan: PollPlan?

    private func invalidateTopology() {
        currentPlan = nil
        synthesis = nil
    }

    private func pollPlan() -> PollPlan {
        let selection = selectedHomeLoader()
        if let currentPlan, currentPlan.selection == selection { return currentPlan }
        let scoped = scopedDevicesAndRooms(selection: selection).devices
        var plan = PollPlan(selection: selection, devices: scoped)
        for device in devices {
            guard let spec = specsByModel[device.model] else { continue }
            plan.lockKeys.formUnion(MiotSynthesizer.doorStateKeys(for: device, spec: spec))
        }
        let online = Set(scoped.filter(\.isOnline).map(\.miotDid))
        for record in scoped {
            let did = record.miotDid
            if plan.records[did] == nil || plan.records[did]?.splitParentDid != nil { plan.records[did] = record }
            guard online.contains(did), let spec = specsByModel[record.model] else { continue }
            plan.keys += MiotSynthesizer.requiredProps(for: record, spec: spec)
            plan.keys += MiotSynthesizer.facetProps(for: record, spec: spec)
        }
        plan.byDid = Dictionary(grouping: plan.keys, by: \.did)
        currentPlan = plan
        return plan
    }

    private func hasValuesForScope() -> Bool {
        pollPlan().keys.allSatisfy { values[$0] != nil }
    }

    /// The selected home's rooms and devices, plus parents of included split keys so their spec and
    /// values stay available. Everything when no (known) home is selected.
    private func scopedDevicesAndRooms() -> (devices: [MiDeviceRecord], rooms: [MiRoom]) {
        scopedDevicesAndRooms(selection: selectedHomeLoader())
    }

    private func scopedDevicesAndRooms(selection: String?) -> (devices: [MiDeviceRecord], rooms: [MiRoom]) {
        guard let selected = selection else {
            return (devices, rooms)
        }
        if selected == Self.otherAccountHomeSentinel {
            return ([], [])
        }
        guard Self.homeOptions(from: rooms).contains(where: { $0.id == selected }) else {
            return (devices, rooms)
        }
        let visibleRooms = rooms.filter { $0.homeId == selected }
        let dids = Set(visibleRooms.flatMap(\.dids))
        var visibleDevices = devices.filter { dids.contains($0.did) || ($0.splitParentDid.map(dids.contains) ?? false) }
        let parents = Set(visibleDevices.compactMap(\.splitParentDid))
        let includedIds = Set(visibleDevices.map(\.did))
        visibleDevices += devices.filter { parents.contains($0.did) && !includedIds.contains($0.did) }
        return (visibleDevices, visibleRooms)
    }

    /// UserDefaults key for the selected Mi Home id; absent or unknown means every home.
    public static let selectedHomeKey = "mi_selected_home_id"
    /// Returned to child providers when the user picked a home that belongs to another signed-in account.
    static let otherAccountHomeSentinel = "__other_account_home__"
    /// MIoT per-item code for "property not supported by this device".
    static let propertyUnsupportedCode = -704002000

    /// Pairing witnesses for Mi records hidden by the active home selection, normalized from the
    /// unscoped `allDevices`/`allRooms` the same way `MiotSynthesizer.synthesize` builds visible
    /// identities (specs for hidden devices may not be loaded, so witness matching ignores kind).
    static func outOfScopeIdentities(
        allDevices: [MiDeviceRecord],
        allRooms: [MiRoom],
        visibleDevices: [MiDeviceRecord]
    ) -> [DeviceSourceIdentity] {
        let visibleDids = Set(visibleDevices.map(\.did))
        let hiddenDevices = allDevices.filter { !visibleDids.contains($0.did) }
        guard !hiddenDevices.isEmpty else { return [] }
        var roomByDid: [String: MiRoom] = [:]
        for room in allRooms {
            for did in room.dids where roomByDid[did] == nil {
                roomByDid[did] = room
            }
        }
        return hiddenDevices.map { record in
            let room = roomByDid[record.did] ?? record.splitParentDid.flatMap { roomByDid[$0] }
            let roomName = DeviceSynthesizer.normalizeRoomName(room?.name ?? "")
            let name = DeviceSynthesizer.cleanDeviceName(record.name, roomName: roomName, model: record.model)
            return DeviceSourceIdentity(
                dids: [record.did],
                macAddresses: record.splitParentDid == nil ? [record.mac].compactMap { $0 } : [],
                model: record.model,
                name: name,
                roomName: roomName,
                kindTag: .sensor
            )
        }
    }

    private func emitSnapshot(closesAwayGap: Bool = true, markAllTelemetryStale: Bool = false) {
        let selection = selectedHomeLoader()
        let language = L10n.currentLanguage
        let canReuse = cloudRetryNotBefore == nil && !markAllTelemetryStale && rejectedSession == nil
        if canReuse, selection == synthesisSelection, language == synthesisLanguage,
           let changed = synthesis?.update(changed: changedDids, specs: specsByModel, values: values) {
            let previous = published.revision
            let raw = synthesis!.home
            published.environmentReadings = raw.environmentReadings
            published.deviceFacets = raw.deviceFacets
            for i in changed {
                published.devices[i] = displayDevice(raw.devices[i])
            }
            let groups = lightGroups.reconcile(&published, changed: changed)
            var indices = Set(changed)
            for did in refreshedDids {
                if let positions = readers[did] { indices.formUnion(positions) }
            }
            refreshedDids.removeAll(keepingCapacity: true)
            refreshMetadata(indices, markAllTelemetryStale: false)
            let devices = groups.isEmpty ? changed : Array(Set(changed).union(groups))
            published.revision = SnapshotRevision(
                after: previous, changes: .init(devices: devices, captures: Array(indices))
            )
        } else {
            let (visibleDevices, visibleRooms) = scopedDevicesAndRooms(selection: selection)
            let next = MiotSynthesizer.Synthesis(
                devices: backingOffRecords(visibleDevices), rooms: visibleRooms, specs: specsByModel, values: values
            )
            synthesis = canReuse ? next : nil
            synthesisSelection = selection
            synthesisLanguage = language
            published = initialSnapshot(next.home, visibleDevices: visibleDevices, visibleRooms: visibleRooms)
            lightGroups = DeviceSynthesizer.LightGroups(published)
            lightGroups.reconcile(&published)
            refreshedDids.removeAll(keepingCapacity: true)
            refreshMetadata(published.devices.indices, markAllTelemetryStale: markAllTelemetryStale)
            published.revision = SnapshotRevision(after: nil)
        }
        changedDids.removeAll(keepingCapacity: true)
        published.closesAwayGap = closesAwayGap
        published.miHomeGeneration = homeGeneration
        published.localNetworkBlockedFeatures = isLocalNetworkDenied ? [.xiaomiLAN] : []
        continuation?.yield(.snapshotUpdated(published))
    }

    private func initialSnapshot(
        _ raw: SynthesizedHome, visibleDevices: [MiDeviceRecord], visibleRooms: [MiRoom]
    ) -> SynthesizedHome {
        var home = raw
        home.outOfScopeIdentities = Self.outOfScopeIdentities(
            allDevices: devices,
            allRooms: rooms,
            visibleDevices: visibleDevices
        )
        if !isSessionRejected, let session {
            let accountID = MiAccount(session: session).id
            let homeIDs = Set(visibleRooms.map(\.homeId))
            let visibleScenes = manualScenes.filter { homeIDs.contains($0.homeId) }
            let nameCounts = Dictionary(grouping: visibleScenes, by: \.name).mapValues(\.count)
            home.scenes = visibleScenes.map { scene in
                let id = scene.entityID(accountID: accountID)
                let name = nameCounts[scene.name, default: 0] > 1
                    ? "\(scene.name) (\(scene.homeId)-\(scene.id))" : scene.name
                return HomeScene(id: id, name: name, entityId: id)
            }
        }
        home.homes = Self.homeOptions(from: rooms)
        home.lightGroupOwners = Self.deviceGroupOwners(membersByGroup: groupMembersByGroup, devices: visibleDevices)
        if let rejected = rejectedSession, isRejected(session ?? currentSession()) {
            home.expiredAccountIDs = [MiAccount(session: rejected).id]
        }
        let miotDids = Dictionary(visibleDevices.map { ($0.did, $0.miotDid) }, uniquingKeysWith: { first, _ in first })
        addresses = []
        readers = [:]
        for i in home.devices.indices {
            let device = home.devices[i]
            let dids = [miotDids[device.id]].compactMap { $0 } + device.miotCommandDids + [device.id]
            addresses.append(dids)
            for did in Set(dids) { readers[did, default: []].append(i) }
            home.devices[i] = displayDevice(device)
        }
        return stamp(home)
    }

    private func refreshMetadata(
        _ indices: some Sequence<Int>, markAllTelemetryStale: Bool
    ) {
        let currentNow = now()
        for i in indices {
            let id = published.devices[i].id
            let candidateDids = addresses[i]
            let captured = candidateDids.compactMap { capturesByDid[$0] }.min() ?? cacheCreatedEpoch
            if published.devicePollCapturedEpochs[id] != captured {
                published.devicePollCapturedEpochs[id] = captured
                published.facetPollCapturedEpochs[id] = captured
            }
            let primaryMiotDid = candidateDids[0]
            let health = lanHealthByDid[primaryMiotDid]
            let route: DeviceTransportRoute = if health?.lastErrorWasLocalNetworkDenied == true { .localNetworkBlocked }
                else if let cooldownUntil = health?.cooldownUntil, currentNow < cooldownUntil { .cooldown }
                else if candidateDids.contains(where: { lanTransportSucceededDids.contains($0) }) { .lan }
                else { .cloud }
            // A cooldown can end without another read. Revisit it on the next emission.
            if route == .cooldown { refreshedDids.insert(primaryMiotDid) }
            let diagnostics = DeviceTransportDiagnostics(
                route: route, rttMs: route == .lan ? health?.lastRTTMs : nil,
                consecutiveFailures: health?.consecutiveFailures ?? 0,
                usedBroadcastRecovery: lanBindingsByDid[primaryMiotDid]?.usedBroadcastRecovery ?? false
            )
            if published.deviceTransportDiagnostics[id] != diagnostics {
                published.deviceTransportDiagnostics[id] = diagnostics
            }
            if markAllTelemetryStale || (cloudRetryNotBefore != nil && !candidateDids.contains(where: lanSucceededDids.contains)) {
                published.devices[i].telemetryStale = true
            }
        }
    }

    private func displayDevice(_ raw: SmartDevice) -> SmartDevice {
        var device = raw
        if let account {
            device.roomId = "\(account.id)/" + device.roomId
            device.accountId = account.id
            device.accountLabel = account.maskedUserId
        }
        // Light groups advertise mode but their members reject it.
        if case .light(var spec) = device.kind, device.id.hasPrefix("group.") || effectsUnsupported.contains(device.id) {
            spec.availableEffects = []
            device.kind = .light(spec)
        }
        return device
    }

    /// During cloud backoff a device the cloud has not confirmed since wake keeps its last cached
    /// values; the card must not claim them fresh.
    private func backingOffRecords(_ records: [MiDeviceRecord]) -> [MiDeviceRecord] {
        guard cloudRetryNotBefore != nil else { return records }
        return records.map { record in
            guard !lanSucceededDids.contains(record.miotDid),
                  !everObservedPropDids.contains(record.miotDid) else { return record }
            var copy = record
            copy.isOnline = false
            return copy
        }
    }

    /// Namespaces room/home ids and tags devices with the account, so several accounts can be merged
    /// into one panel without id collisions. Device ids stay raw: MIoT calls address the did.
    private func stamp(_ home: SynthesizedHome) -> SynthesizedHome {
        guard let account else { return home }
        let prefix = "\(account.id)/"
        var stamped = home
        for i in stamped.rooms.indices {
            let room = stamped.rooms[i]
            stamped.rooms[i] = RoomArea(id: prefix + room.id, name: room.name, sortOrder: room.sortOrder)
        }
        for i in stamped.homes.indices {
            stamped.homes[i].id = prefix + stamped.homes[i].id
            stamped.homes[i].accountId = account.id
            stamped.homes[i].accountLabel = account.maskedUserId
        }
        return stamped
    }

    static func homeOptions(from rooms: [MiRoom]) -> [HomeOption] {
        var order: [String] = []
        var names: [String: String] = [:]
        var shared: [String: Bool] = [:]
        var didsByHome: [String: Set<String>] = [:]
        for room in rooms where !room.homeId.isEmpty {
            if names[room.homeId] == nil {
                order.append(room.homeId)
                names[room.homeId] = room.homeName
                shared[room.homeId] = room.isSharedHome
            }
            didsByHome[room.homeId, default: []].formUnion(room.dids)
        }
        return order.map {
            HomeOption(
                id: $0,
                name: names[$0] ?? "",
                deviceCount: didsByHome[$0]?.count ?? 0,
                isSharedHome: shared[$0] ?? false
            )
        }
    }

    // MARK: Commands

    private func commandRecord(for did: String) -> MiDeviceRecord? {
        devices.first(where: { $0.did == did && $0.splitParentDid == nil })
            ?? devices.first(where: { $0.did == did })
            ?? devices.first(where: { $0.miotDid == did })
    }

    private func hasConfirmedWriteOwnership(of record: MiDeviceRecord) -> Bool {
        guard hasLiveTopologyRefresh, let session, !record.isShared else { return false }
        let deviceRooms = rooms.filter { $0.dids.contains(record.did) || $0.dids.contains(record.miotDid) }
        guard !deviceRooms.contains(where: { room in
            room.isSharedHome || (room.ownerUid.map { !$0.isEmpty && $0 != session.userId } ?? false)
        }) else { return false }
        return record.reportedIsShared == false
            || deviceRooms.contains { $0.ownerUid == session.userId && !session.userId.isEmpty }
    }

    func mapsToAction(_ command: DeviceCommand) -> Bool {
        let entityId = command.targetEntityId
        guard let did = MiotAddress.parseAction(entityId)?.did ?? MiotAddress.parse(entityId)?.did,
              let record = commandRecord(for: did),
              let spec = specsByModel[record.model],
              let write = try? MiotCommandMapper.map(command, spec: spec) else {
            return !command.isIdempotentForAccountFallback
        }
        switch write {
        case .action:
            return true
        case .setProps:
            return false
        }
    }

    func writeEligibility(for command: DeviceCommand, did: String) -> (canExecute: Bool, confirmed: Bool) {
        guard !isShutDown, !isSessionRejected, api != nil, let record = commandRecord(for: did) else {
            return (false, false)
        }
        let confirmed = hasConfirmedWriteOwnership(of: record)
        guard record.isOnline, let spec = specsByModel[record.model] else { return (false, confirmed) }
        return ((try? MiotCommandMapper.map(command, spec: spec)) != nil, confirmed)
    }

    @TaskLocal static var channelWriteStillAllowed: (@Sendable () async -> Bool)?

    private struct ChannelWrite {
        let id: UUID
        let command: DeviceCommand
        let property: MiotPropWrite
        let reportCloudWriteDenial: Bool
        let isBackgroundWrite: Bool
        let stillAllowed: (@Sendable () async -> Bool)?
        let reply: CheckedContinuation<Void, any Error>
    }

    private var pendingChannelWrites: [String: [ChannelWrite]] = [:]
    private var channelWriteTasks: [String: Task<Void, Never>] = [:]
    private var channelWriteEnqueuedForTesting: (@Sendable () -> Void)?
    var channelWriteSleep: @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }

    func setChannelWriteSleepForTesting(
        onEnqueue: (@Sendable () -> Void)? = nil,
        _ sleep: @escaping @Sendable (Duration) async throws -> Void
    ) {
        channelWriteSleep = sleep
        channelWriteEnqueuedForTesting = onEnqueue
    }

    func pendingChannelWriteCountForTesting(did: String) -> Int { pendingChannelWrites[did]?.count ?? 0 }

    private func enqueueChannelWrite(
        _ command: DeviceCommand, property: MiotPropWrite, reportCloudWriteDenial: Bool
    ) async throws {
        let did = property.did
        let id = UUID()
        try await withTaskCancellationHandler {
            try Task.checkCancellation()
            try await withCheckedThrowingContinuation { continuation in
                let entry = ChannelWrite(
                    id: id, command: command, property: property, reportCloudWriteDenial: reportCloudWriteDenial,
                    isBackgroundWrite: MiCloudClient.isBackgroundWrite,
                    stillAllowed: Self.channelWriteStillAllowed, reply: continuation
                )
                if let earlier = pendingChannelWrites[did]?.first(where: {
                    $0.property.siid == property.siid && $0.property.piid == property.piid
                }) {
                    cancelChannelWrite(did: did, id: earlier.id)
                }
                pendingChannelWrites[did, default: []].append(entry)
                channelWriteEnqueuedForTesting?()
                if channelWriteTasks[did] == nil {
                    channelWriteTasks[did] = Task { [weak self] in
                        await self?.drainChannelWrites(did: did)
                    }
                }
            }
        } onCancel: {
            Task { await self.cancelChannelWrite(did: did, id: id) }
        }
    }

    private func cancelChannelWrite(did: String, id: UUID) {
        guard let index = pendingChannelWrites[did]?.firstIndex(where: { $0.id == id }),
              let entry = pendingChannelWrites[did]?.remove(at: index) else { return }
        entry.reply.resume(throwing: CancellationError())
    }

    private func drainChannelWrites(did: String) async {
        defer {
            channelWriteTasks.removeValue(forKey: did)
            pendingChannelWrites.removeValue(forKey: did)
        }
        while !isShutDown, let pending = pendingChannelWrites[did], !pending.isEmpty {
            try? await channelWriteSleep(.milliseconds(100))
            guard !isShutDown else { return }
            let window = pendingChannelWrites[did] ?? []
            // Cloud quota is charged per request, so each batch can use only one priority.
            for isBackgroundWrite in [false, true] {
                let group = window.filter { $0.isBackgroundWrite == isBackgroundWrite }
                guard !group.isEmpty else { continue }
                for entry in group where await entry.stillAllowed?() == false {
                    cancelChannelWrite(did: did, id: entry.id)
                }
                let groupIDs = Set(group.map(\.id))
                let batch = pendingChannelWrites[did, default: []].filter { groupIDs.contains($0.id) }
                pendingChannelWrites[did]?.removeAll { groupIDs.contains($0.id) }
                guard !batch.isEmpty else { continue }
                await MiCloudClient.$isBackgroundWrite.withValue(isBackgroundWrite) {
                    await finishChannelBatch(batch, did: did)
                }
            }
        }
    }

    private func finishChannelBatch(_ batch: [ChannelWrite], did: String) async {
        do {
            if batch.count == 1, let entry = batch.first {
                try await Self.$channelWriteStillAllowed.withValue(entry.stillAllowed) {
                    try await execute(entry.command, reportCloudWriteDenial: entry.reportCloudWriteDenial, allowChannelBatch: false)
                }
                entry.reply.resume()
                return
            }
            let (outcomes, viaCloud) = try await sendChannelBatch(batch, did: did)
            for (index, entry) in batch.enumerated() {
                switch outcomes[index] {
                case .success:
                    entry.reply.resume()
                case .failure(let error):
                    if viaCloud, entry.reportCloudWriteDenial, Self.isExplicitWriteDenial(error) {
                        entry.reply.resume(throwing: CloudWriteDenied(error: error))
                    } else {
                        entry.reply.resume(throwing: error)
                    }
                }
            }
        } catch {
            for entry in batch { entry.reply.resume(throwing: error) }
        }
    }

    private static func isExplicitWriteDenial(_ error: MiCloudError) -> Bool {
        guard case .deviceError(let code, _) = error else { return false }
        return [-704010000, -704012904, -704030023].contains(code)
    }

    private func sendChannelBatch(
        _ batch: [ChannelWrite], did: String
    ) async throws -> ([Result<Void, MiCloudError>], viaCloud: Bool) {
        let writes = batch.map(\.property)
        guard !isShutDown, let api else { throw MiCloudError.notLoggedIn }
        guard let record = commandRecord(for: did), let spec = specsByModel[record.model],
              !MiotSynthesizer.isMainsBreaker(spec),
              writes.allSatisfy({ Self.channelPowerProperty($0, in: spec) }) else {
            throw MiotCommandError.unsupported(did)
        }
        defer { scheduleFollowUpPoll(for: record) }
        if !isLocalNetworkDenied, let localClient, let endpoint = lanEndpoint(for: record) {
            do {
                let result = try await localClient.setPropVerdicts(writes, endpoint: endpoint)
                let rtt = await localClient.lastRoundTripMs(for: record.miotDid)
                recordLANSuccess(did: record.miotDid, rttMs: rtt)
                return (result, false)
            } catch let error as MiIOError where error == .shutDown {
                throw error
            } catch is CancellationError {
                throw CancellationError()
            } catch let error as MiCloudError {
                throw error
            } catch {
                recordLANFailure(did: record.miotDid, error: error)
            }
            for entry in batch where await entry.stillAllowed?() == false {
                throw CancellationError()
            }
            guard !isShutDown else { throw MiIOError.shutDown }
        }
        do {
            let result = try await performCloudCall { try await api.setPropVerdicts(writes) }
            guard result.count == writes.count else { throw MiCloudError.badResponse("Incomplete channel write verdicts") }
            return (result, true)
        } catch MiCloudError.sessionExpired {
            report(MiCloudError.sessionExpired)
            throw MiCloudError.sessionExpired
        }
    }

    private static func channelPowerProperty(_ write: MiotPropWrite, in spec: MiotDeviceSpec) -> Bool {
        guard let service = spec.service(iid: write.siid), ["switch", "outlet"].contains(service.shortName) else { return false }
        return service.properties.contains { $0.iid == write.piid && $0.shortName == "on" && $0.isWritable }
    }

    struct CloudWriteDenied: Error {
        let error: MiCloudError
    }

    public func execute(_ command: DeviceCommand) async throws {
        try await execute(command, reportCloudWriteDenial: false)
    }

    func execute(_ command: DeviceCommand, reportCloudWriteDenial: Bool, allowChannelBatch: Bool = true) async throws {
        let entityId = command.targetEntityId
        if case .activateScene = command,
           let scope = MiCloudScene.accountID(for: entityId) {
            guard !isShutDown, let api, let session, MiAccount(session: session).id == scope,
                  let scene = manualScenes.first(where: { $0.entityID(accountID: scope) == entityId }),
                  scopedDevicesAndRooms().rooms.contains(where: { $0.homeId == scene.homeId }),
                  runningScenes.insert(entityId).inserted else {
                throw MiotCommandError.unsupported(entityId)
            }
            defer { runningScenes.remove(entityId) }
            try await performCloudCall { try await api.runManualScene(scene) }
            return
        }
        guard let (did, _) = MiotAddress.parse(entityId) else { throw MiotCommandError.invalidAddress(entityId) }
        guard let api else { throw MiCloudError.notLoggedIn }
        guard let record = commandRecord(for: did), let spec = specsByModel[record.model] else {
            throw MiotCommandError.unsupported("设备规格未加载")
        }
        let write = try MiotCommandMapper.map(command, spec: spec)
        if allowChannelBatch, case .setSwitch = command,
           case .setProps(let writes) = write, writes.count == 1, let property = writes.first,
           Self.channelPowerProperty(property, in: spec),
           spec.services.filter({ ["switch", "outlet"].contains($0.shortName) }).count > 1 {
            try await enqueueChannelWrite(command, property: property, reportCloudWriteDenial: reportCloudWriteDenial)
            return
        }
        var executedViaLAN = false
        if !isLocalNetworkDenied, let localClient, let endpoint = lanEndpoint(for: record) {
            do {
                switch write {
                case .setProps(let writes):
                    try await localClient.setProps(writes, endpoint: endpoint)
                case .action(let call):
                    _ = try await localClient.callAction(call, endpoint: endpoint)
                }
                let rttMs = await localClient.lastRoundTripMs(for: record.miotDid)
                recordLANSuccess(did: record.miotDid, rttMs: rttMs)
                executedViaLAN = true
            } catch MiCloudError.deviceError(let code, let message) {
                if case .setLightEffect = command, code == Self.propertyUnsupportedCode {
                    effectsUnsupported.insert(record.did)
                    emitSnapshot()
                }
                throw MiCloudError.deviceError(code: code, message: message)
            } catch MiIOError.ambiguousActionOutcome {
                recordLANFailure(did: record.miotDid, error: MiIOError.ambiguousActionOutcome)
                scheduleFollowUpPoll(for: record)
                throw MiIOError.ambiguousActionOutcome
            } catch MiIOError.shutDown {
                throw MiIOError.shutDown
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                recordLANFailure(did: record.miotDid, error: error)
                guard await Self.channelWriteStillAllowed?() != false else { throw CancellationError() }
                guard !isShutDown else { throw MiIOError.shutDown }
            }
        }

        if !executedViaLAN {
            do {
                try await performCloudCall {
                    switch write {
                    case .setProps(let writes): try await api.setProps(writes)
                    case .action(let call): try await api.action(call)
                    }
                }
            } catch MiCloudError.sessionExpired {
                report(MiCloudError.sessionExpired)
                throw MiCloudError.sessionExpired
            } catch MiCloudError.deviceError(let code, let message) {
                let error = MiCloudError.deviceError(code: code, message: message)
                if reportCloudWriteDenial {
                    switch write {
                    // A multi-property response can report a refusal after another property was accepted.
                    case .setProps(let writes) where writes.count != 1: break
                    default:
                        // Xiaomi MIoT: unauthorized, device unauthorized, property not writable.
                        if [-704010000, -704012904, -704030023].contains(code) {
                            throw CloudWriteDenied(error: error)
                        }
                    }
                }
                if case .setLightEffect = command, code == Self.propertyUnsupportedCode {
                    effectsUnsupported.insert(record.did)
                    emitSnapshot()
                }
                throw error
            }
        }

        scheduleFollowUpPoll(for: record)
    }

    private func scheduleFollowUpPoll(for record: MiDeviceRecord) {
        guard !isShutDown else { return }
        let delay = followUpDelay
        // Split cards address `100.s2`; property reads are keyed by the parent `100`.
        let followUpDid = record.miotDid
        let followUpId = UUID()
        let epoch = pollEpoch
        let followUpTask = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled else { return }
            await self?.followUpPoll(did: followUpDid, taskId: followUpId, expectedEpoch: epoch)
        }
        followUpTasks[followUpId] = followUpTask
    }

    public func readBack(deviceId: String) async -> ControlReadBack {
        guard !isShutDown, !isSessionRejected, let api else { return .failed }
        let epoch = pollEpoch
        // Split wall-switch cards report `100.s2` while property reads are keyed by `100`.
        guard let record = devices.first(where: { $0.did == deviceId }),
              let spec = specsByModel[record.model],
              let (service, _) = MiotSynthesizer.primary(for: record, spec: spec) else { return .failed }
        let did = record.miotDid
        do {
            // Only a full poll may clear home-wide staleness; this read refreshes one device.
            let outcome = try await pollOutcome(api, dids: [did], expectedEpoch: epoch)
            if let cloudError = outcome.cloudError {
                report(cloudError)
            }
            let powerKeys = service.properties.filter { ["on", "status"].contains($0.shortName) }.map {
                MiotPropKey(did: did, siid: service.iid, piid: $0.iid)
            }
            guard powerKeys.contains(where: { outcome.freshKeys.contains($0) }) else { return .failed }
            return .published
        } catch PollAbort.superseded {
            return .failed
        } catch {
            report(error)
            return .failed
        }
    }

    private func followUpPoll(did: String, taskId: UUID, expectedEpoch: UInt64) async {
        followUpTasks.removeValue(forKey: taskId)
        guard !isShutDown, !isSessionRejected, pollEpoch == expectedEpoch, let api else { return }
        _ = try? await poll(api, dids: [did], expectedEpoch: expectedEpoch)
    }

    public func fetchSensorHistory(
        deviceId: String,
        window: SensorHistoryWindow,
        now: Date
    ) async -> [SensorHistorySample] {
        guard !isShutDown, let api else { return [] }
        let record = devices.first { $0.did == deviceId } ?? devices.first { $0.miotDid == deviceId }
        let did = record?.miotDid ?? deviceId
        let keys: (temperature: String?, humidity: String?)
        if let record, let spec = specsByModel[record.model] {
            keys = MiotSynthesizer.sensorPropertyKeys(for: record, spec: spec)
        } else {
            keys = (nil, nil)
        }
        do {
            return try await performCloudCall {
                try await api.sensorHistory(
                    did: did,
                    temperatureKey: keys.temperature,
                    humidityKey: keys.humidity,
                    window: window,
                    now: now
                )
            }
        } catch MiCloudError.sessionExpired {
            report(MiCloudError.sessionExpired)
            return []
        } catch {
            logger.notice("Sensor history fetch failed for \(did, privacy: .public): \(error.localizedDescription, privacy: .public)")
            return []
        }
    }

    // MARK: Camera Live Stream Resolution

    public func resolveCameraStream(for device: SmartDevice) async throws -> CameraStreamSource {
        guard case .camera = device.kind else {
            throw MiotCommandError.unsupported("camera")
        }
        throw HomeProviderError.serviceCallFailed(
            501,
            L10n.tr(
                "米家云直连摄像机不支持实时画面，请通过 Home Assistant 接入查看",
                "Xiaomi Cloud cameras do not support live video; connect via Home Assistant to view live streams"
            )
        )
    }
}
