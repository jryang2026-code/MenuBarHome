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
