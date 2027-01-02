import Foundation
import Testing
@testable import MijiaCore

/// A state change rebuilds only the cards that read it. These tests hold that shortcut to what
/// building the whole home again gives, over generated homes and streams of changes.
@Suite("Home Assistant incremental synthesis")
struct HAIncrementalSynthesisTests {
    private static let seed: UInt64 = FuzzSupport.baseSeed ^ 0x1AC2_E3E7

    /// Entity shapes: domain, the states it takes, its attributes.
    private static let palette: [(domain: String, states: [String], attributes: [String: JSONValue])] = {
        let text = #"""
        [["light", ["on", "off"], {"brightness": 128, "supported_color_modes": ["brightness"], "effect_list": ["Reading"]}],
         ["switch", ["on", "off"], {}],
         ["switch", ["on", "off"], {"device_class": "outlet"}],
         ["climate", ["off", "cool", "heat"], {"hvac_modes": ["off", "cool", "heat"], "current_temperature": 26, "temperature": 25}],
         ["cover", ["open", "closed", "opening"], {"current_position": 100, "device_class": "curtain", "supported_features": 15}],
         ["cover", ["open", "closed"], {"device_class": "garage", "supported_features": 3}],
         ["fan", ["on", "off"], {"percentage": 50, "preset_modes": ["Auto", "Sleep"], "preset_mode": "Auto"}],
         ["humidifier", ["on", "off"], {"humidity": 50, "current_humidity": 41, "available_modes": ["Auto"]}],
         ["vacuum", ["docked", "cleaning", "returning"], {"battery_level": 80, "fan_speed_list": ["Quiet", "Turbo"]}],
         ["valve", ["open", "closed"], {"device_class": "water", "supported_features": 3}],
         ["water_heater", ["eco", "off"], {"temperature": 50, "current_temperature": 42, "operation_list": ["eco", "off"]}],
         ["lock", ["locked", "unlocked", "locking", "jammed"], {}],
         ["camera", ["idle", "streaming"], {}],
         ["media_player", ["playing", "paused", "off"], {"volume_level": 0, "media_title": "Song", "source_list": ["TV"]}],
         ["remote", ["on", "off"], {}],
         ["scene", ["2027-01-01T00:00:00+00:00"], {}],
         ["script", ["off", "on"], {}],
         ["button", ["unknown", "2027-01-01T00:00:00+00:00"], {}],
         ["sensor", ["21.5", "22", "n/a"], {"device_class": "temperature", "unit_of_measurement": "°C"}],
         ["sensor", ["40", "45"], {"device_class": "humidity", "unit_of_measurement": "%"}],
         ["sensor", ["80", "75"], {"device_class": "battery", "unit_of_measurement": "%"}],
         ["sensor", ["12.5", "300"], {"device_class": "power", "unit_of_measurement": "W"}],
         ["binary_sensor", ["on", "off"], {"device_class": "smoke"}],
         ["binary_sensor", ["on", "off"], {"device_class": "motion"}],
         ["binary_sensor", ["on", "off"], {"device_class": "door"}],
         ["select", ["Auto", "Manual"], {"options": ["Auto", "Manual"]}],
         ["number", ["40", "60"], {"min": 0, "max": 100, "step": 1}],
         ["event", ["2027-01-01T00:00:01.000+00:00", "2027-01-01T00:00:02.000+00:00"], {"device_class": "doorbell", "event_type": "ring"}],
         ["weather", ["sunny", "rainy"], {"temperature": 20}]]
        """#
        guard case .array(let rows)? = try? JSONValue.decode(from: Data(text.utf8)) else { return [] }
        return rows.compactMap { row in
            guard case .array(let fields) = row, fields.count == 3, let domain = fields[0].stringValue,
                  case .object(let attributes) = fields[2] else { return nil }
            return (domain, fields[1].stringArrayValue, attributes)
        }
    }()

    private static let names = ["灯", "灯", "客厅 主灯", "插座", "窗帘 左", "Sensor", ""]

    private static func row(_ domain: String, deviceClass: String? = nil) -> Int {
        palette.firstIndex { $0.domain == domain && (deviceClass == nil || $0.attributes["device_class"]?.stringValue == deviceClass) } ?? 0
    }

    /// A generated home and the changes it can go through.
    private struct World {
        var rng: SeededFuzzGenerator
        var areas: [HAAreaEntry] = []
        var devices: [HADeviceEntry] = []
        var entities: [HAEntityEntry] = []
        /// Every entity a change may name, with its row in `palette`.
        var shapes: [(id: String, row: Int)] = []
        /// What was last sent for each entity, so a change is a step from it.
        var attributes: [String: [String: JSONValue]] = [:]
        var changed: [String: (state: String, second: Int)] = [:]
        var clock = 0

        mutating func chance(_ oneIn: Int) -> Bool { rng.int(in: 1...oneIn) == 1 }
        mutating func pick<T>(_ items: [T]) -> T { items[rng.int(in: 0...(items.count - 1))] }

        init(seed: UInt64) {
            rng = SeededFuzzGenerator(seed: seed)
            let rooms = ["客厅", "卧室", "书房", "客厅"]
            areas = (0..<rng.int(in: 1...4)).map { HAAreaEntry(area_id: "a\($0)", name: rooms[$0]) }
            for number in 0..<rng.int(in: 3...8) {
                addDevice("d\(number)")
                for _ in 0..<rng.int(in: 1...5) { addEntity(device: "d\(number)") }
            }
            // One device with several covers, which becomes a card per cover. Which of its other
            // entities a cover takes along depends on their states.
            addDevice("tracks")
            for _ in 0..<rng.int(in: 2...3) { addEntity(device: "tracks", row: HAIncrementalSynthesisTests.row("cover")) }
            for _ in 0..<2 { addEntity(device: "tracks", row: HAIncrementalSynthesisTests.row("sensor", deviceClass: "battery")) }
            addEntity(device: "tracks")
            // A thermometer, whose reading comes and goes while the card stays where it is.
            addDevice("thermometer")
            addEntity(device: "thermometer", row: HAIncrementalSynthesisTests.row("sensor", deviceClass: "temperature"))
            // Entities outside every registered device: no device, an unregistered one, no registry row.
            for _ in 0..<rng.int(in: 2...5) { addEntity(device: chance(3) ? "ghost" : nil) }
            for _ in 0..<rng.int(in: 1...3) { addEntity(device: nil, registered: false) }
            if chance(10) {
                // A card id used twice: a device named like the entity that is a card of its own.
                addDevice("switch.twin")
                addEntity(device: "switch.twin")
                shapes.append(("switch.twin", HAIncrementalSynthesisTests.row("switch")))
            }
            if chance(8) { entities.append(entities[0]) }
            if chance(8) { devices.append(HADeviceEntry(id: devices[0].id, area_id: "a0", name: "重复")) }
        }

        mutating func addDevice(_ id: String) {
            devices.append(HADeviceEntry(
                id: id, area_id: chance(4) ? nil : "a\(rng.int(in: 0...4))", name: pick(HAIncrementalSynthesisTests.names),
                name_by_user: chance(6) ? "自定义" : nil, manufacturer: chance(2) ? "Xiaomi" : nil,
                model: pick([nil, nil, nil, "lumi.curtain.x", "hyperDLNA", "lumi.gateway.v3"]),
                disabled_by: chance(12) ? "user" : nil,
                identifiers: chance(2) ? [["xiaomi_home", "cn_\(1_000 + devices.count)"]] : nil,
                connections: chance(3) ? [["mac", "02:00:00:00:00:0\(devices.count % 10)"]] : nil
            ))
        }

        mutating func addEntity(device: String?, row: Int? = nil, registered: Bool = true) {
            let row = row ?? rng.int(in: 0...(HAIncrementalSynthesisTests.palette.count - 1))
            let id = "\(HAIncrementalSynthesisTests.palette[row].domain).e\(shapes.count)"
            shapes.append((id, row))
            guard registered else { return }
            entities.append(HAEntityEntry(
                entity_id: id, device_id: device, area_id: chance(4) ? "a\(rng.int(in: 0...3))" : nil,
                name: chance(4) ? pick(HAIncrementalSynthesisTests.names) : nil, original_name: chance(3) ? "原名" : nil,
                platform: chance(2) ? "xiaomi_home" : nil, entity_category: pick([nil, nil, nil, "config", "diagnostic"]),
                disabled_by: chance(14) ? "user" : nil, hidden_by: chance(14) ? "user" : nil,
                unique_id: chance(2) ? "uid-\(shapes.count)" : nil
            ))
        }

        /// The next state of one entity: usually the last one with a field or two changed. As Home
        /// Assistant does, it keeps the time of the last change while the state stays what it was.
        mutating func state(of shape: (id: String, row: Int)) -> (state: String, attributes: [String: JSONValue], second: Int) {
            let row = HAIncrementalSynthesisTests.palette[shape.row]
            var next = chance(6) ? row.attributes : attributes[shape.id] ?? row.attributes
            // In key order, so that the dictionary's order does not steer the generator.
            for key in next.keys.sorted() {
                if case .number = next[key], chance(3) { next[key] = .number(Double(rng.int(in: 0...100))) }
            }
            if chance(4) { next["friendly_name"] = .string(pick(HAIncrementalSynthesisTests.names)) }
            if chance(10) { next["device_class"] = nil }
            if chance(10) { next["unit_of_measurement"] = .string("°F") }
            attributes[shape.id] = next
            clock += 1
            let state = chance(7) ? pick(["unavailable", "unknown"]) : pick(row.states)
            if changed[shape.id]?.state != state { changed[shape.id] = (state, clock) }
            return (state, next, changed[shape.id]?.second ?? clock)
        }

        /// One entity of a full state list or of a `state_changed` event.
        mutating func fullState(of shape: (id: String, row: Int)) -> JSONValue {
            let next = state(of: shape)
            let hour: Int = next.second / 3_600
            let minute: Int = next.second / 60 % 60
            let changed = String(format: "2027-01-02T%02d:%02d:%02d+00:00", hour, minute, next.second % 60)
            return .object([
                "entity_id": .string(shape.id), "state": .string(next.state), "attributes": .object(next.attributes),
                "last_changed": .string(changed),
            ])
        }

        /// A `state_changed` event for one entity; now and then the entity goes away.
        mutating func stateChanged() -> [String: JSONValue] {
            let shape = pick(shapes)
            let newState: JSONValue = chance(9) ? .null : fullState(of: shape)
            return ["type": .string("event"), "event": .object([
                "event_type": .string("state_changed"),
                "data": .object(["entity_id": .string(shape.id), "new_state": newState]),
            ])]
        }

        /// A `subscribe_entities` event that adds, changes and removes a few entities.
        mutating func compressedStates() -> JSONValue {
            var added: [String: JSONValue] = [:]
            var changed: [String: JSONValue] = [:]
            var removed: [JSONValue] = []
            for _ in 0..<rng.int(in: 1...3) {
                let shape = pick(shapes)
                let next = state(of: shape)
                // From 2027-01-02T00:00:00Z, the day `fullState` writes out.
                let changedAt: Double = 1_798_848_000 + Double(next.second)
                let body: JSONValue = .object([
                    "s": .string(next.state), "a": .object(next.attributes),
                    "lc": .number(changedAt), "c": .string("context-\(clock)"),
                ])
                switch rng.int(in: 0...4) {
                case 0: added[shape.id] = body
                case 1: removed.append(.string(shape.id))
                default:
                    let dropped = pick(["friendly_name", "device_class", "brightness", "current_position"])
                    attributes[shape.id]?[dropped] = nil
                    changed[shape.id] = .object(["+": body, "-": .object(["a": .array([.string(dropped)])])])
                }
            }
            return .object(["a": .object(added), "c": .object(changed), "r": .array(removed)])
        }

        /// A full state list, with some entities missing.
        mutating func allStates() -> JSONValue {
            var states: [JSONValue] = []
            for shape in shapes where !chance(6) { states.append(fullState(of: shape)) }
            return .array(states)
        }

        /// Changes one registry row and returns the registry to send again.
        mutating func changedRegistry() throws -> [String: JSONValue] {
            if chance(2) {
                let position = rng.int(in: 0...(devices.count - 1))
                let old = devices[position]
                devices[position] = HADeviceEntry(
                    id: old.id, area_id: chance(2) ? old.area_id : "a0", name: pick(HAIncrementalSynthesisTests.names),
                    name_by_user: old.name_by_user, manufacturer: old.manufacturer, model: old.model,
                    disabled_by: chance(6) ? "user" : nil, identifiers: old.identifiers, connections: old.connections
                )
                return try HAIncrementalSynthesisTests.reply(2, devices)
            }
            let position = rng.int(in: 0...(entities.count - 1))
            let old = entities[position]
            entities[position] = HAEntityEntry(
                entity_id: old.entity_id, device_id: chance(4) ? "d0" : old.device_id, area_id: old.area_id,
                name: chance(2) ? old.name : pick(HAIncrementalSynthesisTests.names), original_name: old.original_name,
                platform: old.platform, entity_category: old.entity_category, disabled_by: old.disabled_by,
                hidden_by: chance(3) ? "user" : nil, unique_id: old.unique_id
            )
            return try HAIncrementalSynthesisTests.reply(3, entities)
        }
    }

    private static func reply(_ id: Int, _ result: JSONValue) -> [String: JSONValue] {
        ["type": .string("result"), "id": .number(Double(id)), "success": .bool(true), "result": result]
    }

    private static func reply(_ id: Int, _ rows: some Encodable) throws -> [String: JSONValue] {
        reply(id, try JSONValue.decode(from: JSONEncoder().encode(rows)))
    }

    /// The first way `home` differs from `expected`, for the failure message.
    private static func difference(_ home: SynthesizedHome?, _ expected: SynthesizedHome?) -> String? {
        guard home != expected else { return nil }
        guard let home, let expected else { return "synthesized=\(home != nil) expected=\(expected != nil)" }
        if home.devices.map(\.id) != expected.devices.map(\.id) {
            return "cards \(home.devices.map(\.id)) expected \(expected.devices.map(\.id))"
        }
        if let pair = zip(home.devices, expected.devices).first(where: { $0 != $1 }) { return "card \(pair.0) expected \(pair.1)" }
        if home.rooms != expected.rooms { return "rooms \(home.rooms) expected \(expected.rooms)" }
        if home.environmentReadings != expected.environmentReadings { return "readings" }
        if home.scenes != expected.scenes { return "scenes \(home.scenes) expected \(expected.scenes)" }
        if home.deviceFacets != expected.deviceFacets { return "drawer rows" }
        if home.deviceIdentities != expected.deviceIdentities { return "pairing evidence" }
        if home.devicePollCapturedEpochs != expected.devicePollCapturedEpochs { return "capture stamps" }
        return "another field"
    }

    @Test("A stream of state changes leaves the home that building it again from nothing gives")
    func matchesFullRebuild() throws {
        var replaced = 0
        var reassembled = 0
        var skipped = 0
        var kinds: Set<DeviceKindTag> = []
        var trackCards = 0
        var drawerRows = 0
        var readings = 0
        var scenes = 0
        let started = ContinuousClock.now
        for iteration in 0..<30 {
            var world = World(seed: FuzzSupport.iterationSeed(Self.seed, iteration))
            // `live` keeps what it built between changes. `rebuilt` is sent a registry before every
            // synthesis, which makes it start from nothing, as every synthesis used to.
            var live = HAHomeSnapshot()
            var rebuilt = HAHomeSnapshot()
            var failure: String?
            var last: SynthesizedHome?

            func compare(_ home: SynthesizedHome?, _ expected: SynthesizedHome?, _ step: String) {
                guard failure == nil else { return }
                if let difference = Self.difference(home, expected) {
                    failure = "\(step): \(difference)"
                    return
                }
                // A synthesis that has never seen an earlier one; it does not stamp captures.
                var scratch = DeviceSynthesizer.synthesize(
                    areas: world.areas, devices: world.devices, entities: world.entities, states: live.states
                )
                guard let home else {
                    // Nothing was synthesized, so nothing may have changed.
                    skipped += 1
                    scratch.devicePollCapturedEpochs = last?.devicePollCapturedEpochs ?? [:]
                    if let difference = Self.difference(last, scratch) { failure = "\(step) skipped a change: \(difference)" }
                    return
                }
                scratch.devicePollCapturedEpochs = home.devicePollCapturedEpochs
                if let difference = Self.difference(home, scratch) { failure = "\(step) against a fresh synthesis: \(difference)" }
                if let last, home != last {
                    if home.devices.map(\.id) == last.devices.map(\.id) { replaced += 1 } else { reassembled += 1 }
                }
                last = home
                kinds.formUnion(home.devices.map(\.kind.tag))
                trackCards += home.devices.count { $0.id.contains("#") }
                drawerRows += home.deviceFacets.count
                readings += home.environmentReadings.count
                scenes += home.scenes.count
            }
            let areas = try Self.reply(1, world.areas)
            /// What `rebuilt` gives when it synthesizes now.
            func rebuild() throws -> SynthesizedHome? { try rebuilt.receive(areas) }

            for registry in try [areas, Self.reply(2, world.devices), Self.reply(3, world.entities)] {
                #expect(try live.receive(registry) == nil && rebuilt.receive(registry) == nil)
            }
            let initial = Self.reply(4, world.allStates())
            compare(try live.receive(initial), try rebuilt.receive(initial), "initial states")

            for phase in 0..<2 {
                try L10n.$overrideLanguage.withValue(phase == 0 ? .zhHans : .en) {
                    // A lock card carries text, so a new language has to reach cards no state change touched.
                    compare(live.synthesizeCurrent(), try rebuild(), "phase=\(phase) language")
                    for step in 0..<25 where failure == nil {
                        let epoch = started.advanced(by: .milliseconds(world.clock))
                        let label = "phase=\(phase) step=\(step)"
                        switch world.rng.int(in: 0...19) {
                        case 0...9:
                            let event = world.stateChanged()
                            let expected = rebuilt.ingestStateChangedEvent(event) ? try rebuild() : nil
                            compare(try live.receive(event), expected, "\(label) state_changed")
                        case 10...13:
                            // Several changes, then one synthesis, as the coalescing window delivers them.
                            var needsSynthesis = false
                            for _ in 0..<world.rng.int(in: 2...4) {
                                let event = world.stateChanged()
                                let stamp = world.chance(3) ? nil : epoch
                                let needed = live.ingestStateChangedEvent(event, capturedEpoch: stamp)
                                if needed != rebuilt.ingestStateChangedEvent(event, capturedEpoch: stamp) {
                                    failure = "\(label) burst: needs synthesis=\(needed)"
                                }
                                needsSynthesis = needsSynthesis || needed
                            }
                            compare(needsSynthesis ? live.synthesizeCurrent() : nil, needsSynthesis ? try rebuild() : nil, "\(label) burst")
                        case 14...17:
                            let event = world.compressedStates()
                            let needed = try live.ingestCompressedStates(event, capturedEpoch: epoch)
                            if needed != (try rebuilt.ingestCompressedStates(event, capturedEpoch: epoch)) {
                                failure = "\(label) subscribe_entities: needs synthesis=\(needed)"
                            }
                            compare(needed ? live.synthesizeCurrent() : nil, needed ? try rebuild() : nil, "\(label) subscribe_entities")
                        case 18:
                            let refresh = Self.reply(9_000 + step, world.allStates())
                            compare(
                                try live.receive(refresh, isRefreshStatesResult: true, pollCapturedEpoch: epoch),
                                try rebuilt.receive(refresh, isRefreshStatesResult: true, pollCapturedEpoch: epoch),
                                "\(label) refresh"
                            )
                        default:
                            let registry = try world.changedRegistry()
                            compare(try live.receive(registry), try rebuilt.receive(registry), "\(label) registry")
                        }
                    }
                }
            }
            if let failure {
                Issue.record("seed=\(Self.seed) iteration=\(iteration) \(failure)")
                return
            }
        }
        // Each way a change can be handled has to come up often, over homes that have what makes it hard.
        #expect(replaced > 280)
        #expect(reassembled > 190)
        #expect(skipped > 270)
        #expect(kinds.count >= 9 && trackCards > 330 && drawerRows > 900 && readings > 800 && scenes > 1_000)
    }
}
