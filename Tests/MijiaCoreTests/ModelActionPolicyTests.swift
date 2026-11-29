import Foundation
import Testing
@testable import MijiaCore

/// #21: AI guesses below 80 % and risky actions (heaters, plugs, vacuums) wait for a tap.
struct ModelActionPolicyTests {
    static let devices = AssistantTests.devices
    static let scenes = AssistantTests.scenes
    static let plug = SmartDevice(
        id: "dev_plug", name: "书房插座", roomId: "shu_fang", roomName: "书房",
        model: "cuco.plug.v3", isOnline: true,
        kind: .plug(PlugSpec(switchEntityId: "switch.study_plug", isOn: true))
    )

    @Test("Probabilities come from probabilities[choice], then confidence, else count as 0")
    func probabilityReading() {
        #expect(ModelActionPolicy.probability(of: ["probabilities": ["a": 0.9], "confidence": 0.1], choice: "a") == 0.9)
        #expect(ModelActionPolicy.probability(of: ["probabilities": ["b": 0.9], "confidence": 0.3], choice: "a") == 0.3)
        #expect(ModelActionPolicy.probability(of: ["choice": "a"], choice: "a") == 0)
        #expect(ModelActionPolicy.probability(of: nil, choice: "a") == 0)
        #expect(ModelActionPolicy.probability(of: ["confidence": "85%"], choice: "a") == 0.85)
        #expect(ModelActionPolicy.probability(of: ["confidence": "50"], choice: "a") == 0.5)
        #expect(ModelActionPolicy.probability(of: ["confidence": 7], choice: "a") == 0.07)
    }

    @Test("Heater on, any plug switch and vacuum start need a tap; turning a heater off does not")
    func riskyActions() {
        let devices = Self.devices + [Self.plug]
        func confirms(_ id: String, _ op: IntentOperation) -> Bool {
            let decision = ModelActionPolicy.decide(
                devices: devices,
                scenes: [],
                payload: ModelDecisionPayload(actions: [
                    ChosenAction(intent: DeviceIntent(targetId: id, operation: op), confidence: 1, primaryChoice: false)
                ])
            )
            return decision.intents.isEmpty && decision.suggestions.flatMap(\.intents).map(\.targetId) == [id]
        }
        #expect(confirms("dev_guest_heater", .power(true)))
        #expect(confirms("dev_guest_heater", .hvacMode("heat")))
        #expect(confirms("dev_guest_heater", .targetTemperature(26)))
        #expect(!confirms("dev_guest_heater", .power(false)))
        #expect(!confirms("dev_guest_heater", .hvacMode("off")))
        #expect(confirms("dev_plug", .power(true)))
        #expect(confirms("dev_plug", .power(false)))
        #expect(!confirms("dev_study_ceiling", .power(true)))
        #expect(!confirms("dev_living_ac", .hvacMode("heat")))
        let missing = ModelActionPolicy.decide(
            devices: devices,
            scenes: [],
            payload: ModelDecisionPayload(actions: [
                ChosenAction(
                    intent: DeviceIntent(targetId: "missing", operation: .power(true)),
                    confidence: 1,
                    primaryChoice: false
                )
            ])
        )
        #expect(missing.intents.isEmpty)
        #expect(missing.suggestions.isEmpty)
    }

    @Test("Turning the unsure switch off lets low confidence run, but risky devices still ask")
    func unsureSwitchKeepsHazardRules() {
        let uncertain = ChosenAction(
            intent: DeviceIntent(targetId: "dev_study_ceiling", operation: .power(true)),
            confidence: 0.5,
            primaryChoice: true
        )
        let asking = ModelActionPolicy.decide(
            devices: Self.devices,
            scenes: [],
            payload: ModelDecisionPayload(actions: [uncertain])
        )
        #expect(asking.intents.isEmpty)
        #expect(asking.suggestions.map(\.id) == ["confirm:primary"])

        let bold = ModelActionPolicy.decide(
            devices: Self.devices,
            scenes: [],
            payload: ModelDecisionPayload(actions: [uncertain]),
            policy: ModelActionPolicy.ConfirmationPolicy(askWhenUnsure: false)
        )
        #expect(bold.intents == [DeviceIntent(targetId: "dev_study_ceiling", operation: .power(true))])
        #expect(bold.suggestions.isEmpty)

        let heater = ChosenAction(
            intent: DeviceIntent(targetId: "dev_guest_heater", operation: .power(true)),
            confidence: 0.99,
            primaryChoice: true
        )
        let hazard = ModelActionPolicy.decide(
            devices: Self.devices,
            scenes: [],
            payload: ModelDecisionPayload(actions: [heater]),
            policy: ModelActionPolicy.ConfirmationPolicy(askWhenUnsure: false)
        )
        #expect(hazard.intents.isEmpty)
        #expect(hazard.suggestions.map(\.id) == ["confirm:primary"])

        // The threshold stays the shipped number unless a caller passes one explicitly.
        let strict = ModelActionPolicy.decide(
            devices: Self.devices,
            scenes: [],
            payload: ModelDecisionPayload(actions: [
                ChosenAction(
                    intent: DeviceIntent(targetId: "dev_study_desk", operation: .power(true)),
                    confidence: 0.75,
                    primaryChoice: true
                )
            ]),
            policy: ModelActionPolicy.ConfirmationPolicy(threshold: 0.7)
        )
        #expect(strict.intents.map(\.targetId) == ["dev_study_desk"])
    }

    @Test("Switched lights classified as .light auto-run and parse lighting commands, while hazardous or non-light plugs stay .plug")
    func switchedLightsClassificationAndParsing() throws {
        func makePlug(
            id: String,
            name: String,
            model: String,
            switchEntityId: String = "switch.\(UUID().uuidString.prefix(8))",
            isOn: Bool = true,
            powerWritable: Bool = true
        ) -> SmartDevice {
            SmartDevice(
                id: id,
                name: name,
                roomId: "chu_fang",
                roomName: "厨房",
                model: model,
                isOnline: true,
                kind: .plug(PlugSpec(
                    switchEntityId: switchEntityId,
                    isOn: isOn,
                    powerWritable: powerWritable
                ))
            )
        }

        let positives: [SmartDevice] = [
            makePlug(id: "sw_kitchen", name: "厨房灯", model: "lumi.switch.b1nacn02"),
            makePlug(id: "sw_downlight", name: "筒灯", model: "lemesh.switch.sw2f12"),
            makePlug(id: "sw_en_light", name: "Kitchen Light", model: "lumi.switch.b1nacn02", switchEntityId: "switch.kitchen_light"),
            makePlug(id: "sw_warm_strip", name: "暖光灯带", model: "cuco.plug.cp1"),
            makePlug(id: "sw_lighting", name: "厨房照明", model: "090615.switch.09dh1"),
            makePlug(id: "sw_kitchen_trad", name: "廚房燈", model: "lumi.switch.b1nacn02"),
            makePlug(id: "sw_living_ceiling_trad", name: "客廳吸頂燈", model: "lumi.switch.b1nacn02"),
            makePlug(id: "sw_hall_lighting_trad", name: "玄關照明燈", model: "090615.switch.09dh1")
        ]

        for dev in positives {
            #expect(IntentDeviceCategory(dev) == .light, "\(dev.name) should be .light")
            #expect(
                !ModelActionPolicy.needsConfirmation(
                    DeviceIntent(targetId: dev.id, operation: .power(false)),
                    devices: [dev]
                ),
                "\(dev.name) off should not need confirmation"
            )
            #expect(
                !ModelActionPolicy.needsConfirmation(
                    DeviceIntent(targetId: dev.id, operation: .power(true)),
                    devices: [dev]
                ),
                "\(dev.name) on should not need confirmation"
            )
        }

        let kitchenLight = positives[0]
        let kitchenTradLight = positives[5]
        let kitchenPlug = makePlug(id: "plug_kitchen", name: "厨房插座", model: "cuco.plug.cp1")

        let offDecision = ModelActionPolicy.decide(
            devices: [kitchenLight, kitchenPlug],
            scenes: [],
            payload: ModelDecisionPayload(actions: [
                ChosenAction(
                    intent: DeviceIntent(targetId: kitchenLight.id, operation: .power(false)),
                    confidence: 0.95,
                    primaryChoice: true
                )
            ])
        )
        #expect(offDecision.intents == [DeviceIntent(targetId: kitchenLight.id, operation: .power(false))])
        #expect(offDecision.suggestions.isEmpty)

        for utterance in ["关厨房灯", "把厨房的灯关了", "关灯"] {
            let plan = try #require(
                LocalIntentParser.parse(utterance, devices: [kitchenLight, kitchenPlug], scenes: []),
                "LocalIntentParser should resolve \(utterance)"
            )
            #expect(plan.intents == [DeviceIntent(targetId: kitchenLight.id, operation: .power(false))], "\(utterance)")
        }

        let tradPlan = try #require(
            LocalIntentParser.parse("關廚房燈", devices: [kitchenTradLight, kitchenPlug], scenes: [])
        )
        #expect(tradPlan.intents == [DeviceIntent(targetId: kitchenTradLight.id, operation: .power(false))])

        let negatives: [SmartDevice] = [
            makePlug(id: "neg_steril", name: "杀菌灯", model: "lumi.switch.b1nacn02"),
            makePlug(id: "neg_uv_zh", name: "紫外线消毒灯", model: "lumi.switch.b1nacn02"),
            makePlug(id: "neg_uv_en", name: "UV灯", model: "cuco.plug.v3"),
            makePlug(id: "neg_bath_heat", name: "浴霸取暖灯", model: "lumi.switch.b1nacn02"),
            makePlug(id: "neg_ir", name: "红外烤灯", model: "lumi.switch.b1nacn02"),
            makePlug(id: "neg_mosquito", name: "灭蚊灯", model: "cuco.plug.v3"),
            makePlug(id: "neg_indicator", name: "路由器指示灯", model: "cuco.plug.v3"),
            makePlug(id: "neg_desk_outlet_zh", name: "台灯插座", model: "cuco.plug.v3"),
            makePlug(id: "neg_desk_outlet_en", name: "Desk Lamp Outlet", model: "cuco.plug.v3"),
            makePlug(id: "neg_uv_trad", name: "紫外線殺菌燈", model: "lumi.switch.b1nacn02"),
            makePlug(id: "neg_bath_heat_trad", name: "浴霸取暖燈", model: "lumi.switch.b1nacn02"),
            makePlug(id: "neg_ir_trad", name: "紅外烤燈", model: "lumi.switch.b1nacn02"),
            makePlug(id: "neg_mosquito_trad", name: "滅蚊燈", model: "cuco.plug.v3"),
            makePlug(id: "neg_mosquito_repel_trad", name: "驅蚊燈", model: "cuco.plug.v3"),
            makePlug(id: "neg_indicator_trad", name: "路由器指示燈", model: "cuco.plug.v3"),
            makePlug(id: "neg_signal_trad", name: "信號燈", model: "cuco.plug.v3"),
            makePlug(id: "neg_xunhao_trad", name: "訊號燈", model: "cuco.plug.v3"),
            makePlug(id: "neg_desk_outlet_trad", name: "檯燈插座", model: "cuco.plug.v3"),
            makePlug(id: "neg_ext_cord_trad", name: "延長線燈", model: "cuco.plug.v3"),
            makePlug(id: "neg_electric_heat_trad", name: "電暖燈", model: "lumi.switch.b1nacn02"),
            makePlug(id: "neg_healthpot_trad", name: "養生壺燈", model: "cuco.plug.v3"),
            makePlug(id: "neg_rice_cooker_trad", name: "電飯鍋燈", model: "cuco.plug.v3"),
            makePlug(id: "neg_stove_heater_trad", name: "暖爐燈", model: "lumi.switch.b1nacn02"),
            makePlug(id: "neg_bath_hot_air_trad", name: "浴室熱風燈", model: "lumi.switch.b1nacn02"),
            makePlug(id: "neg_dryer_trad", name: "烘乾機燈", model: "cuco.plug.v3"),
            makePlug(id: "neg_bug_zapper_trad", name: "滅蟲燈", model: "cuco.plug.v3"),
            makePlug(id: "neg_warning_trad", name: "警示燈", model: "cuco.plug.v3"),
            makePlug(id: "neg_alarm_trad", name: "警報燈", model: "cuco.plug.v3"),
            makePlug(id: "neg_smart_plug_trad", name: "智能插頭燈", model: "cuco.plug.v3"),
            makePlug(id: "neg_adapter_trad", name: "轉接頭燈", model: "cuco.plug.v3"),
            makePlug(id: "neg_rolling_door_trad", name: "鐵捲門燈", model: "lumi.switch.b1nacn02"),
            makePlug(id: "neg_uvc_trad", name: "UVC燈", model: "cuco.plug.v3"),
            makePlug(id: "neg_button", name: "厨房灯", model: "lumi.switch.b1nacn02", switchEntityId: "button.kitchen_light"),
            makePlug(id: "neg_breaker", name: "厨房灯", model: "lumi.switch.b1nacn02", powerWritable: false),
            makePlug(id: "neg_oven", name: "厨房灯", model: "chunmi.oven.s1")
        ]

        for dev in negatives {
            #expect(IntentDeviceCategory(dev) == .plug, "\(dev.name) (\(dev.model)) should stay .plug")
            #expect(
                ModelActionPolicy.needsConfirmation(
                    DeviceIntent(targetId: dev.id, operation: .power(true)),
                    devices: [dev]
                ),
                "\(dev.name) (\(dev.model)) power(true) should require confirmation"
            )
        }
    }
}
