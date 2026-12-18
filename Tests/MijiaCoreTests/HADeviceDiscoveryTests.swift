import Foundation
import Testing
@testable import MijiaCore

struct HADeviceDiscoveryTests {
    @Test("A thermometer's auxiliary switch does not replace its environment readings")
    func thermometerWithAuxiliarySwitch() throws {
        let home = DeviceSynthesizer.synthesize(
            areas: [],
            devices: [HADeviceEntry(id: "thermometer", name: "Room thermometer", model: "generic.sensor")],
            entities: [
                HAEntityEntry(entity_id: "sensor.room_temperature", device_id: "thermometer"),
                HAEntityEntry(entity_id: "sensor.room_humidity", device_id: "thermometer"),
                HAEntityEntry(entity_id: "switch.status_led", device_id: "thermometer")
            ],
            states: [
                "sensor.room_temperature": HAEntityState(entityId: "sensor.room_temperature", state: "24", attributes: ["device_class": .string("temperature")]),
                "sensor.room_humidity": HAEntityState(entityId: "sensor.room_humidity", state: "55", attributes: ["device_class": .string("humidity")]),
                "switch.status_led": HAEntityState(entityId: "switch.status_led", state: "on")
            ]
        )
        let device = try #require(home.devices.first)
        #expect(device.id == "thermometer")
        if case .sensor(let sensor) = device.kind {
            #expect(sensor.temperature == 24)
            #expect(sensor.humidity == 55)
        } else {
            Issue.record("Thermometer was classified as a controllable outlet")
        }
        #expect(home.environmentReadings.first?.temperature == 24)
        #expect(home.environmentReadings.first?.humidity == 55)
    }

    @Test("User-renamed outlets are not excluded by auxiliary name substrings", arguments: ["switch.commuter_charger", "switch.indicator_lamp", "switch.child_locksmith"])
    func renamedOutlet(entityId: String) throws {
        let home = DeviceSynthesizer.synthesize(
            areas: [],
            devices: [HADeviceEntry(id: "outlet", name: "Outlet", model: "cuco.plug.v3")],
            entities: [HAEntityEntry(entity_id: entityId, device_id: "outlet")],
            states: [entityId: HAEntityState(entityId: entityId, state: "on", attributes: ["device_class": .string("outlet")])]
        )
        let device = try #require(home.devices.first)
        if case .plug(let plug) = device.kind {
            #expect(plug.switchEntityId == entityId)
            #expect(plug.isOn)
        } else {
            Issue.record("User-renamed outlet was not synthesized as an outlet")
        }
    }

    @Test("Explicit outlet metadata selects the load switch over status lights and board temperature")
    func outletWithAuxiliaryTelemetry() throws {
        let home = DeviceSynthesizer.synthesize(
            areas: [],
            devices: [HADeviceEntry(id: "outlet", name: "Outlet", model: "TS011F")],
            entities: [
                HAEntityEntry(entity_id: "switch.status_led", device_id: "outlet"),
                HAEntityEntry(entity_id: "switch.load", device_id: "outlet"),
                HAEntityEntry(entity_id: "sensor.board_temperature", device_id: "outlet")
            ],
            states: [
                "switch.status_led": HAEntityState(entityId: "switch.status_led", state: "on"),
                "switch.load": HAEntityState(entityId: "switch.load", state: "off", attributes: ["device_class": .string("outlet")]),
                "sensor.board_temperature": HAEntityState(entityId: "sensor.board_temperature", state: "35", attributes: ["device_class": .string("temperature")])
            ]
        )
        let device = try #require(home.devices.first)
        if case .plug(let plug) = device.kind {
            #expect(plug.switchEntityId == "switch.load")
            #expect(!plug.isOn)
        } else {
            Issue.record("Explicit outlet metadata was ignored")
        }
    }

    @Test("Home Assistant Wake on LAN button entities synthesize as standalone momentary action devices (#100)")
    func wakeOnLanButtonSynthesizedAsMomentaryDevice() throws {
        let home = DeviceSynthesizer.synthesize(
            areas: [HAAreaEntry(area_id: "study", name: "书房")],
            devices: [
                HADeviceEntry(id: "wol_pc", area_id: "study", name: "书房台式机", model: "Wake on LAN"),
                HADeviceEntry(id: "router", area_id: "study", name: "路由器", model: "OpenWrt"),
                HADeviceEntry(id: "disabled_wol", area_id: "study", name: "禁用台式机", model: "Wake on LAN", disabled_by: "user")
            ],
            entities: [
                HAEntityEntry(entity_id: "button.wake_on_lan_aa_bb_cc_dd_ee_ff", device_id: "wol_pc"),
                HAEntityEntry(entity_id: "button.router_reboot", device_id: "router", entity_category: "config"),
                HAEntityEntry(entity_id: "button.router_restart", device_id: "router"),
                HAEntityEntry(entity_id: "button.wake_on_lan_disabled", device_id: "disabled_wol")
            ],
            states: [
                // HA stateless button entities report "unknown" before their first press since startup
                "button.wake_on_lan_aa_bb_cc_dd_ee_ff": HAEntityState(
                    entityId: "button.wake_on_lan_aa_bb_cc_dd_ee_ff",
                    state: "unknown",
                    attributes: ["friendly_name": .string("书房台式机")]
                ),
                "button.router_reboot": HAEntityState(
                    entityId: "button.router_reboot",
                    state: "unknown",
                    attributes: ["device_class": .string("restart")]
                ),
                "button.router_restart": HAEntityState(
                    entityId: "button.router_restart",
                    state: "unknown"
                ),
                "button.wake_on_lan_disabled": HAEntityState(
                    entityId: "button.wake_on_lan_disabled",
                    state: "unknown",
                    attributes: ["friendly_name": .string("禁用台式机")]
                ),
                // Orphan YAML-configured Wake on LAN button without a device registry entry
                "button.wake_on_lan_nas": HAEntityState(
                    entityId: "button.wake_on_lan_nas",
                    state: "2026-10-31T10:00:00+00:00",
                    attributes: ["friendly_name": .string("唤醒 NAS")]
                )
            ]
        )

        #expect(home.devices.count == 2)
        let firstMatch = home.devices.first(where: { $0.id == "wol_pc" })
        let pc = try #require(firstMatch)
        #expect(pc.name == "书房台式机")
        #expect(pc.roomName == "书房")
        #expect(pc.isOnline)
        #expect(pc.sfSymbolName == "desktopcomputer")
        #expect(pc.statusSubtitle == "点击触发" || pc.statusSubtitle == "Tap to trigger")
        if case .plug(let spec) = pc.kind {
            #expect(spec.switchEntityId == "button.wake_on_lan_aa_bb_cc_dd_ee_ff")
            #expect(!spec.isOn)
        } else {
            Issue.record("Expected Wake on LAN button device to synthesize as .plug")
        }

        let secondMatch = home.devices.first(where: { $0.id == "button.wake_on_lan_nas" })
        let nas = try #require(secondMatch)
        #expect(nas.name == "唤醒 NAS")
        #expect(nas.isOnline)

        let mappedPress = HAWebSocketProvider.mapCommandToService(.pressButton(entityId: "button.wake_on_lan_aa_bb_cc_dd_ee_ff"))
        #expect(mappedPress.domain == "button")
        #expect(mappedPress.service == "press")

        let reply = IntentReply.describe(
            [DeviceIntent(targetId: pc.id, operation: .power(true))],
            devices: home.devices,
            scenes: []
        )
        #expect(reply == "已触发书房台式机" || reply == "Triggered 书房台式机")
    }

    @Test("Home Assistant locks show a reported state and stay unknown without one (#149)")
    func lockStatusRequiresALockEntity() throws {
        let batteryOnly = DeviceSynthesizer.synthesize(
            areas: [],
            devices: [HADeviceEntry(id: "front", name: "入户门锁", model: "xiaomi.lock.s2")],
            entities: [HAEntityEntry(entity_id: "sensor.front_battery", device_id: "front")],
            states: [
                "sensor.front_battery": HAEntityState(
                    entityId: "sensor.front_battery",
                    state: "80",
                    attributes: ["device_class": .string("battery")]
                )
            ]
        )
        let batteryDevice = try #require(batteryOnly.devices.first)
        guard case .sensor(let batterySensor) = batteryDevice.kind else {
            Issue.record("battery-only lock should stay a sensor")
            return
        }
        #expect(batterySensor.battery == 80)
        #expect(batterySensor.statusText == "锁状态未知")
        #expect(batteryDevice.isOnline)

        let locked = DeviceSynthesizer.synthesize(
            areas: [],
            devices: [HADeviceEntry(id: "front", name: "入户门锁", model: "Aqara Lock")],
            entities: [
                HAEntityEntry(entity_id: "lock.front", device_id: "front"),
                HAEntityEntry(entity_id: "sensor.front_battery", device_id: "front")
            ],
            states: [
                "lock.front": HAEntityState(entityId: "lock.front", state: "locked"),
                "sensor.front_battery": HAEntityState(
                    entityId: "sensor.front_battery",
                    state: "64",
                    attributes: ["device_class": .string("battery")]
                )
            ]
        )
        let lockedDevice = try #require(locked.devices.first)
        guard case .sensor(let lockedSensor) = lockedDevice.kind else {
            Issue.record("lock entity should synthesize as a sensor")
            return
        }
        #expect(lockedSensor.statusText == "已上锁")
        #expect(lockedSensor.battery == 64)

        let unavailable = DeviceSynthesizer.synthesize(
            areas: [],
            devices: [HADeviceEntry(id: "front", name: "入户门锁", model: "xiaomi.lock.s2")],
            entities: [HAEntityEntry(entity_id: "lock.front", device_id: "front")],
            states: ["lock.front": HAEntityState(entityId: "lock.front", state: "unavailable")]
        )
        let stale = try #require(unavailable.devices.first)
        guard case .sensor(let staleSensor) = stale.kind else {
            Issue.record("unavailable lock should stay a sensor")
            return
        }
        #expect(staleSensor.statusText == "锁状态未知")
        #expect(!stale.isOnline)

        let clock = DeviceSynthesizer.synthesize(
            areas: [],
            devices: [HADeviceEntry(id: "desk", name: "闹钟", model: "xiaomi.clock.watch")],
            entities: [HAEntityEntry(entity_id: "sensor.clock_battery", device_id: "desk")],
            states: ["sensor.clock_battery": HAEntityState(entityId: "sensor.clock_battery", state: "90")]
        )
        #expect(clock.devices.isEmpty)
    }

    @Test("A lock with a companion switch stays a lock, not an outlet")
    func lockBeatsCompanionSwitch() throws {
        let withModel = DeviceSynthesizer.synthesize(
            areas: [],
            devices: [HADeviceEntry(id: "front", name: "入户门锁", model: "lumi.lock.acn02")],
            entities: [
                HAEntityEntry(entity_id: "lock.front", device_id: "front"),
                HAEntityEntry(entity_id: "switch.front_door_relay", device_id: "front"),
                HAEntityEntry(entity_id: "sensor.front_battery", device_id: "front")
            ],
            states: [
                "lock.front": HAEntityState(entityId: "lock.front", state: "locked"),
                "switch.front_door_relay": HAEntityState(entityId: "switch.front_door_relay", state: "on"),
                "sensor.front_battery": HAEntityState(
                    entityId: "sensor.front_battery",
                    state: "64",
                    attributes: ["device_class": .string("battery")]
                )
            ]
        )
        let modeled = try #require(withModel.devices.first)
        guard case .sensor(let modeledSensor) = modeled.kind else {
            Issue.record("lock with a companion switch was synthesized as an outlet")
            return
        }
        #expect(modeledSensor.statusText == "已上锁")
        #expect(modeledSensor.battery == 64)

        let byEntity = DeviceSynthesizer.synthesize(
            areas: [],
            devices: [HADeviceEntry(id: "side", name: "侧门", model: "vendor.door.v1")],
            entities: [
                HAEntityEntry(entity_id: "lock.side", device_id: "side"),
                HAEntityEntry(entity_id: "switch.side_power", device_id: "side")
            ],
            states: [
                "lock.side": HAEntityState(entityId: "lock.side", state: "unlocked"),
                "switch.side_power": HAEntityState(entityId: "switch.side_power", state: "on")
            ]
        )
        let entityOnly = try #require(byEntity.devices.first)
        guard case .sensor(let entitySensor) = entityOnly.kind else {
            Issue.record("lock entity was hidden by a companion switch")
            return
        }
        #expect(entitySensor.statusText == "已开锁")
    }

    // MARK: - Xiaomi plug primary switch mapping (#705)

    private static let cucoV3SwitchInfo: [String: (original: String, key: String, suffix: String)] = [
        "switch.cuco_v3_abcd_switch": ("开关", "switch", "开关"),
        "switch.cuco_v3_abcd_physical_control_locked": ("Physical Control Locked", "physical_control_locked", "物理控制锁"),
        "switch.cuco_v3_abcd_indicator_light": ("Indicator Light", "indicator_light", "指示灯"),
        "switch.cuco_v3_abcd_on": ("充电保护 开关", "charging_protection.on", "充电保护 开关"),
        "switch.cuco_v3_abcd_status": ("状态，true：启用中；false：未启用", "cycle.status", "状态，true：启用中；false：未启用"),
        "switch.cuco_v3_abcd_on_2": ("快捷倒计时关闭 倒计时关闭 开关", "quick_countdown.on", "快捷倒计时关闭 倒计时关闭 开关"),
        "switch.cuco_v3_abcd_on_3": ("最大功率限制 开关", "max_power_limit.on", "最大功率限制 开关"),
        "switch.cuco_v3_abcd_on_4": ("过度用电提醒 开关", "over_use_ele_alert.on", "过度用电提醒 开关"),
    ]

    private static let cucoV3DefaultOrder = [
        "switch.cuco_v3_abcd_switch", "switch.cuco_v3_abcd_physical_control_locked",
        "switch.cuco_v3_abcd_indicator_light", "switch.cuco_v3_abcd_on", "switch.cuco_v3_abcd_status",
        "switch.cuco_v3_abcd_on_2", "switch.cuco_v3_abcd_on_3", "switch.cuco_v3_abcd_on_4",
    ]

    private static func cucoV3Home(
        order: [String], includeMetadata: Bool = true, deviceName: String = "电热蚊香液",
        model: String = "cuco.plug.v3"
    ) -> SynthesizedHome {
        let entities = order.map { id -> HAEntityEntry in
            let info = includeMetadata ? cucoV3SwitchInfo[id] : nil
            return HAEntityEntry(entity_id: id, device_id: "cuco-plugin", original_name: info?.original, translation_key: info?.key)
        }
        var states: [String: HAEntityState] = [:]
        for id in order {
            var attributes: [String: JSONValue] = [:]
            if includeMetadata, let info = cucoV3SwitchInfo[id] {
                attributes["friendly_name"] = .string("\(deviceName) \(info.suffix)")
            }
            states[id] = HAEntityState(entityId: id, state: id == "switch.cuco_v3_abcd_switch" ? "on" : "off", attributes: attributes)
        }
        return DeviceSynthesizer.synthesize(
            areas: [], devices: [HADeviceEntry(id: "cuco-plugin", name: deviceName, model: model)],
            entities: entities, states: states
        )
    }

    private static func plugSpec(_ home: SynthesizedHome) -> PlugSpec? {
        guard let device = home.devices.first, case .plug(let plug) = device.kind else { return nil }
        return plug
    }

    @Test("Xiaomi Miot plug v3 maps only the main switch and keeps quick countdown in 更多设置 (#705)")
    func cucoPlugV3MiomPrimarySwitch() throws {
        let home = Self.cucoV3Home(order: Self.cucoV3DefaultOrder)
        let device = try #require(home.devices.first)
        let plug = try #require(Self.plugSpec(home))
        #expect(plug.switchEntityId == "switch.cuco_v3_abcd_switch")
        #expect(plug.isOn)
        #expect(plug.childLockEntityId == "switch.cuco_v3_abcd_physical_control_locked")
        #expect(!plug.isChildLocked)
        let facetIds = home.deviceFacets[device.id]?.map(\.id) ?? []
        #expect(facetIds.contains("switch.cuco_v3_abcd_on_2"))
        #expect(!facetIds.contains("switch.cuco_v3_abcd_switch"))
        #expect(!facetIds.contains("switch.cuco_v3_abcd_physical_control_locked"))
    }

    @Test("Reordered or metadata-free Xiaomi Miot plug v3 switches still pick the main switch (#705)")
    func cucoPlugV3OrderIndependent() throws {
        let shuffledOrder = [
            "switch.cuco_v3_abcd_on_2", "switch.cuco_v3_abcd_on_3", "switch.cuco_v3_abcd_on_4",
            "switch.cuco_v3_abcd_on", "switch.cuco_v3_abcd_status",
            "switch.cuco_v3_abcd_physical_control_locked", "switch.cuco_v3_abcd_indicator_light",
            "switch.cuco_v3_abcd_switch",
        ]
        for includeMetadata in [true, false] {
            let home = Self.cucoV3Home(order: shuffledOrder, includeMetadata: includeMetadata)
            let device = try #require(home.devices.first)
            let plug = try #require(Self.plugSpec(home))
            #expect(plug.switchEntityId == "switch.cuco_v3_abcd_switch")
            #expect(plug.isOn)
            #expect(plug.childLockEntityId == "switch.cuco_v3_abcd_physical_control_locked")
            let facetIds = home.deviceFacets[device.id]?.map(\.id) ?? []
            #expect(facetIds.contains("switch.cuco_v3_abcd_on_2"))
        }
    }

    @Test("xiaomi_home on_p_<siid>_<piid> switches rank the main siid 2 property first (#705)")
    func xiaomiHomeOnPSwitchRanking() throws {
        let orders = [
            ["switch.cuco_v3_abcd_on_p_8_1", "switch.cuco_v3_abcd_on_p_4_1", "switch.cuco_v3_abcd_on_p_13_1", "switch.cuco_v3_abcd_on_p_2_1"],
            ["switch.cuco_v3_abcd_on_p_4_1", "switch.cuco_v3_abcd_on_p_2_1", "switch.cuco_v3_abcd_on_p_13_1", "switch.cuco_v3_abcd_on_p_8_1"],
        ]
        for order in orders {
            let home = DeviceSynthesizer.synthesize(
                areas: [],
                devices: [HADeviceEntry(id: "cuco-plugin", name: "电热蚊香液", model: "cuco.plug.v3")],
                entities: order.map { HAEntityEntry(entity_id: $0, device_id: "cuco-plugin") },
                states: Dictionary(uniqueKeysWithValues: order.map { id in
                    (id, HAEntityState(entityId: id, state: id == "switch.cuco_v3_abcd_on_p_2_1" ? "on" : "off"))
                })
            )
            let plug = try #require(Self.plugSpec(home))
            #expect(plug.switchEntityId == "switch.cuco_v3_abcd_on_p_2_1")
            #expect(plug.isOn)
        }

        let explicitMain = DeviceSynthesizer.synthesize(
            areas: [],
            devices: [HADeviceEntry(id: "cuco-plugin", name: "电热蚊香液", model: "cuco.plug.v3")],
            entities: [
                HAEntityEntry(entity_id: "switch.cuco_v3_abcd_on_p_8_1", device_id: "cuco-plugin"),
                HAEntityEntry(entity_id: "switch.cuco_v3_abcd_switch", device_id: "cuco-plugin"),
            ],
            states: [
                "switch.cuco_v3_abcd_on_p_8_1": HAEntityState(entityId: "switch.cuco_v3_abcd_on_p_8_1", state: "on"),
                "switch.cuco_v3_abcd_switch": HAEntityState(entityId: "switch.cuco_v3_abcd_switch", state: "off"),
            ]
        )
        let explicitPlug = try #require(Self.plugSpec(explicitMain))
        #expect(explicitPlug.switchEntityId == "switch.cuco_v3_abcd_switch")
        #expect(!explicitPlug.isOn)
    }

    @Test("Renamed plug entities pick the main switch from original_name or stripped friendly_name (#705)")
    func renamedPlugUsesSubLabels() throws {
        let deviceName = "电热蚊香液"
        for useOriginalName in [true, false] {
            let mainId = "switch.kai_guan"
            let auxId = "switch.kai_guan_2"
            let entities = [auxId, mainId].map { id -> HAEntityEntry in
                HAEntityEntry(
                    entity_id: id,
                    device_id: "cuco-plugin",
                    original_name: useOriginalName
                        ? (id == mainId ? "开关" : "快捷倒计时关闭 倒计时关闭 开关")
                        : nil,
                    translation_key: "on"
                )
            }
            var states: [String: HAEntityState] = [
                auxId: HAEntityState(entityId: auxId, state: "off"),
                mainId: HAEntityState(entityId: mainId, state: "on"),
            ]
            if !useOriginalName {
                states[auxId]?.attributes["friendly_name"] = .string(
                    "\(deviceName) 快捷倒计时关闭 倒计时关闭 开关"
                )
                states[mainId]?.attributes["friendly_name"] = .string("\(deviceName) 开关")
            }
            let home = DeviceSynthesizer.synthesize(
                areas: [],
                devices: [HADeviceEntry(id: "cuco-plugin", name: deviceName, model: "cuco.plug.v3")],
                entities: entities,
                states: states
            )
            let device = try #require(home.devices.first)
            let plug = try #require(Self.plugSpec(home))
            #expect(plug.switchEntityId == mainId)
            #expect(plug.isOn)
            let facetIds = home.deviceFacets[device.id]?.map(\.id) ?? []
            #expect(facetIds.contains(auxId))
        }
    }

    @Test("User-named single-switch plugs are not falsely excluded as auxiliary (#705)")
    func userNamedSingleSwitchPlug() throws {
        for deviceName in ["充电器插座", "倒计时插座"] {
            let entityId = "switch.charger_plug"
            let home = DeviceSynthesizer.synthesize(
                areas: [],
                devices: [HADeviceEntry(id: "charger-plug", name: deviceName, model: "cuco.plug.v3")],
                entities: [HAEntityEntry(entity_id: entityId, device_id: "charger-plug")],
                states: [
                    entityId: HAEntityState(
                        entityId: entityId,
                        state: "on",
                        attributes: ["friendly_name": .string("\(deviceName) 开关")]
                    )
                ]
            )
            let plug = try #require(Self.plugSpec(home))
            #expect(plug.switchEntityId == entityId)
            #expect(plug.isOn)
        }
    }

    @Test("Explicit device_class outlet wins over auxiliary-looking entity ids and other switches (#705)")
    func explicitOutletClassWins() throws {
        let home = DeviceSynthesizer.synthesize(
            areas: [],
            devices: [HADeviceEntry(id: "outlet", name: "书房插座", model: "cuco.plug.v3")],
            entities: [
                HAEntityEntry(entity_id: "switch.cuco_v3_abcd_switch", device_id: "outlet"),
                HAEntityEntry(entity_id: "switch.indicator_lamp", device_id: "outlet"),
            ],
            states: [
                "switch.cuco_v3_abcd_switch": HAEntityState(entityId: "switch.cuco_v3_abcd_switch", state: "on"),
                "switch.indicator_lamp": HAEntityState(
                    entityId: "switch.indicator_lamp",
                    state: "off",
                    attributes: ["device_class": .string("outlet")]
                ),
            ]
        )
        let plug = try #require(Self.plugSpec(home))
        #expect(plug.switchEntityId == "switch.indicator_lamp")
        #expect(!plug.isOn)
    }

    @Test("Child lock matches plural/singular physical-control-lock and child_lock translation keys (#705)")
    func childLockMatchesTranslationKeys() throws {
        for (translationKey, entityId) in [
            ("physical_controls_locked", "switch.plug_flag"),
            ("physical_control_locked", "switch.plug_flag"),
            ("child_lock", "switch.plug_lock"),
        ] {
            let home = DeviceSynthesizer.synthesize(
                areas: [],
                devices: [HADeviceEntry(id: "plug", name: "书房插座", model: "cuco.plug.v3")],
                entities: [
                    HAEntityEntry(entity_id: "switch.plug_switch", device_id: "plug"),
                    HAEntityEntry(
                        entity_id: entityId,
                        device_id: "plug",
                        translation_key: translationKey
                    ),
                ],
                states: [
                    "switch.plug_switch": HAEntityState(
                        entityId: "switch.plug_switch", state: "on",
                        attributes: ["device_class": .string("outlet")]
                    ),
                    entityId: HAEntityState(entityId: entityId, state: "on"),
                ]
            )
            let plug = try #require(Self.plugSpec(home))
            #expect(plug.switchEntityId == "switch.plug_switch")
            #expect(plug.childLockEntityId == entityId)
            #expect(plug.isChildLocked)
        }
    }

    @Test("Device-name protection applies to original_name and room-prefixed names (#705)")
    func deviceNameProtectionOnOriginalName() throws {
        let englishHome = DeviceSynthesizer.synthesize(
            areas: [],
            devices: [HADeviceEntry(id: "countdown-plug", name: "Countdown Plug", model: "cuco.plug.v3")],
            entities: [
                HAEntityEntry(
                    entity_id: "switch.bedroom_relay",
                    device_id: "countdown-plug",
                    original_name: "Countdown Plug"
                ),
            ],
            states: [
                "switch.bedroom_relay": HAEntityState(
                    entityId: "switch.bedroom_relay",
                    state: "on",
                    attributes: ["friendly_name": .string("Countdown Plug")]
                ),
            ]
        )
        let englishPlug = try #require(Self.plugSpec(englishHome))
        #expect(englishPlug.switchEntityId == "switch.bedroom_relay")
        #expect(englishPlug.isOn)

        let roomPrefixedHome = DeviceSynthesizer.synthesize(
            areas: [HAAreaEntry(area_id: "bedroom", name: "卧室")],
            devices: [HADeviceEntry(id: "room-plug", area_id: "bedroom", name: "卧室 倒计时插座", model: "cuco.plug.v3")],
            entities: [
                HAEntityEntry(
                    entity_id: "switch.room_relay",
                    device_id: "room-plug",
                    original_name: "卧室 倒计时插座 开关"
                ),
            ],
            states: [
                "switch.room_relay": HAEntityState(
                    entityId: "switch.room_relay",
                    state: "on",
                    attributes: ["friendly_name": .string("卧室 倒计时插座 开关")]
                ),
            ]
        )
        let roomPlug = try #require(Self.plugSpec(roomPrefixedHome))
        #expect(roomPlug.switchEntityId == "switch.room_relay")
    }

    @Test("Plug with disabled switch falls back to active temperature sensor and ignores stateless switches (#705)")
    func plugSensorFallbackAndStatelessSwitchGuard() throws {
        let fallbackHome = DeviceSynthesizer.synthesize(
            areas: [],
            devices: [HADeviceEntry(id: "plug-temp", name: "书房插座", model: "cuco.plug.v3")],
            entities: [
                HAEntityEntry(entity_id: "switch.cuco_v3_abcd_switch", device_id: "plug-temp", disabled_by: "user"),
                HAEntityEntry(entity_id: "sensor.cuco_v3_abcd_temperature", device_id: "plug-temp"),
            ],
            states: [
                "sensor.cuco_v3_abcd_temperature": HAEntityState(
                    entityId: "sensor.cuco_v3_abcd_temperature",
                    state: "29.5",
                    attributes: ["device_class": .string("temperature")]
                ),
            ]
        )
        let sensorDevice = try #require(fallbackHome.devices.first)
        guard case .sensor(let sensor) = sensorDevice.kind else {
            Issue.record("Expected sensor fallback, got \(sensorDevice.kind)")
            return
        }
        #expect(sensor.temperature == 29.5)

        let statelessHome = DeviceSynthesizer.synthesize(
            areas: [],
            devices: [HADeviceEntry(id: "plug-live", name: "书房插座", model: "cuco.plug.v3")],
            entities: [
                HAEntityEntry(entity_id: "switch.cuco_v3_abcd_switch", device_id: "plug-live"),
                HAEntityEntry(entity_id: "switch.cuco_v3_abcd_main", device_id: "plug-live"),
                HAEntityEntry(entity_id: "switch.cuco_v3_abcd_child_lock", device_id: "plug-live"),
                HAEntityEntry(entity_id: "switch.cuco_v3_abcd_physical_control_locked", device_id: "plug-live"),
            ],
            states: [
                "switch.cuco_v3_abcd_main": HAEntityState(entityId: "switch.cuco_v3_abcd_main", state: "on"),
                "switch.cuco_v3_abcd_physical_control_locked": HAEntityState(
                    entityId: "switch.cuco_v3_abcd_physical_control_locked", state: "on"
                ),
            ]
        )
        let livePlug = try #require(Self.plugSpec(statelessHome))
        #expect(livePlug.switchEntityId == "switch.cuco_v3_abcd_main")
        #expect(livePlug.childLockEntityId == "switch.cuco_v3_abcd_physical_control_locked")
        #expect(livePlug.isChildLocked)
    }

    @Test("Tier-1 on_p_<siid>_<piid> ties still pick the lowest siid (#705)")
    func tierOneOnPTieBreaksBySiid() throws {
        let home = DeviceSynthesizer.synthesize(
            areas: [],
            devices: [HADeviceEntry(id: "cuco-tie", name: "电热蚊香液", model: "cuco.plug.v3")],
            entities: [
                HAEntityEntry(entity_id: "switch.cuco_v3_abcd_on_p_8_1", device_id: "cuco-tie", original_name: "开关"),
                HAEntityEntry(entity_id: "switch.cuco_v3_abcd_on_p_2_1", device_id: "cuco-tie", original_name: "开关"),
            ],
            states: [
                "switch.cuco_v3_abcd_on_p_8_1": HAEntityState(entityId: "switch.cuco_v3_abcd_on_p_8_1", state: "off"),
                "switch.cuco_v3_abcd_on_p_2_1": HAEntityState(entityId: "switch.cuco_v3_abcd_on_p_2_1", state: "on"),
            ]
        )
        let plug = try #require(Self.plugSpec(home))
        #expect(plug.switchEntityId == "switch.cuco_v3_abcd_on_p_2_1")
        #expect(plug.isOn)
    }

    @Test("Device-name tokens in primary switch entity_id are protected and comparator stays transitive (#705)")
    func entityIdDeviceNameProtectionAndTransitiveOrdering() throws {
        let countdownPlugHome = DeviceSynthesizer.synthesize(
            areas: [],
            devices: [HADeviceEntry(id: "cd-plug", name: "Countdown Plug", model: "cuco.plug.v3")],
            entities: [
                HAEntityEntry(entity_id: "switch.countdown_plug_quick_countdown", device_id: "cd-plug"),
                HAEntityEntry(
                    entity_id: "switch.countdown_plug",
                    device_id: "cd-plug",
                    original_name: "Switch",
                    translation_key: "switch"
                ),
            ],
            states: [
                "switch.countdown_plug_quick_countdown": HAEntityState(
                    entityId: "switch.countdown_plug_quick_countdown", state: "off"
                ),
                "switch.countdown_plug": HAEntityState(entityId: "switch.countdown_plug", state: "on"),
            ]
        )
        let countdownPlug = try #require(Self.plugSpec(countdownPlugHome))
        #expect(countdownPlug.switchEntityId == "switch.countdown_plug")
        #expect(countdownPlug.isOn)

        let permutations = [
            ["switch.plug_on_p_8_1", "switch.plug_switch", "switch.plug_on_p_2_1"],
            ["switch.plug_on_p_8_1", "switch.plug_on_p_2_1", "switch.plug_switch"],
            ["switch.plug_switch", "switch.plug_on_p_8_1", "switch.plug_on_p_2_1"],
            ["switch.plug_on_p_2_1", "switch.plug_on_p_8_1", "switch.plug_switch"],
        ]
        for order in permutations {
            let home = DeviceSynthesizer.synthesize(
                areas: [],
                devices: [HADeviceEntry(id: "perm-plug", name: "插座", model: "cuco.plug.v3")],
                entities: order.map { HAEntityEntry(entity_id: $0, device_id: "perm-plug", original_name: "开关") },
                states: Dictionary(uniqueKeysWithValues: order.map { id in
                    (id, HAEntityState(entityId: id, state: id == "switch.plug_switch" ? "on" : "off"))
                })
            )
            let plug = try #require(Self.plugSpec(home))
            #expect(plug.switchEntityId == "switch.plug_switch")
            #expect(plug.isOn)
        }
    }
}
