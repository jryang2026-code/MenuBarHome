import AppKit
import Foundation
import PreferencesTestSupport
import SwiftUI
import Testing
@testable import MenuBarMijiaApp
@testable import MijiaCore

@MainActor
@Suite("Pure AppKit Entry, Lazy Settings Window, and Prefs Memoization", .serialized)
struct AppKitEntryAndMemoizationTests {

    private func makeStore() async throws -> (HomeStore, InMemoryUserDefaults) {
        let defaults = InMemoryUserDefaults()
        let store = HomeStore(provider: MockHomeProvider(snapshot: DemoHomeProvider.defaultHome()), defaults: defaults)
        store.assistantAutoResetTiming = .never
        store.completeOnboarding()
        try await store.waitForTestSnapshot()
        return (store, defaults)
    }

    @Test("Pure AppKit main menu wires ⌘, ⌘W ⌘Q and standard Edit/Window shortcuts")
    func mainMenuWiresStandardShortcuts() throws {
        let opener = SettingsWindowOpener()
        let allItems = MenuBarMijiaApp.makeMainMenu(settingsTarget: opener).items
            .compactMap(\.submenu).flatMap(\.items)
        func item(_ key: String, _ mods: NSEvent.ModifierFlags = .command) -> NSMenuItem? {
            allItems.first {
                !$0.isSeparatorItem && $0.keyEquivalent == key
                    && $0.keyEquivalentModifierMask.intersection([.command, .shift, .option, .control]) == mods
            }
        }

        let settingsItem = try #require(item(","))
        #expect(settingsItem.target === opener)
        #expect(settingsItem.action == #selector(SettingsWindowOpener.openSettingsFromMenu(_:)))
        #expect(item("q")?.action == #selector(NSApplication.terminate(_:)))
        #expect(item("w")?.action == #selector(NSWindow.performClose(_:)))
        #expect(item("m")?.action == #selector(NSWindow.performMiniaturize(_:)))
        #expect(item("c")?.action == #selector(NSText.copy(_:)))
        #expect(item("v")?.action == #selector(NSText.paste(_:)))
        #expect(item("x")?.action == #selector(NSText.cut(_:)))
        #expect(item("a")?.action == #selector(NSText.selectAll(_:)))
        #expect(item("z")?.action == Selector(("undo:")))
        #expect(item("Z", [.command, .shift])?.action == Selector(("redo:")))
        #expect(MenuBarMijiaAppDelegate().applicationShouldTerminateAfterLastWindowClosed(NSApplication.shared) == false)
    }

    @Test("SettingsWindowOpener creates window lazily, reuses single instance, and tears down hosting view on close")
    func settingsWindowLazyLifecycleAndTeardown() async throws {
        _ = NSApplication.shared
        let (store, _) = try await makeStore()

        let opener = SettingsWindowOpener()
        opener.presentsActively = false
        opener.frameAutosaveName = nil
        opener.storeProvider = { store }
        var reclaimCalls = 0
        opener.reclaimMemory = { reclaimCalls += 1 }
        defer { opener.closeWindowIfOpen() }

        #expect(!opener.hasActiveWindow && opener.settingsWindow == nil)

        opener.show(tab: .connection)
        let firstWindow = try #require(opener.settingsWindow)
        #expect(opener.hasActiveWindow && firstWindow.contentView is NSHostingView<AnyView>)
        #expect(firstWindow.minSize == SettingsWindowController.minimumContentSize && reclaimCalls == 0)

        opener.show(tab: .privacy, anchor: .advancedDeviceWrites)
        #expect(opener.settingsWindow === firstWindow)
        #expect(opener.requestedTab == .privacy && opener.requestedAnchor == .advancedDeviceWrites)

        firstWindow.close()
        #expect(firstWindow.contentView == nil && !opener.hasActiveWindow && opener.settingsWindow == nil)
        #expect(reclaimCalls == 1)

        opener.show(tab: .about)
        let secondWindow = try #require(opener.settingsWindow)
        #expect(secondWindow !== firstWindow && secondWindow.contentView != nil)
        secondWindow.close()
        #expect(reclaimCalls == 2)
    }

    @Test("§17 WindowCloseGuard blocks window close on cancel/failed save and tears down once allowed")
    func settingsWindowCloseGuardPreservesUnsavedChangesAndTearsDownAfterApproval() async throws {
        _ = NSApplication.shared
        let (store, _) = try await makeStore()

        let unsaved = SettingsUnsavedChanges()
        var choice: SettingsUnsavedChanges.Choice = .cancel
        var discarded = false
        unsaved.register("ha", .init(title: "Home Assistant", isDirty: true, save: { false }, discard: { discarded = true }))

        let opener = SettingsWindowOpener()
        opener.presentsActively = false
        opener.frameAutosaveName = nil
        opener.storeProvider = { store }
        var reclaimCalls = 0
        opener.reclaimMemory = { reclaimCalls += 1 }
        opener.rootViewBuilder = { _ in
            AnyView(Color.clear.frame(width: 740, height: 560).background(WindowCloseGuard {
                unsaved.resolveBeforeLeaving(allowCancel: true) { _, _ in choice }
            }))
        }
        defer { opener.closeWindowIfOpen() }

        opener.show()
        let window = try #require(opener.settingsWindow)
        window.contentView?.layoutSubtreeIfNeeded()
        #expect(window.delegate is WindowCloseGuard.Delegate)

        // Avoid `NSWindow.performClose`: its close-button flash spins a nested RunLoop that causes
        // `swift_task_asyncMainDrainQueue` in `swiftpm-testing-helper` to exit(0) mid-suite.
        func attemptClose(_ window: NSWindow) {
            if window.delegate?.windowShouldClose?(window) ?? true {
                window.close()
            }
        }

        choice = .cancel
        attemptClose(window)
        #expect(opener.hasActiveWindow && window.contentView != nil && !discarded && reclaimCalls == 0)

        choice = .save
        attemptClose(window)
        #expect(opener.hasActiveWindow && window.contentView != nil && reclaimCalls == 0)

        choice = .discard
        attemptClose(window)
        #expect(discarded && window.contentView == nil && !opener.hasActiveWindow && reclaimCalls == 1)
    }

    @Test("RawJSONDecodeCache hits on identical raw strings, invalidates on new raw, and bounds capacity")
    func rawJSONDecodeCacheHitInvalidationAndEviction() {
        let cache = RawJSONDecodeCache<[String]>(capacity: 2)
        var calls = 0
        let decode: (String) -> [String] = { raw in
            calls += 1
            return (try? JSONDecoder().decode([String].self, from: Data(raw.utf8))) ?? []
        }

        #expect(cache.value(for: #"["a","b"]"#, decode: decode) == ["a", "b"] && calls == 1)
        #expect(cache.value(for: #"["a","b"]"#, decode: decode) == ["a", "b"] && calls == 1)
        #expect(cache.value(for: #"["c"]"#, decode: decode) == ["c"] && calls == 2)
        #expect(cache.value(for: #"["a","b"]"#, decode: decode) == ["a", "b"] && calls == 2)
        #expect(cache.value(for: #"["d"]"#, decode: decode) == ["d"] && calls == 3)
        #expect(cache.value(for: #"["a","b"]"#, decode: decode) == ["a", "b"] && calls == 4)
    }

    @Test("Prefs JSON decoders memoize repeated reads, fast-path empty defaults, and avoid search re-decodes")
    func prefsDecodersMemoizeAndAccelerateSearch() async throws {
        let beforeEmptyOrder = RoomPrefs.orderCache.decodeCount
        let beforeEmptyAliases = DeviceAliasPrefs.mapCache.decodeCount
        let beforeEmptyCollapsed = DeviceAliasPrefs.setCache.decodeCount
        #expect(RoomPrefs.decodeOrder("[]").isEmpty && RoomPrefs.decodeOrder("").isEmpty)
        #expect(DeviceAliasPrefs.map("{}").isEmpty && DeviceAliasPrefs.map("").isEmpty)
        #expect(DeviceAliasPrefs.set("[]").isEmpty)
        #expect(RoomPrefs.orderCache.decodeCount == beforeEmptyOrder)
        #expect(DeviceAliasPrefs.mapCache.decodeCount == beforeEmptyAliases)
        #expect(DeviceAliasPrefs.setCache.decodeCount == beforeEmptyCollapsed)

        let tag = UUID().uuidString
        let roomRaw = #"["room-\#(tag)-1","room-\#(tag)-2"]"#
        let kindRaw = #"["light-\#(tag)","plug-\#(tag)"]"#
        let orderBefore = RoomPrefs.orderCache.decodeCount
        #expect(RoomPrefs.decodeOrder(roomRaw) == ["room-\(tag)-1", "room-\(tag)-2"])
        #expect(RoomPrefs.decodeOrder(kindRaw) == ["light-\(tag)", "plug-\(tag)"])
        for _ in 0..<5 {
            _ = RoomPrefs.decodeOrder(roomRaw)
            _ = RoomPrefs.decodeOrder(kindRaw)
        }
        #expect(RoomPrefs.orderCache.decodeCount == orderBefore + 2)

        let updatedRoomRaw = #"["room-\#(tag)-2","room-\#(tag)-1"]"#
        #expect(RoomPrefs.decodeOrder(updatedRoomRaw) == ["room-\(tag)-2", "room-\(tag)-1"])
        #expect(RoomPrefs.orderCache.decodeCount == orderBefore + 3)

        let (store, defaults) = try await makeStore()
        let firstDevice = try #require(store.devices.first)
        defaults.set(DeviceLayoutPrefs.encodeOrder([firstDevice.id, "order-\(tag)"]), forKey: DeviceLayoutPrefs.orderKey)
        defaults.set(DeviceAliasPrefs.encode([firstDevice.id: "别名-\(tag)"]), forKey: DeviceAliasPrefs.aliasesKey)

        let search = PanelSearchState()
        let searchOrderBefore = DeviceLayoutPrefs.orderCache.decodeCount
        let searchAliasesBefore = DeviceAliasPrefs.mapCache.decodeCount
        search.query = "别"
        #expect(search.results(store: store).contains { $0.id == firstDevice.id })
        search.query = "别名"
        _ = search.results(store: store)
        search.query = "别名-\(tag)"
        #expect(search.results(store: store).contains { $0.id == firstDevice.id })
        #expect(DeviceLayoutPrefs.orderCache.decodeCount == searchOrderBefore + 1)
        #expect(DeviceAliasPrefs.mapCache.decodeCount == searchAliasesBefore + 1)
    }
}
