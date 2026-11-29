import Foundation
import Testing
@testable import MijiaCore

struct PrivacyControlsTests {
    static let ceiling = SmartDevice(
        id: "dev_study_ceiling", name: "书房吸顶灯", roomId: "shu_fang", roomName: "书房",
        model: "yeelink.light.ceiling20", isOnline: true,
        kind: .light(LightSpec(entityId: "light.study_ceiling", isOn: true))
    )

    @Test("Legacy persisted habit JSON with bucket/dayType/phrases/sequences decodes safely and merges duplicates")
    func legacyHabitMemoryDecodesSafely() throws {
        let legacyJSON = """
        {
          "entries": [
            {"bucket": "夜晚", "dayType": "weekday", "targetId": "dev_study_ceiling", "operationKey": "power:off", "count": 2, "lastRecordedAt": 1000},
            {"bucket": "清晨", "dayType": "weekend", "targetId": "dev_study_ceiling", "operationKey": "power:off", "count": 3, "lastRecordedAt": 2000}
          ],
          "phrases": [{"phrase": "老规矩", "bucket": "夜晚", "summary": "关闭书房吸顶灯", "count": 5, "targets": []}],
          "sequences": [{"afterKey": "a|power:on", "targetId": "b", "operationKey": "power:off", "count": 2}],
          "lastAction": {"targetId": "dev_study_ceiling", "operationKey": "power:off", "recordedAt": 2000}
        }
        """
        let decoded = try JSONDecoder().decode(UserHabitMemory.self, from: Data(legacyJSON.utf8))
        #expect(decoded.entries.count == 1)
        #expect(decoded.entries.first?.targetId == "dev_study_ceiling")
        #expect(decoded.entries.first?.count == 5)
        #expect(decoded.entries.first?.lastRecordedAt == Date(timeIntervalSinceReferenceDate: 2000))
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
