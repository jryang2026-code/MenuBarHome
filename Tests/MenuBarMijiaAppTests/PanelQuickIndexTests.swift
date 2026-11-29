import AppKit
import Carbon
import Foundation
import PreferencesTestSupport
import SwiftUI
import Testing
@testable import MijiaCore
@testable import MenuBarMijiaApp

extension PanelPresentationTests {
    /// Digit shortcuts must control the card wearing the badge in `ClassicControlCenterPanel`.
    /// The real classic panel is rendered so the published order is the one the view draws, and
    /// each press goes through `PanelKeyRouter` into the same seam the app-wide key monitor calls.
    /// The window and standard `UserDefaults` are process-wide, so the suite is serialized.
    @MainActor
    @Suite(.serialized)
    struct PanelQuickIndexTests {
        init() {
            SnapshotWindow.pinOverlayScrollers()
        }

        @Test("Digit 1 controls the first rendered card wearing badge 1")
        func digitControlsBadgeOne() async throws {
            let harness = try await QuickIndexHarness(home: QuickIndexHarness.twoRoomHome)
            defer { harness.tearDown() }

            try await harness.waitForOrder(["a1", "a2", "b1"])
            #expect(PanelQuickIndexState.shared.order?.badges == ["a1": 1, "a2": 2, "b1": 3])

            let before = await harness.commandCount()
            harness.press(1)
            let command = try await harness.nextCommand(after: before)
            #expect(command == .setLightPower(entityId: "light.a1", isOn: false))
        }

        @Test("Removing a favorite renumbers the badges the digits follow")
        func favoriteRemovalRenumbersDigits() async throws {
            let harness = try await QuickIndexHarness(
                home: QuickIndexHarness.twoRoomHome,
                favorites: ["b1"]
            )
            defer { harness.tearDown() }

            try await harness.waitForOrder(["b1", "a1", "a2"])

            harness.store.toggleFavorite("b1")
            try await harness.waitForOrder(["a1", "a2", "b1"])

            let before = await harness.commandCount()
            harness.press(1)
            let command = try await harness.nextCommand(after: before)
            #expect(command == .setLightPower(entityId: "light.a1", isOn: false))
        }

        @Test("A saved card order renumbers the digits")
        func savedCardOrderRenumbersDigits() async throws {
            let harness = try await QuickIndexHarness(home: QuickIndexHarness.twoRoomHome)
            defer { harness.tearDown() }

            try await harness.waitForOrder(["a1", "a2", "b1"])

            PanelLayoutStore.shared(for: harness.store.userDefaults)
                .setOrder(["b1", "a2", "a1"])
            try await harness.waitForOrder(["b1", "a2", "a1"])

            let before = await harness.commandCount()
            harness.press(1)
            let command = try await harness.nextCommand(after: before)
            #expect(command == .setLightPower(entityId: "light.b1", isOn: false))
        }

        @Test("A device hidden after the order was published is never controlled")
        func hiddenDeviceIsNeverControlled() async throws {
            let harness = try await QuickIndexHarness(home: QuickIndexHarness.singleDeviceHome)
            defer { harness.tearDown() }

            try await harness.waitForOrder(["b1"])
            harness.store.hideDevice("b1")
            // Even before the panel redraws, a stale badge must not toggle the hidden device.
            let before = await harness.commandCount()
            harness.press(1)
            try await Task.sleep(for: .milliseconds(200))
            let after = await harness.commandCount()
            #expect(after == before, "a hidden device must not be toggled by a stale badge")

            try await harness.waitForOrder([])
        }

        @Test("Clearing the registered order falls back to HomeStore.selectQuickIndex")
        func missingOrderFallsBackToStore() async throws {
            let harness = try await QuickIndexHarness(home: QuickIndexHarness.twoRoomHome)
            defer { harness.tearDown() }

            try await harness.waitForOrder(["a1", "a2", "b1"])

            PanelQuickIndexState.shared.clear()
            #expect(PanelQuickIndexState.shared.order == nil)
            let before = await harness.commandCount()
            harness.press(2)
            let command = try await harness.nextCommand(after: before)
            #expect(command == .setLightPower(entityId: "light.a2", isOn: false))
        }

        @Test("Detaching the classic panel withdraws its number order")
        func leavingPanelClearsOrder() async throws {
            let harness = try await QuickIndexHarness(home: QuickIndexHarness.twoRoomHome)
            defer { harness.tearDown() }

            try await harness.waitForOrder(["a1", "a2", "b1"])
            harness.detachPanel()

            let deadline = Date().addingTimeInterval(2)
            while Date() < deadline, PanelQuickIndexState.shared.order != nil {
                QuickIndexHarness.pump()
                try await Task.sleep(for: .milliseconds(20))
            }
            #expect(PanelQuickIndexState.shared.order == nil)
        }
    }
}

// MARK: - Fixture

@MainActor
private final class QuickIndexHarness {
    enum FixtureError: Error {
        case missingCommand
    }

    static let roomA = RoomArea(id: "room_a", name: "Room A", sortOrder: 0)
    static let roomB = RoomArea(id: "room_b", name: "Room B", sortOrder: 1)

    static var singleDeviceHome: SynthesizedHome {
        SynthesizedHome(
            rooms: [roomB],
            devices: [light("b1", room: roomB)]
        )
    }

    static var twoRoomHome: SynthesizedHome {
        SynthesizedHome(
            rooms: [roomA, roomB],
            devices: [
                light("a1", room: roomA),
                light("a2", room: roomA),
                light("b1", room: roomB)
            ]
        )
    }

    static func light(_ id: String, room: RoomArea) -> SmartDevice {
        SmartDevice(
            id: id,
            name: id,
            roomId: room.id,
            roomName: room.name,
            model: "test.light",
            isOnline: true,
            kind: .light(LightSpec(entityId: "light.\(id)", isOn: true))
        )
    }

    /// Values the panel reads through `@AppStorage` on `.standard`.
    static let isolatedStandardKeys = [
        GroupPrefs.groupsKey,
        GroupPrefs.mapKey,
        GroupPrefs.aliasesKey,
        RoomPrefs.aliasesKey,
        RoomPrefs.orderKey,
        KindOrderPrefs.orderKey,
        PanelPrefs.climatePanelKey,
        DeviceLayoutPrefs.orderKey,
        DeviceLayoutPrefs.storageKey
    ]

    let store: HomeStore
    let mock: MockHomeProvider
    private let savedStandard: [(String, Any?)]
    private let window: NSWindow
    private var hosting: NSHostingView<AnyView>?

    init(home: SynthesizedHome, favorites: [String] = []) async throws {
        _ = NSApplication.shared
        // One instance for the seed and for the store: a second `UserDefaults(suiteName:)` reads
        // through cfprefsd and can serve a stale cache (#309).
        let defaults = InMemoryUserDefaults()
        self.savedStandard = Self.isolatedStandardKeys.map {
            ($0, UserDefaults.standard.object(forKey: $0))
        }
        for key in Self.isolatedStandardKeys { UserDefaults.standard.removeObject(forKey: key) }
        UserDefaults.standard.set(true, forKey: PanelPrefs.climatePanelKey)
        UserDefaults.standard.set("[]", forKey: GroupPrefs.groupsKey)
        UserDefaults.standard.set("{}", forKey: GroupPrefs.mapKey)
        UserDefaults.standard.set("{}", forKey: GroupPrefs.aliasesKey)
        UserDefaults.standard.set("{}", forKey: RoomPrefs.aliasesKey)
        UserDefaults.standard.set("[]", forKey: RoomPrefs.orderKey)
        UserDefaults.standard.set("[]", forKey: KindOrderPrefs.orderKey)
        UserDefaults.standard.set("[]", forKey: DeviceLayoutPrefs.orderKey)
        UserDefaults.standard.set("{}", forKey: DeviceLayoutPrefs.storageKey)

        // The store's own suite: onboarding off, no update check, and an explicit empty favorites
        // key so the first snapshot does not seed favorites behind the test.
        defaults.set(true, forKey: "has_completed_onboarding")
        defaults.set(false, forKey: "automatically_checks_for_updates")
        defaults.set([String](), forKey: HomePreferences.favoriteDeviceIds.key)
        defaults.set([String](), forKey: HomePreferences.favoriteOrder.key)

        let mock = MockHomeProvider(snapshot: home)
        self.mock = mock
        let store = HomeStore(provider: mock, defaults: defaults)
        self.store = store
        try await store.waitForTestSnapshot()
        if !favorites.isEmpty {
            store.favoriteDeviceIds = Set(favorites)
            store.favoriteOrder = favorites
        }

        #if DEBUG
        LayoutUIState.shared.resetForTesting()
        #endif
        PanelSearchState.shared.end()
        PanelQuickIndexState.shared.clear()

        let root = AnyView(
            ClassicControlCenterPanel(store: store)
                .environment(\.colorScheme, .light)
                .environment(\.reduceMotionOverride, true)
                .environment(\.reduceTransparencyOverride, true)
                .transaction { $0.disablesAnimations = true }
        )
        let hosting = NSHostingView(rootView: root)
        hosting.frame = NSRect(x: 0, y: 0, width: 376, height: 560)
        self.hosting = hosting

        let window = NSWindow(
            contentRect: NSRect(x: 60, y: 120, width: 376, height: 560),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.alphaValue = 0
        window.hasShadow = false
        window.contentView = hosting
        self.window = window
        window.orderFront(nil)
        for _ in 0..<4 { Self.pump() }
    }

    /// Renders and runs the main run loop briefly, like a display pass.
    static func pump(_ seconds: TimeInterval = 0.02) {
        CFRunLoopRunInMode(.defaultMode, seconds, false)
    }

    /// Waits for the mounted panel to publish `expected` as the order its badges draw.
    func waitForOrder(_ expected: [String]) async throws {
        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline {
            if PanelQuickIndexState.shared.order?.deviceIds == expected { return }
            Self.pump(0.02)
            try await Task.sleep(for: .milliseconds(20))
        }
        let actual = PanelQuickIndexState.shared.order?.deviceIds
        try #require(
            actual == expected,
            "the classic panel drew \(actual.map { $0.joined(separator: ", ") } ?? "no order"), expected \(expected.joined(separator: ", "))"
        )
    }

    /// Sends a digit through the real router, then performs it exactly as the key monitor does.
    func press(_ digit: Int, theme: PanelTheme = .classic) {
        let key = PanelKeyRouter.Key(
            code: Int(kVK_ANSI_1) + (digit - 1),
            characters: "\(digit)"
        )
        let action = PanelKeyRouter.afterSearch(key, PanelKeyRouter.Context(isPanelWindow: true))
        guard case .selectQuickIndex(let routed) = action else {
            Issue.record("digit \(digit) routed to \(action) instead of the quick index")
            return
        }
        #expect(routed == digit)
        PanelQuickIndexState.shared.select(routed, store: store, theme: theme)
    }

    func commandCount() async -> Int {
        await mock.executedCommands.count
    }

    /// The command a press of the digit produced, once the store's async toggle reaches the mock.
    func nextCommand(after count: Int) async throws -> DeviceCommand {
        let deadline = Date().addingTimeInterval(3)
        while Date() < deadline {
            let commands = await mock.executedCommands
            if commands.count > count, let last = commands.last { return last }
            Self.pump(0.02)
            try await Task.sleep(for: .milliseconds(20))
        }
        throw FixtureError.missingCommand
    }

    /// Removes the hosted panel.
    func detachPanel() {
        hosting = nil
        window.contentView = nil
        for _ in 0..<4 { Self.pump() }
    }

    func tearDown() {
        detachPanel()
        window.orderOut(nil)
        PanelQuickIndexState.shared.clear()
        PanelSearchState.shared.end()
        for (key, value) in savedStandard {
            if let value {
                UserDefaults.standard.set(value, forKey: key)
            } else {
                UserDefaults.standard.removeObject(forKey: key)
            }
        }
    }
}
