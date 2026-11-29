import Foundation
import Testing
@testable import MijiaCore

/// Local proactive suggestions populate immediately without network requests and refresh when context changes.
@MainActor
struct ProactiveSuggestionRefreshTests {
    private static let ceiling = SmartDevice(
        id: "dev_ceiling", name: "客厅吸顶灯", roomId: "ke_ting", roomName: "客厅",
        model: "yeelink.light.ceiling20", isOnline: true,
        kind: .light(LightSpec(entityId: "light.ceiling", isOn: true, brightnessPercent: 80))
    )
    private static let floorLamp = SmartDevice(
        id: "dev_floor_lamp", name: "落地灯", roomId: "ke_ting", roomName: "客厅",
        model: "yeelink.light.lamp1", isOnline: true,
        kind: .light(LightSpec(entityId: "light.floor", isOn: true))
    )
    private static let deskLamp = SmartDevice(
        id: "dev_desk_lamp", name: "书房台灯", roomId: "shu_fang", roomName: "书房",
        model: "yeelink.light.lamp4", isOnline: true,
        kind: .light(LightSpec(entityId: "light.desk", isOn: false))
    )
    private static let ac = SmartDevice(
        id: "dev_ac", name: "客厅空调", roomId: "ke_ting", roomName: "客厅",
        model: "xiaomi.aircondition.mt0", isOnline: true,
        kind: .climate(ClimateSpec(
            entityId: "climate.ac", isOn: true, hvacMode: "cool",
            availableModes: ["off", "cool", "heat", "dry", "fan_only", "auto"],
            targetTemperature: 25
        ))
    )
    private static let plug = SmartDevice(
        id: "dev_plug", name: "路由器插座", roomId: "ke_ting", roomName: "客厅",
        model: "chuangmi.plug.m3", isOnline: true,
        kind: .plug(PlugSpec(switchEntityId: "switch.plug", isOn: true))
    )

    private static func readings(temperature: Double) -> [EnvironmentReading] {
        [EnvironmentReading(id: "r1", label: "温湿度计", roomName: "客厅", temperature: temperature, humidity: 60)]
    }

    private func makeStore(temperature: Double = 29.5, scenes: [HomeScene] = [], extraDevices: [SmartDevice] = []) async throws -> (HomeStore, MockHomeProvider) {
        let snapshot = SynthesizedHome(
            devices: [Self.ceiling, Self.floorLamp, Self.deskLamp, Self.ac, Self.plug] + extraDevices,
            environmentReadings: Self.readings(temperature: temperature),
            scenes: scenes
        )
        let mock = MockHomeProvider(snapshot: snapshot)
        let store = HomeStore(provider: mock, defaultsSuiteName: "test.proactive.refresh.\(UUID().uuidString)")
        try await store.waitForTestSnapshot()
        return (store, mock)
    }

    @Test("Panel opens with four actionable local suggestions and no network wait")
    func zeroDelayFill() async throws {
        let (store, _) = try await makeStore()

        store.presentAssistantBar()

        #expect(store.assistantSuggestions.count == 4)
        #expect(store.assistantState == .idle)
    }

    @Test("Switching homes invalidates the proactive signature")
    func homeSwitchInvalidatesProactiveSignature() async throws {
        let (store, _) = try await makeStore()
        store.homeBackend = .xiaomiCloud

        store.presentAssistantBar()
        #expect(store.lastProactiveRefreshSignature != nil)

        store.selectMiHome("home-2")
        #expect(store.lastProactiveRefreshSignature == nil)
    }

    @Test("Presenting the bar never clobbers a pending choice or a running command")
    func presentKeepsActiveAssistantState() async throws {
        let (store, _) = try await makeStore()
        let pinned = [AssistantSuggestion(id: "pinned", title: "置顶建议", intents: [])]
        store.setPreviewState(assistantState: .awaitingChoice("选一个"), suggestions: pinned)

        store.presentAssistantBar()

        #expect(store.assistantSuggestions == pinned)
        #expect(store.assistantState == .awaitingChoice("选一个"))
    }
}
