import AppKit
import Carbon
import PreferencesTestSupport
import Testing
@testable import MenuBarMijiaApp
@testable import MijiaCore

@MainActor
@Suite(.serialized)
struct MacOSPrivacyAndHUDTests {
    @Test("Sharing preference updates each registered window and is applied before new windows open")
    func sharingAppliesToExistingAndNewWindows() {
        _ = NSApplication.shared
        let defaults = InMemoryUserDefaults()
        let privacy = ScreenSharingPrivacy(defaults: defaults)
        let camera = CameraLivePanelController()

        func makeWindows() -> [NSWindow] {
            [
                MenuBarPanelController.makePanel(theme: .classic, sharingPrivacy: privacy),
                camera.makePanel(sharingPrivacy: privacy),
            ]
        }

        let existing = makeWindows()
        #expect(existing.allSatisfy { $0.sharingType == .readOnly })
        privacy.setHidden(true)
        #expect(defaults.bool(forKey: ScreenSharingPrivacy.storageKey))
        #expect(existing.allSatisfy { $0.sharingType == .none })

        let createdWhileHidden = makeWindows()
        #expect(createdWhileHidden.allSatisfy { $0.sharingType == .none })
        privacy.setHidden(false)
        #expect(!defaults.bool(forKey: ScreenSharingPrivacy.storageKey))
        #expect((existing + createdWhileHidden).allSatisfy { $0.sharingType == .readOnly })
    }

    @Test("The Emoji shortcut passes through before device and search shortcuts")
    func emojiShortcutPassesThrough() {
        let emoji = PanelKeyRouter.Key(code: kVK_Space, command: true, control: true)
        #expect(PanelKeyRouter.beforeSearch(emoji, .init(hasFocusedDevice: true)) == .passThrough)
        #expect(PanelKeyRouter.beforeSearch(emoji, .init(isTextFieldFocused: true)) == .passThrough)
    }

    @Test("Panel hover yields to keyboard navigation until the panel receives mouse movement")
    func panelInputSwitchesBetweenKeyboardAndMouse() async throws {
        _ = NSApplication.shared
        let defaults = InMemoryUserDefaults()
        let store = HomeStore(provider: MockHomeProvider(snapshot: DemoHomeProvider.defaultHome()), defaults: defaults)
        try await store.waitForTestSnapshot()
        let devices = store.devices
        try #require(devices.count >= 2)
        let first = devices[0].id
        let second = devices[1].id
        let panel = MenuBarPanelController.makePanel(
            theme: .classic, sharingPrivacy: ScreenSharingPrivacy(defaults: defaults)
        )
        let moveFocus = PanelKeyRouter.afterSearch(.init(code: kVK_DownArrow), .init())
        #expect(moveFocus == .moveFocus(1))
        let moved = try #require(NSEvent.mouseEvent(
            with: .mouseMoved, location: NSPoint(x: 10, y: 10), modifierFlags: [],
            timestamp: 0, windowNumber: panel.windowNumber, context: nil,
            eventNumber: 0, clickCount: 0, pressure: 0
        ))

        store.focusedDeviceId = first
        panel.input.record(moveFocus)
        #expect(panel.input.mode == .keyboard)
        panel.input.selectHoveredCard(second, store: store, search: nil)
        #expect(store.focusedDeviceId == first)

        panel.sendEvent(moved)
        #expect(panel.input.mode == .mouse)
        panel.input.selectHoveredCard(second, store: store, search: nil)
        #expect(store.focusedDeviceId == second)

        panel.input.record(moveFocus)
        #expect(panel.input.mode == .keyboard)
        panel.input.selectHoveredCard(first, store: store, search: nil)
        #expect(store.focusedDeviceId == second)
    }
}
