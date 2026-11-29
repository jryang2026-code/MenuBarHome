import AppKit

@MainActor
final class ScreenSharingPrivacy {
    static let storageKey = "hide_from_screen_sharing"
    static let shared = ScreenSharingPrivacy()

    private let defaults: UserDefaults
    private let windows = NSHashTable<NSWindow>.weakObjects()

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    func register(_ window: NSWindow) {
        windows.add(window)
        window.sharingType = defaults.bool(forKey: Self.storageKey) ? .none : .readOnly
    }

    func setHidden(_ hidden: Bool) {
        defaults.set(hidden, forKey: Self.storageKey)
        for window in windows.allObjects {
            window.sharingType = hidden ? .none : .readOnly
        }
    }
}
