import AppKit
import Darwin.malloc
import MijiaCore
import Observation
import SwiftUI

/// Addressable setting sections that non-search links (empty-panel diagnosis, device drawers,
/// and update banners) can jump straight to in the ⌘, window.
enum SettingsAnchor: String, CaseIterable, Hashable, Sendable {
    case miAccount
    case miCloudRegion
    case advancedDeviceWrites
    case softwareUpdate

    /// The category page that renders this row.
    var tab: SettingsTab {
        switch self {
        case .miAccount, .miCloudRegion:
            return .connection
        case .advancedDeviceWrites:
            return .privacy
        case .softwareUpdate:
            return .about
        }
    }
}

/// Tracks which anchored setting row, if any, is drawing a landing highlight after a deep link.
///
/// Single owner (§13): `endHighlight()` is the only clearing site. It runs when the pulse timer
/// fires, when the category changes away from the highlighted tab, and before a new jump.
@MainActor
@Observable
final class SettingsAnchorFocus {
    private(set) var highlight: SettingsAnchor?
    /// Bumped on every jump so re-picking the same anchor scrolls again instead of doing nothing.
    private(set) var generation: Int = 0

    @ObservationIgnored private var clearTask: Task<Void, Never>?

    func jump(to anchor: SettingsAnchor) {
        endHighlight()
        highlight = anchor
        generation &+= 1
        clearTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(1600))
            guard !Task.isCancelled else { return }
            guard let self, self.highlight == anchor else { return }
            self.highlight = nil
        }
    }

    func endHighlight() {
        clearTask?.cancel()
        clearTask = nil
        highlight = nil
    }
}

private struct SettingsAnchorFocusKey: EnvironmentKey {
    static let defaultValue: SettingsAnchorFocus? = nil
}

extension EnvironmentValues {
    var settingsAnchorFocus: SettingsAnchorFocus? {
        get { self[SettingsAnchorFocusKey.self] }
        set { self[SettingsAnchorFocusKey.self] = newValue }
    }
}

/// AppKit-owned, lazily created window controller for Settings.
///
/// Hosting `SettingsWindowView` inside an on-demand `NSWindowController` avoids booting SwiftUI's
/// `App`/`Settings` scene runtime at launch and tears down the `NSHostingView` on close so the
/// Settings view graph does not stay resident in idle memory.
@MainActor
final class SettingsWindowController: NSWindowController, NSWindowDelegate {
    static let defaultContentSize = NSSize(width: 820, height: 660)
    static let minimumContentSize = NSSize(width: 740, height: 560)
    static let defaultFrameAutosaveName = "MenuBarHomeSettingsWindow"

    private let onDidClose: @MainActor () -> Void
    nonisolated(unsafe) private var willCloseObserver: NSObjectProtocol?
    private var didTearDown = false

    init(
        rootView: AnyView,
        title: String,
        appearance: NSAppearance?,
        frameAutosaveName: String? = SettingsWindowController.defaultFrameAutosaveName,
        onDidClose: @escaping @MainActor () -> Void
    ) {
        self.onDidClose = onDidClose
        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: Self.defaultContentSize),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = title
        window.minSize = Self.minimumContentSize
        window.isReleasedWhenClosed = false
        window.tabbingMode = .disallowed
        window.appearance = appearance

        super.init(window: window)
        // Assign the controller as delegate before installing the SwiftUI hosting view so
        // `WindowCloseGuard` wraps this delegate instead of being overwritten by it (§17).
        window.delegate = self

        let hosting = NSHostingView(rootView: rootView)
        hosting.sizingOptions = [.minSize]
        hosting.frame = NSRect(origin: .zero, size: Self.defaultContentSize)
        hosting.autoresizingMask = [.width, .height]
        window.contentView = hosting

        if let frameAutosaveName {
            if !window.setFrameUsingName(frameAutosaveName) {
                window.center()
            }
            window.setFrameAutosaveName(frameAutosaveName)
        } else {
            window.center()
        }

        // Observe `willCloseNotification` alongside `NSWindowDelegate` so teardown still fires
        // even while `WindowCloseGuard` wraps `window.delegate`.
        willCloseObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.willCloseNotification,
            object: window,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.tearDownIfNeeded()
            }
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        if let willCloseObserver {
            NotificationCenter.default.removeObserver(willCloseObserver)
        }
    }

    func windowWillClose(_ notification: Notification) {
        tearDownIfNeeded()
    }

    private func tearDownIfNeeded() {
        guard !didTearDown else { return }
        didTearDown = true
        if let willCloseObserver {
            NotificationCenter.default.removeObserver(willCloseObserver)
            self.willCloseObserver = nil
        }
        autoreleasepool {
            window?.contentView = nil
        }
        window?.delegate = nil
        onDidClose()
    }
}

/// Opens and manages the single-instance ⌘, Settings window from menu items, local key monitors,
/// panel controls, URLs, and deep links.
@Observable
@MainActor
final class SettingsWindowOpener: NSObject {
    static let shared = SettingsWindowOpener()

    /// Test seam overriding window creation when a test only verifies routing state.
    @ObservationIgnored var open: (() -> Void)?
    @ObservationIgnored var presentsActively = true
    @ObservationIgnored var storeProvider: @MainActor () -> HomeStore = { HomeStore.shared }
    @ObservationIgnored var rootViewBuilder: (@MainActor (HomeStore) -> AnyView)?
    @ObservationIgnored var frameAutosaveName: String? = SettingsWindowController.defaultFrameAutosaveName
    @ObservationIgnored var reclaimMemory: @MainActor () -> Void = {
        _ = malloc_zone_pressure_relief(nil, 0)
    }

    @ObservationIgnored private(set) var windowController: SettingsWindowController?
    var requestedTab: SettingsTab?
    var requestedAnchor: SettingsAnchor?

    var settingsWindow: NSWindow? { windowController?.window }
    var hasActiveWindow: Bool { windowController != nil }

    override init() {
        super.init()
    }

    @objc func openSettingsFromMenu(_ sender: Any?) {
        show()
    }

    func show(tab: SettingsTab? = nil, anchor: SettingsAnchor? = nil) {
        if let anchor {
            requestedTab = (tab ?? anchor.tab).canonicalTab
            requestedAnchor = anchor
        } else {
            requestedAnchor = nil
            if let tab {
                requestedTab = tab
            }
        }
        if let open {
            open()
            return
        }
        presentSettingsWindow()
    }

    func closeWindowIfOpen() {
        windowController?.window?.close()
    }

    private func presentSettingsWindow() {
        let store = storeProvider()
        let appearance = MenuBarPanelController.preferredAppearance(from: store.userDefaults)
        let title = L10n.tr("设置", "Settings")

        let controller: SettingsWindowController
        if let existing = windowController {
            controller = existing
            existing.window?.title = title
            existing.window?.appearance = appearance
        } else {
            let rootView = rootViewBuilder?(store) ?? AnyView(SettingsWindowView(store: store))
            controller = SettingsWindowController(
                rootView: rootView,
                title: title,
                appearance: appearance,
                frameAutosaveName: frameAutosaveName
            ) { [weak self] in
                self?.handleSettingsWindowClosed()
            }
            windowController = controller
        }

        guard let window = controller.window else { return }
        if window.isMiniaturized {
            window.deminiaturize(nil)
        }
        if presentsActively {
            // Plain `activate()` is cooperative: after ⌥M then ⌘, (no click) macOS refuses it, and
            // the window opens behind the app the user was in.
            NSApp?.activate(ignoringOtherApps: true)
            controller.showWindow(nil)
            window.makeKeyAndOrderFront(nil)
        } else {
            window.orderFront(nil)
        }
    }

    private func handleSettingsWindowClosed() {
        windowController = nil
        reclaimMemory()
    }
}
