import Foundation
import PreferencesTestSupport
import Testing
@testable import MijiaCore

struct AssistantTests {
    // MARK: - Fixture

    static let studyCeiling = SmartDevice(
        id: "dev_study_ceiling", name: "书房吸顶灯", roomId: "shu_fang", roomName: "书房",
        model: "yeelink.light.ceiling20", isOnline: true,
        kind: .light(LightSpec(
            entityId: "light.study_ceiling",
            isOn: false,
            availableEffects: ["Day", "Night"]
        ))
    )
    static let studyDesk = SmartDevice(
        id: "dev_study_desk", name: "书房台灯", roomId: "shu_fang", roomName: "书房",
        model: "yeelink.light.lamp4", isOnline: true,
        kind: .light(LightSpec(entityId: "light.study_desk", isOn: false))
    )
    static let livingAC = SmartDevice(
        id: "dev_living_ac", name: "客厅空调", roomId: "ke_ting", roomName: "客厅",
        model: "xiaomi.aircondition.mt0", isOnline: true,
        kind: .climate(ClimateSpec(
            entityId: "climate.living_ac", isOn: false, hvacMode: "off",
            availableModes: ["off", "cool", "heat", "dry", "fan_only", "auto"],
            targetTemperature: 24
        ))
    )
    static let bedsideLamp = SmartDevice(
        id: "dev_bedside", name: "主卧床头灯", roomId: "zhu_wo", roomName: "主卧",
        model: "yeelink.light.bslamp2", isOnline: true,
        kind: .light(LightSpec(entityId: "light.bedside", isOn: true, brightnessPercent: 80))
    )
    static let guestHeater = SmartDevice(
        id: "dev_guest_heater", name: "次卧电暖器", roomId: "ci_wo", roomName: "次卧",
        model: "zhimi.heater.za2", isOnline: true,
        kind: .climate(ClimateSpec(
            entityId: "climate.guest_heater", isOn: false, hvacMode: "off",
            availableModes: ["off", "heat"], targetTemperature: 20
        ))
    )
    static let devices = [studyCeiling, studyDesk, livingAC, bedsideLamp, guestHeater]
    static let scenes = [
        HomeScene(id: "scene_home", name: "回家模式", entityId: "scene.home"),
        HomeScene(id: "scene_sleep", name: "睡眠模式", entityId: "scene.sleep")
    ]

    static func parse(_ text: String) -> IntentPlan? {
        LocalIntentParser.parse(text, devices: devices, scenes: scenes)
    }

    // MARK: - LocalIntentParser

    @Test("书房灯月光模式 switches the study ceiling light to Night effect instead of dimming")
    func studyMoonlightEffect() throws {
        let plan = try #require(Self.parse("书房灯月光模式"))
        #expect(plan.source == .local)
        #expect(plan.intents == [
            DeviceIntent(targetId: "dev_study_ceiling", operation: .lightEffect("Night"))
        ])
        #expect(plan.reply == "已书房吸顶灯切换为月光模式")

        let dayPlan = try #require(Self.parse("把书房吸顶灯切换为日光模式"))
        #expect(dayPlan.intents == [
            DeviceIntent(targetId: "dev_study_ceiling", operation: .lightEffect("Day"))
        ])
        #expect(dayPlan.reply == "已书房吸顶灯切换为日光模式")

        // A desk lamp without availableEffects cannot accept Night mode when explicitly named.
        #expect(Self.parse("书房台灯月光模式") == nil)
    }

    @Test("关掉所有的灯 turns off every light")
    func allLightsOff() throws {
        let plan = try #require(Self.parse("关掉所有的灯"))
        #expect(plan.intents == [
            DeviceIntent(targetId: "dev_study_ceiling", operation: .power(false)),
            DeviceIntent(targetId: "dev_study_desk", operation: .power(false)),
            DeviceIntent(targetId: "dev_bedside", operation: .power(false))
        ])
    }

    @Test("Climate temperature and mode commands")
    func climateCommands() throws {
        #expect(Self.parse("客厅空调调到26度")?.intents == [
            DeviceIntent(targetId: "dev_living_ac", operation: .targetTemperature(26))
        ])
        #expect(Self.parse("客厅空调制冷")?.intents == [
            DeviceIntent(targetId: "dev_living_ac", operation: .hvacMode("cool"))
        ])
        #expect(Self.parse("把客厅空调调到26度制冷")?.intents == [
            DeviceIntent(targetId: "dev_living_ac", operation: .hvacMode("cool")),
            DeviceIntent(targetId: "dev_living_ac", operation: .targetTemperature(26))
        ])
    }

    @Test("Brightness, kind words, scenes")
    func miscCommands() {
        // "调暗" is an absolute dim level; "调暗一点" is relative to the current 80%.
        #expect(Self.parse("主卧灯调暗")?.intents == [
            DeviceIntent(targetId: "dev_bedside", operation: .brightness(20))
        ])
        #expect(Self.parse("主卧灯调暗一点")?.intents == [
            DeviceIntent(targetId: "dev_bedside", operation: .brightness(60))
        ])
        #expect(Self.parse("书房台灯亮度50%")?.intents == [
            DeviceIntent(targetId: "dev_study_desk", operation: .brightness(50))
        ])
        // 空调 excludes heaters, so the home has exactly one and it's unambiguous.
        #expect(Self.parse("打开空调")?.intents == [
            DeviceIntent(targetId: "dev_living_ac", operation: .power(true))
        ])
        // The only heater is off, so a category-only close answers instead of switching it (#273).
        #expect(Self.parse("关闭电暖器")?.intents.isEmpty == true)
        #expect(Self.parse("关闭电暖器")?.reply == "电暖器都关着")
        #expect(Self.parse("关闭次卧电暖器")?.intents == [
            DeviceIntent(targetId: "dev_guest_heater", operation: .power(false))
        ])
        // 卧室 tolerantly maps to 主卧
        #expect(Self.parse("关掉卧室的灯")?.intents == [
            DeviceIntent(targetId: "dev_bedside", operation: .power(false))
        ])
        #expect(Self.parse("执行回家模式")?.intents == [
            DeviceIntent(targetId: "scene_home", operation: .activateScene)
        ])
    }

    @Test("Unsure utterances return nil locally")
    func unsureReturnsNil() {
        #expect(Self.parse("我要睡觉了") == nil)
        #expect(Self.parse("打开") == nil)
        // 3 lights, 2 of them off: a bare open offers the dark ones instead of running (#274).
        #expect(Self.parse("打开灯")?.intents.isEmpty == true)
        #expect(Self.parse("打开灯")?.reply == "关着：书房吸顶灯、书房台灯。请说出房间或设备名")
        #expect(Self.parse("打开书房灯关掉客厅空调") == nil)   // contradictory power verbs
        #expect(Self.parse("客厅空调调亮") == nil)            // brightness invalid for climate
        #expect(Self.parse("打开厨房灯") == nil)              // no such room
    }

    @Test("UserHabitMemory learns time-bucket habits, personal phrases, and filters already-active states")
    func userHabitMemoryLearning() {
        var memory = UserHabitMemory()
        // TimeBucket reads the machine's local time, so build 21:30 in the local zone too.
        let calendar = Calendar.current
        let eveningDate = calendar.date(from: DateComponents(year: 2026, month: 10, day: 16, hour: 21, minute: 30))!

        memory.record(
            utterance: "老规矩写代码",
            intents: [
                DeviceIntent(targetId: "dev_study_ceiling", operation: .lightEffect("Night")),
                DeviceIntent(targetId: "dev_living_ac", operation: .targetTemperature(25))
            ],
            devices: Self.devices,
            scenes: Self.scenes,
            now: eveningDate
        )

        let suggestions = L10n.$overrideTemperatureUnit.withValue(.celsius) {
            memory.topSuggestions(for: eveningDate, devices: Self.devices, scenes: Self.scenes)
        }
        #expect(suggestions.map(\.title) == ["书房吸顶灯·月光模式", "客厅空调·25°C", "关闭主卧床头灯", "打开书房台灯"])
        let fahrenheitSuggestions = L10n.$overrideTemperatureUnit.withValue(.fahrenheit) {
            memory.topSuggestions(for: eveningDate, devices: Self.devices, scenes: Self.scenes)
        }
        #expect(fahrenheitSuggestions.map(\.title) == ["书房吸顶灯·月光模式", "客厅空调·77°F", "关闭主卧床头灯", "打开书房台灯"])
        #expect(fahrenheitSuggestions.map(\.intents) == suggestions.map(\.intents))
    }

    // MARK: - HomeStore integration

    @MainActor
    private func makeStore() async throws -> (HomeStore, MockHomeProvider) {
        let mock = MockHomeProvider(snapshot: SynthesizedHome(devices: Self.devices, scenes: Self.scenes))
        let store = HomeStore(provider: mock, defaults: InMemoryUserDefaults())
        store.assistantAutoResetTiming = .never
        try await store.waitForTestSnapshot()
        return (store, mock)
    }

    @Test("Snapshot queries bypass write confirmation and timers")
    @MainActor
    func storeAnswersStateQueriesWithoutExecutingCommands() async throws {
        let (store, mock) = try await makeStore()
        store.applyDeviceAliases([Self.bedsideLamp.id: "阅读灯"])
        store.isScreenLocked = true

        let plan = try #require(await store.runAssistantCommand("ydd 开着吗"))
        #expect(plan.intents.isEmpty)
        #expect(plan.suggestions.isEmpty)
        #expect(store.assistantState == .done("阅读灯：开着，亮度 80%"))

        let missing = await store.runAssistantCommand("未知设备开着吗")
        #expect(missing == nil)
        #expect(store.assistantState == .failed("当前快照没有可回答的状态"))

        let delayed = await store.runAssistantCommand("10分钟后阅读灯关了吗")
        #expect(delayed == nil)
        #expect(store.scheduledCommands.isEmpty)
        #expect(await mock.executedCommands.isEmpty)
    }

    @Test("runAssistantCommand dispatches local plans with optimistic state and undo")
    @MainActor
    func storeRunsLocalPlan() async throws {
        let (store, mock) = try await makeStore()

        let plan = try #require(await store.runAssistantCommand("打开书房灯"))
        #expect(plan.source == .local)
        let executed = await mock.executedCommands
        #expect(executed.count == 2)
        #expect(executed.contains(.setLightPower(entityId: "light.study_ceiling", isOn: true)))
        #expect(executed.contains(.setLightPower(entityId: "light.study_desk", isOn: true)))
        #expect(store.assistantState == .done("已打开书房吸顶灯、书房台灯"))
        #expect(store.undoBanner?.restoreCommands.count == 2)
        let studyActive = store.devices.filter { $0.roomName == "书房" }.map(\.isActiveOn)
        #expect(studyActive == [true, true])

        _ = await store.runAssistantCommand("书房灯月光模式")
        let afterMoonlight = await mock.executedCommands
        #expect(afterMoonlight.last == .setLightEffect(entityId: "light.study_ceiling", effect: "Night"))
        if case .light(let ceilingSpec)? = store.devices.first(where: { $0.id == "dev_study_ceiling" })?.kind {
            #expect(ceilingSpec.isOn == true)
            #expect(ceilingSpec.currentEffect == "Night")
        } else {
            Issue.record("Expected study ceiling light spec")
        }

        _ = await store.runAssistantCommand("把客厅空调调到26度制冷")
        let afterClimate = await mock.executedCommands
        #expect(Array(afterClimate.dropFirst(3)) == [
            .setClimateMode(entityId: "climate.living_ac", hvacMode: "cool"),
            .setClimateTemperature(entityId: "climate.living_ac", temperature: 26)
        ])
    }

    @Test("runAssistantCommand records a local execution receipt")
    @MainActor
    func storeRecordsLocalReceipt() async throws {
        let (store, _) = try await makeStore()
        _ = await store.runAssistantCommand("打开书房灯")
        let receipt = try #require(store.lastAssistantReceipt)
        #expect(receipt.route == .localRule)
        #expect(receipt.elapsedMilliseconds >= 0)
    }

    @Test("The receipt clears when the assistant reply resets")
    @MainActor
    func receiptClearsOnIdle() async throws {
        let (store, _) = try await makeStore()
        _ = await store.runAssistantCommand("打开书房灯")
        #expect(store.lastAssistantReceipt != nil)
        store.dismissAssistantBar()
        #expect(store.lastAssistantReceipt == nil)
    }

    @Test("A finished reply resets itself to idle after the reset delay")
    @MainActor
    func finishedReplyAutoResets() async throws {
        let (store, _) = try await makeStore()
        let (reset, advance) = AsyncStream<Void>.makeStream()
        defer { advance.finish() }
        store.assistantAutoResetTiming = .controlledSleep { delay in
            #expect(delay == .seconds(3.2))
            var iterator = reset.makeAsyncIterator()
            _ = await iterator.next()
        }
        _ = await store.runAssistantCommand("打开书房灯")
        let resetTask = try #require(store.assistantResetTask)
        #expect(store.assistantState == .done("已打开书房吸顶灯、书房台灯"))
        #expect(store.lastAssistantReceipt != nil)

        advance.finish()
        await resetTask.value
        #expect(store.assistantState == .idle)
        #expect(store.lastAssistantReceipt == nil)
    }

    @Test("runAssistantCommand rolls back and reports failure when the provider rejects")
    @MainActor
    func storeRollsBackOnFailure() async throws {
        let (store, mock) = try await makeStore()
        await mock.setShouldFail(true)
        _ = await store.runAssistantCommand("关掉主卧床头灯")
        #expect(store.assistantState == .failed("主卧床头灯 未响应"))
        #expect(store.devices.first(where: { $0.id == "dev_bedside" })?.isActiveOn == true)
    }
}
