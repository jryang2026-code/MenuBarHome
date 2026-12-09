import PreferencesTestSupport
import Testing
@testable import MijiaCore
@testable import MenuBarMijiaApp

@MainActor
struct PanelSearchReturnTests {
    @Test("Return on a room with several devices highlights the first one and switches nothing")
    func returnOnSeveralMatchesHighlightsFirst() async throws {
        let lights = ["客厅吸顶灯", "客厅台灯"].enumerated().map { index, name in
            SmartDevice(
                id: "light-\(index)", name: name, roomId: "living", roomName: "客厅", model: "yeelink.light.lamp4",
                isOnline: true, kind: .light(LightSpec(entityId: "light.l\(index)", isOn: false))
            )
        }
        let provider = MockHomeProvider(snapshot: SynthesizedHome(devices: lights, scenes: []))
        let store = HomeStore(provider: provider, defaults: InMemoryUserDefaults())
        try await store.waitForTestSnapshot()

        let search = PanelSearchState()
        search.query = "客厅"
        var results = search.results(store: store)
        #expect(results.count == 2)
        var context = PanelSearchKeyboard.searchContext(state: search, store: store, results: results)
        #expect(PanelSearch.action(for: PanelSearchKey(kind: .return), context: context) == .selectBestMatch)

        search.selectBestMatch(in: results)
        #expect(search.isExplicitSelection)
        #expect(search.selected(in: results)?.id == results.first?.id)
        #expect(await provider.executedCommands.isEmpty)

        results = search.results(store: store)
        context = PanelSearchKeyboard.searchContext(state: search, store: store, results: results)
        #expect(PanelSearch.action(for: PanelSearchKey(kind: .return), context: context) == .toggleSelection)

        // A new query drops the pick, so the rule starts over.
        search.query = "客厅吸顶"
        #expect(!search.isExplicitSelection)
    }

    @Test("A vanished pick is not replaced by a different device on Return", arguments: [0, 1, 2])
    func returnAfterExplicitDeviceDisappears(remainingCount: Int) {
        let lights = (0...2).map { index in
            SmartDevice(
                id: "light-\(index)", name: "客厅灯 \(index)", roomId: "living", roomName: "客厅",
                model: "yeelink.light.lamp4", isOnline: true,
                kind: .light(LightSpec(entityId: "light.l\(index)", isOn: false))
            )
        }
        let provider = MockHomeProvider(snapshot: SynthesizedHome(devices: lights, scenes: []))
        let store = HomeStore(provider: provider, defaults: InMemoryUserDefaults())
        let search = PanelSearchState()
        search.query = "客厅"
        search.moveSelection(1, in: lights)
        #expect(search.selected(in: lights)?.id == lights[0].id)

        let remaining = Array(lights.dropFirst().prefix(remainingCount))
        #expect(search.selected(in: remaining) == nil)
        let key = PanelSearchKey(kind: .return)
        let stale = PanelSearchKeyboard.searchContext(state: search, store: store, results: remaining)
        #expect(PanelSearch.action(for: key, context: stale) == .selectBestMatch)

        search.selectBestMatch(in: remaining)
        let next = PanelSearchKeyboard.searchContext(state: search, store: store, results: remaining)
        #expect(PanelSearch.action(for: key, context: next) ==
            (remaining.isEmpty ? .selectBestMatch : .toggleSelection))
        #expect(search.selected(in: remaining)?.id == remaining.first?.id)
    }

    @Test("Success audio ignores declined and failed writes")
    func soundRequiresSuccessfulWrite() async {
        var successCount = 0
        await SoundFeedback.afterSuccessfulWrite(nil) { successCount += 1 }
        let rejected = Task<Bool, Never> { false }
        await SoundFeedback.afterSuccessfulWrite(rejected) { successCount += 1 }
        #expect(successCount == 0)

        let accepted = Task<Bool, Never> { true }
        await SoundFeedback.afterSuccessfulWrite(accepted) { successCount += 1 }
        #expect(successCount == 1)
    }

    @Test("The assistant's no-match reply carries a sentence the user can copy")
    func noMatchReplyHasExample() async throws {
        let light = SmartDevice(
            id: "light", name: "吸顶灯", roomId: "bed", roomName: "卧室", model: "yeelink.light.lamp4",
            isOnline: true, kind: .light(LightSpec(entityId: "light.bed", isOn: false))
        )
        let provider = MockHomeProvider(snapshot: SynthesizedHome(devices: [light], scenes: []))
        let store = HomeStore(provider: provider, defaults: InMemoryUserDefaults())
        try await store.waitForTestSnapshot()
        L10n.$overrideLanguage.withValue(.zhHans) {
            #expect(store.noMatchingActionReply == "没有找到可执行的设备操作，可以这样说：「关卧室灯」")
        }
    }
}
