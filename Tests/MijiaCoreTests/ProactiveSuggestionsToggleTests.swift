import Foundation
import KeychainTestSupport
import PreferencesTestSupport
import StateTestSupport
import Testing
@testable import MijiaCore

/// P5b-M: macOS 主动建议 on its own switch, mirroring P5b-W.
@Suite(.timeLimit(.minutes(5)))
@MainActor
struct ProactiveSuggestionsToggleTests {
    nonisolated static let frozenNow = Date(timeIntervalSince1970: 1_800_000_000)

    static let desk = SmartDevice(
        id: "dev_desk", name: "书房台灯", roomId: "shu_fang", roomName: "书房",
        model: "yeelink.light.lamp4", isOnline: true,
        kind: .light(LightSpec(entityId: "light.desk", isOn: false))
    )
    static let ceiling = SmartDevice(
        id: "dev_ceiling", name: "客厅吸顶灯", roomId: "ke_ting", roomName: "客厅",
        model: "yeelink.light.ceiling20", isOnline: true,
        kind: .light(LightSpec(entityId: "light.ceiling", isOn: true, brightnessPercent: 80))
    )

    static func leak(_ alarming: Bool) -> SmartDevice {
        SmartDevice(
            id: "sink", name: "水浸传感器", roomId: "chu_fang", roomName: "厨房",
            model: "test.sensor", isOnline: true,
            kind: .sensor(SensorSpec(battery: nil, observations: [
                SensorObservation(sourceId: "sink#miot:2", kind: .leak, alarming: alarming)
            ]))
        )
    }

    static func readings(_ temperature: Double) -> [EnvironmentReading] {
        [EnvironmentReading(id: "r1", label: "温湿度计", roomName: "客厅", temperature: temperature, humidity: 60)]
    }

    static func home(temperature: Double, leakAlarming: Bool = false) -> SynthesizedHome {
        SynthesizedHome(
            devices: [desk, ceiling, leak(leakAlarming)],
            environmentReadings: readings(temperature),
            scenes: []
        )
    }

    private func makeStore(
        temperature: Double = 29.5
    ) async throws -> (store: HomeStore, mock: MockHomeProvider, defaults: UserDefaults) {
        let defaults = InMemoryUserDefaults()
        defaults.set(true, forKey: "has_completed_onboarding")
        let mock = MockHomeProvider(snapshot: Self.home(temperature: temperature))
        let store = HomeStore(
            provider: mock,
            credentialVault: CredentialVault(storage: MemoryVaultStorage().storage),
            defaults: defaults
        )
        store.assistantNow = { Self.frozenNow }
        store.enableSafetyAlerts = false
        try await store.waitForTestSnapshot()
        store.enableSafetyAlerts = true
        #expect(store.homeBackend != .demo)
        #expect(store.proactiveSuggestionsEnabled)
        return (store, mock, defaults)
    }

    @Test("Fresh installs and upgrades both start with suggestions on")
    func defaults() async throws {
        let fresh = HomeStore(
            provider: MockHomeProvider(snapshot: SynthesizedHome(devices: [Self.desk], scenes: [])),
            credentialVault: CredentialVault(storage: MemoryVaultStorage().storage),
            defaults: InMemoryUserDefaults()
        )
        try await fresh.waitForTestSnapshot()
        #expect(fresh.capabilityResolutionMode == .freshInstall)
        #expect(fresh.proactiveSuggestionsEnabled, "manifest proactive-suggestions.defaultOnFreshInstall is true")

        let (legacy, _, _) = try await makeStore()
        #expect(legacy.capabilityResolutionMode == .legacyPreserved)
        #expect(legacy.setProactiveSuggestionsEnabled(false))
        #expect(legacy.proactiveSuggestionsEnabled == false)
        #expect(legacy.setProactiveSuggestionsEnabled(true))
        #expect(legacy.proactiveSuggestionsEnabled)
    }

    @Test("An uncertain identity read or a refused store write keeps the switch value")
    func refusals() async throws {
        let mem = MemoryVaultStorage()
        mem.readResult = .unavailable
        let defaults = InMemoryUserDefaults()
        defaults.set(true, forKey: "has_completed_onboarding")
        let uncertain = HomeStore(
            provider: MockHomeProvider(snapshot: SynthesizedHome(devices: [Self.desk], scenes: [])),
            credentialVault: CredentialVault(storage: mem.storage), defaults: defaults
        )
        try await uncertain.waitForTestSnapshot()
        #expect(uncertain.isIdentityUncertain)
        #expect(uncertain.setProactiveSuggestionsEnabled(false) == false)
        #expect(uncertain.proactiveSuggestionsEnabled, "fail-closed: the preserved value stays")

        let (store, _, storeDefaults) = try await makeStore()
        storeDefaults.set(Data("not json".utf8), forKey: CapabilitySelectionStore.storageKey)
        #expect(store.setProactiveSuggestionsEnabled(false) == false)
        #expect(store.proactiveSuggestionsEnabled, "a refused write must not leave a half-applied state")
    }

    @Test("Turning suggestions off persists across a store restart")
    func persistsAcrossRestart() async throws {
        let defaults = InMemoryUserDefaults()
        defaults.set(true, forKey: "has_completed_onboarding")
        let vault = CredentialVault(storage: MemoryVaultStorage().storage)
        let store = HomeStore(
            provider: MockHomeProvider(snapshot: SynthesizedHome(devices: [Self.desk], scenes: [])),
            credentialVault: vault, defaults: defaults
        )
        try await store.waitForTestSnapshot()
        #expect(store.setProactiveSuggestionsEnabled(false))

        let restarted = HomeStore(
            provider: MockHomeProvider(snapshot: SynthesizedHome(devices: [Self.desk], scenes: [])),
            credentialVault: vault, defaults: defaults
        )
        try await restarted.waitForTestSnapshot()
        #expect(restarted.proactiveSuggestionsEnabled == false)
    }

    @Test("Off: every suggestion entry and the snapshot cadence do zero suggestion work")
    func offDoesZeroSuggestionWork() async throws {
        let (store, mock, _) = try await makeStore()
        store.presentAssistantBar()
        #expect(store.assistantSuggestions.isEmpty == false, "control: on, the bar shows chips")
        #expect(store.setProactiveSuggestionsEnabled(false))
        #expect(store.assistantSuggestions.isEmpty, "closing clears the displayed chips")
        store.proactiveWorkCounters = ProactiveWorkCounters()

        store.presentAssistantBar()
        store.refreshProactiveSuggestionCacheIfStale()

        await mock.updateSnapshot(Self.home(temperature: 24))
        try await awaitState { store.environmentReadings.first?.temperature == 24 }

        #expect(store.proactiveWorkCounters == ProactiveWorkCounters(), "no signature, ranking or cache read")
        #expect(store.assistantSuggestions.isEmpty, "no chip and no count")
        #expect(store.assistantState == .idle, "no prompt")
    }

    @Test("Automation off preserves safety alerts, undo, scheduled commands and the lock guard")
    func automationOffLeavesIndependentConsumersRunning() async throws {
        let (store, mock, _) = try await makeStore()
        let write = await store.runAutomation(
            intents: [.init(targetId: Self.desk.id, operation: .power(true))], title: "开灯"
        )
        #expect(write.succeededCount == 1)
        store.pauseUndoBannerCountdown()
        #expect(store.setEventAutomationEnabled(false))

        var alerts: [SafetyAlert] = []
        store.onSafetyAlert = { alerts.append($0) }
        await mock.updateSnapshot(Self.home(temperature: 24, leakAlarming: true))
        try await awaitState { store.environmentReadings.first?.temperature == 24 }
        #expect(alerts.count == 1)

        let desk = try #require(store.devices.first { $0.id == Self.desk.id })
        store.setScreenLocked(true)
        #expect(store.togglePrimary(desk) == nil)
        #expect(store.toastNotice?.message == store.screenLockBlockedMessage)
        #expect(store.undoTurnAllOff() == nil)
        #expect(store.undoBanner != nil)
        store.setScreenLocked(false)
        let undo = try #require(store.undoTurnAllOff())
        await undo.value
        #expect(await mock.executedCommands.contains(.setLightPower(entityId: "light.desk", isOn: false)))

        let gate = ScheduledCommandTestSupport.SleepGate()
        store.assistantSleep = { _ in await gate.sleep() }
        _ = await store.runAssistantCommand("10分钟后打开书房台灯")
        #expect(store.scheduledCommands.count == 1)
        try await awaitState { gate.waiting == 1 }
        gate.release()
        try await awaitState { store.scheduledCommands.isEmpty }
        try await awaitState { store.devices.first { $0.id == Self.desk.id }?.isActiveOn == true }
    }

    @Test("Off: safety alerts, undo expiry and saved timers still run on the same cadence")
    func offKeepsSafetyUndoAndTimers() async throws {
        let (store, mock, _) = try await makeStore()
        #expect(store.setProactiveSuggestionsEnabled(false))
        store.proactiveWorkCounters = ProactiveWorkCounters()
        var alerts: [SafetyAlert] = []
        store.onSafetyAlert = { alerts.append($0) }

        await mock.updateSnapshot(Self.home(temperature: 24, leakAlarming: true))
        try await awaitState { store.environmentReadings.first?.temperature == 24 }
        #expect(alerts.count == 1, "the leak alert still fires")
        #expect(alerts.first?.body.contains("水浸传感器") == true)

        store.scheduleUndoBanner(
            title: "已打开书房台灯", restoreCommands: [], previousDevices: [], deviceCount: 1, duration: 0.05
        )
        #expect(store.undoBanner != nil)
        try await awaitState { store.undoBanner == nil }

        let gate = ScheduledCommandTestSupport.SleepGate()
        store.assistantSleep = { _ in await gate.sleep() }
        _ = await store.runAssistantCommand("10分钟后打开书房台灯")
        #expect(store.scheduledCommands.count == 1)
        await waitUntil { gate.waiting == 1 }
        gate.release()
        try await awaitState { store.scheduledCommands.isEmpty }
        await waitUntil { await mock.executedCommands.contains(.setLightPower(entityId: "light.desk", isOn: true)) }

        #expect(store.proactiveWorkCounters == ProactiveWorkCounters(), "the positive controls did no suggestion work")
        #expect(store.assistantSuggestions.isEmpty)
    }

    @Test("Re-enabling refreshes local suggestions from the next snapshot")
    func reenableRefreshes() async throws {
        let (store, mock, _) = try await makeStore()
        #expect(store.setProactiveSuggestionsEnabled(false))
        #expect(store.setProactiveSuggestionsEnabled(true))
        await mock.updateSnapshot(Self.home(temperature: 24))
        try await awaitState { store.lastProactiveRefreshSignature != nil }
        #expect(store.assistantSuggestions.isEmpty == false)
    }
}
