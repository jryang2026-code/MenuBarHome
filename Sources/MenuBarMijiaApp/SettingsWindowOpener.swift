import AppKit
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

/// Opens the ⌘, Settings window from code paths that cannot read SwiftUI's environment (the local
/// key monitor in `HotkeyAndNotificationManager`, the panel's gear button, URL and intent callbacks).
///
/// Public API only (#56):
/// 1. `open` — the public `openSettings` environment action, registered by a view in a real scene.
/// 2. The app menu's Settings… item, performed with `NSMenu.performActionForItem(at:)`, which is the
///    documented way to run a menu item as if it were clicked. The item is found by its ⌘, key
///    equivalent, so no localized title is matched.
///
/// Both are attempted because either can be inert: a view hosted outside a scene may get a no-op
/// `openSettings`, and the app menu has no Settings item until SwiftUI builds it. Opening the same
/// window twice is harmless — the second call just brings it forward.
@Observable
@MainActor
final class SettingsWindowOpener {
    static let shared = SettingsWindowOpener()

    @ObservationIgnored var open: (() -> Void)?
    var requestedTab: SettingsTab?
    var requestedAnchor: SettingsAnchor?

    private init() {}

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
        // Plain `activate()` is cooperative: after ⌥M then ⌘, (no click) macOS refuses it, and the
        // window opens behind the app the user was in.
        NSApp?.activate(ignoringOtherApps: true)
        // Both paths are attempted because either can be inert: this app hosts the control center in
        // a plain `NSHostingView`, which is not part of a scene, so the `openSettings` action it sees
        // can be a no-op; and the app menu has no Settings item until SwiftUI builds it. Calling both
        // only ever brings the same window forward twice.
        open?()
        performSettingsMenuItem()
    }

    /// Runs the app menu's Settings… item. Returns whether such an item existed.
    @discardableResult
    func performSettingsMenuItem() -> Bool {
        guard let mainMenu = NSApp?.mainMenu else { return false }
        let menus = [mainMenu] + mainMenu.items.compactMap(\.submenu)
        for menu in menus {
            guard let index = menu.items.firstIndex(where: Self.isSettingsItem) else { continue }
            menu.performActionForItem(at: index)
            return true
        }
        return false
    }

    private static func isSettingsItem(_ item: NSMenuItem) -> Bool {
        guard !item.isSeparatorItem, item.keyEquivalent == "," else { return false }
        return item.keyEquivalentModifierMask.contains(.command)
    }
}
