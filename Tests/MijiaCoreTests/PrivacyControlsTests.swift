import Foundation
import Testing
@testable import MijiaCore

struct PrivacyControlsTests {
    static let ceiling = SmartDevice(
        id: "dev_study_ceiling", name: "书房吸顶灯", roomId: "shu_fang", roomName: "书房",
        model: "yeelink.light.ceiling20", isOnline: true,
        kind: .light(LightSpec(entityId: "light.study_ceiling", isOn: true))
    )

    @Test("Learned habits list as readable items that can be forgotten one by one")
    func readableItemsAndForget() {
        var memory = UserHabitMemory()
        memory.record(
            utterance: "老规矩",
            intents: [DeviceIntent(targetId: Self.ceiling.id, operation: .power(false))],
            devices: [Self.ceiling], scenes: [],
            now: Date(timeIntervalSince1970: 0)
        )
        let items = memory.readableItems(devices: [Self.ceiling], scenes: [])
        #expect(items.count == 2)
        #expect(items.contains { $0.text.contains("关闭书房吸顶灯") && $0.text.contains("1 次") })
        #expect(items.contains { $0.text.hasPrefix("口头禅「老规矩」") })

        for item in items { memory.forget(itemId: item.id) }
        #expect(memory.entries.isEmpty)
        #expect(memory.phrases.isEmpty)
    }

    @Test("Turning habit learning off stops recording")
    @MainActor
    func learningSwitch() async throws {
        let mock = MockHomeProvider(snapshot: SynthesizedHome(devices: [Self.ceiling], scenes: []))
        let store = HomeStore(provider: mock, defaultsSuiteName: "test.privacy.\(UUID().uuidString)")
        try await store.waitForTestSnapshot()
        #expect(store.isHabitLearningEnabled)
        _ = await store.runAssistantCommand("关闭书房吸顶灯")
        #expect(store.userHabitMemory.entries.count == 1)

        store.isHabitLearningEnabled = false
        _ = await store.runAssistantCommand("打开书房吸顶灯")
        #expect(store.userHabitMemory.entries.count == 1)
    }

    @Test("Privacy preferences persist across launches")
    @MainActor
    func persisted() async throws {
        let suite = "test.privacy.persist.\(UUID().uuidString)"
        let mock = MockHomeProvider(snapshot: SynthesizedHome(devices: [], scenes: []))
        let first = HomeStore(provider: mock, defaultsSuiteName: suite)
        first.isHabitLearningEnabled = false
        first.completeOnboarding()
        #expect(first.hasCompletedOnboarding == true)
        #expect(first.shouldShowOnboarding == false)

        let second = HomeStore(provider: mock, defaultsSuiteName: suite)
        #expect(second.isHabitLearningEnabled == false)
        #expect(second.hasCompletedOnboarding == true)

        second.reopenOnboarding()
        #expect(second.shouldShowOnboarding == true)
        second.completeOnboarding()
        #expect(second.shouldShowOnboarding == false)
    }
}
