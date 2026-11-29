import Foundation
import StateTestSupport
import Testing
@testable import MijiaCore

@Suite(.timeLimit(.minutes(1)))
@MainActor
struct RoomGroupAndDiffPreviewTests {
    private func dev(
        _ id: String, name: String? = nil, _ kind: DeviceKind,
        roomId: String = "living", roomName: String = "客厅", online: Bool = true
    ) -> SmartDevice {
        SmartDevice(id: id, name: name ?? id, roomId: roomId, roomName: roomName, model: "", isOnline: online, kind: kind)
    }

    private func makeStore(_ snapshot: SynthesizedHome) async throws -> (HomeStore, MockHomeProvider) {
        let provider = MockHomeProvider(snapshot: snapshot)
        let store = HomeStore(provider: provider, defaultsSuiteName: "test.roomgroup.\(UUID())")
        store.assistantAutoResetTiming = .never
        try await store.waitForTestSnapshot()
        return (store, provider)
    }

    @Test func diffPreviewGatesMultiDeviceAndHighRiskWhileSingleLowRiskRunsDirectly() async throws {
        let l1 = dev("l1", name: "客厅主灯", .light(.init(entityId: "light.1", isOn: true, brightnessPercent: 80)))
        let l2 = dev("l2", name: "客厅射灯", .light(.init(entityId: "light.2", isOn: true, brightnessPercent: 60)))
        let p1 = dev("p1", name: "书房插座", .plug(.init(switchEntityId: "switch.p1", isOn: false)), roomId: "study", roomName: "书房")
        let rooms = [RoomArea(id: "living", name: "客厅", sortOrder: 0), RoomArea(id: "study", name: "书房", sortOrder: 1)]
        let (store, provider) = try await makeStore(SynthesizedHome(rooms: rooms, devices: [l1, l2, p1]))

        _ = await store.runAssistantCommand("关闭客厅主灯", preferDiffPreview: true)
        #expect(store.pendingDiffPreview == nil)
        #expect(await provider.executedCommands == [.setLightPower(entityId: "light.1", isOn: false)])

        _ = await store.runAssistantCommand("打开客厅灯", preferDiffPreview: true)
        let multi = try #require(store.pendingDiffPreview)
        #expect(multi.items.count == 2 && !multi.hasHighRiskDevice)
        #expect(await provider.executedCommands.count == 1)

        store.cancelPendingDiffPreview()
        #expect(store.pendingDiffPreview == nil)
        #expect(await provider.executedCommands.count == 1)

        _ = await store.runAssistantCommand("打开书房插座", preferDiffPreview: true)
        let risky = try #require(store.pendingDiffPreview)
        #expect(risky.items.count == 1 && risky.hasHighRiskDevice && risky.items.first?.deviceName == "书房插座")
        #expect(await provider.executedCommands.count == 1)

        _ = await store.confirmPendingDiffPreview()
        #expect(store.pendingDiffPreview == nil)
        #expect(await provider.executedCommands == [
            .setLightPower(entityId: "light.1", isOn: false), .setSwitch(entityId: "switch.p1", isOn: true),
        ])
    }
}
