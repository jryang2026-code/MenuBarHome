import Foundation
import Testing
@testable import MijiaCore

/// A merge that keeps the last layout has to give what a merge from nothing gives. These tests hold
/// that over generated pairs of homes and streams of changes to them.
@Suite("Device merge layout reuse")
struct DeviceMergeLayoutTests {
    private static let seed: UInt64 = FuzzSupport.baseSeed ^ 0x3E26_1A70
    private static let roomNames = ["客厅", "卧室", "Living Room", "living room", "", "默认房间"]
    private static let names = ["吸顶灯", "台灯", "温湿度计", "Desk Lamp", " "]
    private static let models = ["yeelink.light.lamp1", "lumi.sensor_ht", ""]
    private static let clockBase = ContinuousClock.now

    /// Both sources and what a provider carries from one merge to the next.
    private struct World {
        var ha = SynthesizedHome(rooms: [], devices: [])
        var mi = SynthesizedHome(rooms: [], devices: [])
        var hasHA = true
        var hasMi = true
        var haConnected = true
        var miConnected = true
        var canonical = CanonicalDeviceRegistry()
        var rooms = RoomIdentityRegistry()
        var known: Set<String> = []
        var pinned: [String: HomeBackend] = [:]
        var now = Date(timeIntervalSince1970: 1_800_000_000)
        var things = 0
        /// The device the last change was to, when it changed only what that device shows.
        var touched: (backend: HomeBackend, id: String)?
        /// The devices whose card the other source filled in the last merge.
        var losers: [HomeBackend: [String]] = [:]

        func merged(reusing memo: inout DeviceDeduplicator.Memo?) -> DeviceMergeResult {
            DeviceDeduplicator.merge(
                homeAssistant: hasHA ? ha : nil, xiaomiCloud: hasMi ? mi : nil,
                haConnected: haConnected, miConnected: miConnected,
                canonical: canonical, rooms: rooms, knownPreferenceIDs: known, pinnedBackends: pinned,
                registryNow: now, reusing: &memo
            )
        }

        func mergedFromNothing() -> DeviceMergeResult {
            var none: DeviceDeduplicator.Memo?
            return merged(reusing: &none)
        }

        /// Hands the registries a merge wrote to the next one, as a provider does.
        mutating func keepRegistries(of result: DeviceMergeResult) {
            canonical = result.canonical
            rooms = result.rooms
        }
    }

    /// One Home Assistant device and Mi's devices of the same hardware, merged until the registries
    /// a merge writes are the ones it was given.
    private static func settled(
        ha: DeviceKind, mi: [(id: String, kind: DeviceKind)], haKnowsDid: Bool = true
    ) -> (world: World, memo: DeviceDeduplicator.Memo?) {
        var world = World()
        func device(_ id: String, _ kind: DeviceKind) -> SmartDevice {
            SmartDevice(id: id, name: "设备", roomId: "living", roomName: "客厅", model: "model", isOnline: true, kind: kind)
        }
        func identity(_ kind: DeviceKind, knowsDid: Bool) -> DeviceSourceIdentity {
            DeviceSourceIdentity(
                dids: knowsDid ? ["d1"] : [], macAddresses: ["AA:BB:CC:00:00:01"], model: "model", name: "设备", roomName: "客厅",
                kindTag: kind.tag
            )
        }
        world.ha.devices = [device("ha1", ha)]
        world.ha.deviceIdentities["ha1"] = identity(ha, knowsDid: haKnowsDid)
        for (id, kind) in mi {
            world.mi.devices.append(device(id, kind))
            world.mi.deviceIdentities[id] = identity(kind, knowsDid: true)
        }
        var memo: DeviceDeduplicator.Memo?
        for _ in 0..<2 { world.keepRegistries(of: world.merged(reusing: &memo)) }
        return (world, memo)
    }

    /// The source that fills each card, from a merge that is also held to a merge from nothing.
    private static func cardSources(_ world: World, _ memo: inout DeviceDeduplicator.Memo?) -> [HomeBackend] {
        let result = world.merged(reusing: &memo)
        #expect(result == world.mergedFromNothing())
        return result.home.devices.compactMap { result.routes[$0.id]?.backend }
    }

    @Test("A new reading reaches its paired card without the home being laid out again")
    func aReadingRefillsItsCard() {
        let sensor = DeviceKind.sensor(SensorSpec(temperature: 21, humidity: 40))
        var (world, memo) = Self.settled(ha: sensor, mi: [("d1", sensor)])

        world.ha.devices[0].kind = .sensor(SensorSpec(temperature: 23.5, humidity: 40))
        let refilled = world.merged(reusing: &memo)
        #expect(memo?.refills == 1)
        #expect(refilled.home.environmentReadings.map(\.temperature) == [23.5])
        #expect(refilled == world.mergedFromNothing())

        world.ha.devices[0].name = "阳台温湿度计"
        let renamed = world.merged(reusing: &memo)
        #expect(memo?.refills == 0)
        #expect(renamed.home.devices.map(\.name) == ["阳台温湿度计"])
    }

    @Test("HA change provenance rejects stale and externally modified snapshots")
    func haChangeProvenance() {
        var world = World()
        world.ha.devices = [
            SmartDevice(
                id: "ha1", name: "设备", roomId: "living", roomName: "客厅", model: "model",
                isOnline: true, kind: .sensor(SensorSpec(temperature: 21))
            )
        ]
        let firstCapture = ContinuousClock.now
        world.ha.devicePollCapturedEpochs["ha1"] = firstCapture
        world.ha.haRevision = HARevision(after: nil, deviceBuffer: world.ha.haDeviceBufferIdentity)

        var memo: DeviceDeduplicator.Memo?
        _ = world.merged(reusing: &memo)
        let initialRevision = world.ha.haRevision

        world.ha.devices[0].kind = .sensor(SensorSpec(temperature: 22))
        let secondCapture = firstCapture.advanced(by: .milliseconds(1))
        world.ha.devicePollCapturedEpochs["ha1"] = secondCapture
        world.ha.haRevision = HARevision(
            after: initialRevision,
            changes: .init(devices: [0], captures: [0]),
            deviceBuffer: world.ha.haDeviceBufferIdentity
        )
        let refilled = world.merged(reusing: &memo)
        #expect(memo?.refills == 1)
        #expect(refilled == world.mergedFromNothing())
        #expect(refilled.home.devicePollCapturedEpochs["ha1"] == secondCapture)

        var edited = world.ha
        edited.devices[0].name = "外部改写"
        world.ha = edited
        let rebuilt = world.merged(reusing: &memo)
        #expect(memo?.refills == 0)
        #expect(rebuilt == world.mergedFromNothing())
    }

    @Test("What a device is lays the home out again, even with as many features as before")
    func theLayoutFollowsWhatADeviceIs() {
        // Mi's water heater card wins over Home Assistant's climate card, and loses to its sensor card.
        let climate = DeviceKind.climate(ClimateSpec(
            entityId: "climate.heater", isOn: false, hvacMode: "off", availableModes: [], targetTemperature: 40,
            powerWritable: false, temperatureWritable: false
        ))
        var (world, memo) = Self.settled(ha: climate, mi: [("d1", .appliance(ApplianceSpec(entityId: "water_heater.d1")))])
        #expect(Self.cardSources(world, &memo) == [.xiaomiCloud])
        world.ha.devices[0].kind = .sensor(SensorSpec())
        #expect(Self.cardSources(world, &memo) == [.homeAssistant])

        // Two Mi curtain tracks on one MAC stand for the Home Assistant cover. One track alone does not.
        let track = { (subtype: CoverSubtype) in DeviceKind.cover(CoverSpec(entityId: "cover.curtain", subtype: subtype)) }
        (world, memo) = Self.settled(ha: track(.curtain), mi: [("d1.left", track(.curtain)), ("d1.right", track(.curtain))], haKnowsDid: false)
        #expect(Self.cardSources(world, &memo) == [.xiaomiCloud, .xiaomiCloud])
        world.mi.devices[0].kind = track(.garageDoor)
        #expect(Self.cardSources(world, &memo).filter { $0 == .homeAssistant }.count == 1)

        // Mi's camera brings more features, and Home Assistant's wins once it has live view.
        let camera = { (stream: String?, motion: String?, nightShots: [String]) in
            DeviceKind.camera(CameraSpec(
                entityId: "camera.door", isOn: true, availableNightShots: nightShots, motionDetectionEntityId: motion,
                streamEntityId: stream
            ))
        }
        (world, memo) = Self.settled(ha: camera(nil, "switch.motion", []), mi: [("d1", camera(nil, "switch.motion", ["auto"]))])
        #expect(Self.cardSources(world, &memo) == [.xiaomiCloud])
        world.ha.devices[0].kind = camera("camera.door", nil, [])
        #expect(Self.cardSources(world, &memo) == [.homeAssistant])
    }

    @Test("Once Mi groups lights, their power lays the home out again")
    func aNewLightGroupReadsItsLights() {
        var world = World()
        // A group and its one member. Both sources know each by its Mi did; Home Assistant has lost the member.
        for (haID, did, haOnline) in [("ha-group", "group.1", true), ("ha-member", "m1", false)] {
            for (id, isHA) in [(haID, true), (did, false)] {
                let light = SmartDevice(
                    id: id, name: did, roomId: "living", roomName: "客厅", model: "light", isOnline: !isHA || haOnline,
                    kind: .light(LightSpec(entityId: "light.\(id)", isOn: true))
                )
                let identity = DeviceSourceIdentity(dids: [did], model: "light", name: did, roomName: "客厅", kindTag: .light)
                if isHA { world.ha.devices.append(light) } else { world.mi.devices.append(light) }
                if isHA { world.ha.deviceIdentities[id] = identity } else { world.mi.deviceIdentities[id] = identity }
            }
        }
        var memo: DeviceDeduplicator.Memo?
        for _ in 0..<2 { world.keepRegistries(of: world.merged(reusing: &memo)) }
        let groupSource = { (result: DeviceMergeResult) in result.haCanonicalIDs["ha-group"].flatMap { result.routes[$0]?.backend } }
        #expect(groupSource(world.merged(reusing: &memo)) == .homeAssistant)

        // With its only member offline, Home Assistant's group card cannot switch anything on.
        world.mi.lightGroupOwners = ["m1": "group.1"]
        let grouped = world.merged(reusing: &memo)
        #expect(grouped == world.mergedFromNothing())
        #expect(groupSource(grouped) == .xiaomiCloud)
    }

    @Test("Keeping the layout gives what merging from nothing gives")
    func reuseMatchesAFreshMerge() {
        var refills: [String: Int] = [:]
        var pairedRefills = 0
        var lightGroupRefills = 0
        for iteration in 0..<40 {
            var rng = SeededFuzzGenerator(seed: FuzzSupport.iterationSeed(Self.seed, iteration))
            var world = Self.world(&rng)
            var memo: DeviceDeduplicator.Memo?
            for step in 0..<120 {
                let change = step == 0 ? "start" : Self.change(&world, rng: &rng)
                let fresh = world.mergedFromNothing()
                let kept = memo?.refills
                let reused = world.merged(reusing: &memo)
                guard reused == fresh else {
                    Issue.record("seed \(Self.seed), iteration \(iteration), step \(step), after \(change): \(Self.difference(reused, fresh)) differ")
                    return
                }
                if let kept, memo?.refills == kept + 1 {
                    refills[change, default: 0] += 1
                    if !reused.home.lightGroupOwners.isEmpty { lightGroupRefills += 1 }
                    if let touched = world.touched,
                       let card = (touched.backend == .homeAssistant ? reused.haCanonicalIDs : reused.miCanonicalIDs)[touched.id],
                       reused.home.pairedDeviceIDs.contains(card), reused.routes[card]?.sourceDeviceID == touched.id {
                        pairedRefills += 1
                    }
                }
                world.losers = [
                    .homeAssistant: reused.haCanonicalIDs.filter { reused.routes[$0.value]?.backend != .homeAssistant }.keys.sorted(),
                    .xiaomiCloud: reused.miCanonicalIDs.filter { reused.routes[$0.value]?.backend != .xiaomiCloud }.keys.sorted(),
                ]
                // A provider hands on what the merge wrote. Now and then it has lost a part of it, or
                // still has what it had before.
                switch rng.int(in: 0...39) {
                case 0: (world.canonical, world.rooms) = (CanonicalDeviceRegistry(), reused.rooms)
                case 1: (world.canonical, world.rooms) = (reused.canonical, RoomIdentityRegistry())
                case 2: break
                default: world.keepRegistries(of: reused)
                }
            }
        }
        // Equal results say nothing unless the layout was in fact kept, on paired cards and in homes
        // with light groups among the rest.
        #expect(refills["content", default: 0] > 900)
        #expect(refills["side tables", default: 0] > 130)
        #expect(pairedRefills > 50)
        #expect(lightGroupRefills > 100)
    }

    private static func difference(_ a: DeviceMergeResult, _ b: DeviceMergeResult) -> String {
        let same: [(String, Bool)] = [
            ("devices", a.home.devices == b.home.devices), ("readings", a.home.environmentReadings == b.home.environmentReadings),
            ("rooms", a.home.rooms == b.home.rooms), ("routes", a.routes == b.routes), ("canonical ids", a.canonical == b.canonical),
            ("room ids", a.rooms == b.rooms),
            ("source ids", a.haCanonicalIDs == b.haCanonicalIDs && a.miCanonicalIDs == b.miCanonicalIDs),
        ]
        let differing = same.filter { !$0.1 }.map(\.0)
        return differing.isEmpty ? "the home's side tables" : differing.joined(separator: ", ")
    }

    // MARK: - Generated homes

    private static func world(_ rng: inout SeededFuzzGenerator) -> World {
        var world = World()
        world.ha.homeAssistantScope = rng.int(in: 0...3) == 0 ? nil : "instance-a"
        for account in ["1001", "1002"].prefix(rng.int(in: 0...2)) { world.mi.accountStatuses[account] = .connected }
        for _ in 0..<rng.int(in: 2...12) { addThing(to: &world, rng: &rng) }
        for (index, name) in roomNames.enumerated() where rng.int(in: 0...1) == 0 {
            world.ha.rooms.append(RoomArea(id: "area\(index)", name: name, sortOrder: index))
            world.mi.rooms.append(RoomArea(id: "room\(index)", name: name, sortOrder: roomNames.count - index))
        }
        return world
    }

    /// One physical device on either source or both, tied across them in one of the ways a pair is
    /// found. Two of the shapes are Mi's own: a light group, and a curtain shown as two tracks.
    private static func addThing(to world: inout World, rng: inout SeededFuzzGenerator) {
        let n = world.things
        world.things += 1
        let shape = rng.int(in: 0...9)
        let isGroup = shape == 8, isTwoTracks = shape == 9
        let kindIndex = isGroup ? 0 : isTwoTracks ? 3 : shape
        let tie = rng.int(in: 0...3) // a shared did, a shared MAC, model and name, nothing
        let presence = rng.int(in: 0...3) // Home Assistant only, Mi only, else both
        let name = names.randomElement(using: &rng)!, model = models.randomElement(using: &rng)!
        let room = rng.int(in: 0...(roomNames.count - 1))
        let did = isGroup ? "group.\(n)" : "did\(n)", mac = "AA:BB:CC:00:00:\(n)"
        if presence != 1 {
            let id = "ha\(n)"
            // Home Assistant may know a water heater as a plain climate card.
            let kind = kind(kindIndex == 6 && rng.int(in: 0...1) == 0 ? [5, 8].randomElement(using: &rng)! : kindIndex, id: id, rng: &rng)
            world.ha.devices.append(SmartDevice(
                id: id, name: name, roomId: "area\(room)", roomName: roomNames[room], model: model,
                isOnline: rng.int(in: 0...4) != 0, kind: kind, telemetryStale: rng.int(in: 0...7) == 0
            ))
            world.ha.deviceIdentities[id] = DeviceSourceIdentity(
                dids: tie == 0 ? [did] : [], macAddresses: tie <= 1 ? [mac] : [], uniqueIds: ["unique\(n)"],
                model: model, name: name, roomName: roomNames[room], kindTag: kind.tag
            )
            decorate(&world.ha, id: id, rng: &rng)
        }
        guard presence != 0 else { return }
        let account = world.mi.accountStatuses.keys.sorted().randomElement(using: &rng)
        // Now and then one room name comes under two ids.
        let roomId = (account.map { "\($0)/" } ?? "") + "room\(rng.int(in: 0...3) == 0 ? room + 10 : room)"
        let miName = tie == 3 ? "米家" + name : name
        for id in isTwoTracks ? ["\(did).left", "\(did).right"] : [did] {
            let kind = kind(kindIndex == 6 && rng.int(in: 0...2) == 0 ? 9 : kindIndex, id: id, rng: &rng)
            world.mi.devices.append(SmartDevice(
                id: id, name: miName, roomId: roomId, roomName: roomNames[room], model: model,
                isOnline: rng.int(in: 0...4) != 0, kind: kind, isSharedHome: rng.int(in: 0...5) == 0,
                accountId: account, accountLabel: account.map { "账号\($0)" }, telemetryStale: rng.int(in: 0...7) == 0
            ))
            world.mi.deviceIdentities[id] = DeviceSourceIdentity(
                dids: [did], macAddresses: [mac], model: model, name: miName, roomName: roomNames[room], kindTag: kind.tag
            )
            decorate(&world.mi, id: id, rng: &rng)
        }
        if isGroup {
            for member in world.mi.devices where member.kind.tag == .light && member.id != did && rng.int(in: 0...1) == 0 {
                world.mi.lightGroupOwners[member.id] = did
            }
        }
    }

    private static func kind(_ index: Int, id: String, rng: inout SeededFuzzGenerator) -> DeviceKind {
        let coin = rng.int(in: 0...1) == 0
        switch index {
        case 0:
            return .light(LightSpec(
                entityId: "light.\(id)", isOn: coin, brightnessPercent: rng.int(in: 0...2) == 0 ? nil : rng.int(in: 1...100),
                colorTempKelvin: rng.int(in: 0...1) == 0 ? nil : 4000, availableEffects: rng.int(in: 0...3) == 0 ? ["Reading"] : []
            ))
        case 1:
            return .sensor(SensorSpec(
                temperature: rng.int(in: 0...3) == 0 ? nil : Double(rng.int(in: 15...30)), humidity: coin ? 45 : nil,
                observations: rng.int(in: 0...2) == 0 ? [SensorObservation(sourceId: "binary_sensor.\(id)", kind: .smoke, alarming: false)] : []
            ))
        case 2: return .plug(PlugSpec(switchEntityId: "switch.\(id)", isOn: coin, powerWatts: rng.int(in: 0...1) == 0 ? nil : 12))
        case 3: return .cover(CoverSpec(entityId: "cover.\(id)", subtype: rng.int(in: 0...3) == 0 ? .garageDoor : .curtain, positionPercent: 50))
        case 4:
            return .camera(CameraSpec(
                entityId: "camera.\(id)", isOn: coin, motionDetectionEntityId: rng.int(in: 0...1) == 0 ? nil : "switch.\(id)",
                streamEntityId: rng.int(in: 0...1) == 0 ? nil : "camera.\(id)"
            ))
        case 5:
            return .climate(ClimateSpec(
                entityId: "climate.\(id)", isOn: coin, hvacMode: "cool", availableModes: ["cool", "heat"], targetTemperature: 25,
                currentTemperature: rng.int(in: 0...1) == 0 ? nil : 26
            ))
        case 6: return .appliance(ApplianceSpec(entityId: "water_heater.\(id)", isOn: coin, currentTemperature: 42, roomReading: rng.int(in: 0...2) == 0))
        case 7: return .speaker(SpeakerSpec(mediaEntityId: "media_player.\(id)", state: "idle", volumePercent: rng.int(in: 0...100)))
        // The last two bring as few features as a sensor does.
        case 8:
            return .climate(ClimateSpec(
                entityId: "climate.\(id)", isOn: coin, hvacMode: "off", availableModes: [], targetTemperature: 25,
                powerWritable: false, temperatureWritable: false
            ))
        default: return .appliance(ApplianceSpec(entityId: "water_heater.\(id)", isOn: coin))
        }
    }

    /// What a source keeps beside a device, under the device's own id.
    private static func decorate(_ home: inout SynthesizedHome, id: String, rng: inout SeededFuzzGenerator) {
        let facet = FacetControl(
            id: "\(id).\(rng.int(in: 0...9))", kind: .toggle, name: "facet", title: nil, serviceName: "switch",
            value: .bool(true), isWritable: true, writesByDefault: true, isHighValue: false
        )
        home.deviceFacets[id] = [nil, [], [facet]].randomElement(using: &rng)!
        home.devicePollCapturedEpochs[id] = rng.int(in: 0...1) == 0 ? nil : clockBase.advanced(by: .seconds(rng.int(in: 0...99)))
        home.facetPollCapturedEpochs[id] = rng.int(in: 0...1) == 0 ? nil : clockBase.advanced(by: .seconds(rng.int(in: 0...99)))
        home.deviceTransportDiagnostics[id] = rng.int(in: 0...1) == 0 ? nil : DeviceTransportDiagnostics(route: .lan, rttMs: rng.int(in: 1...90))
    }

    // MARK: - Changes

    /// One change to the world, named by its kind.
    private static func change(_ world: inout World, rng: inout SeededFuzzGenerator) -> String {
        world.touched = nil
        world.now += 1
        let roll = rng.int(in: 0...99)
        switch roll {
        case 88...89:
            if rng.int(in: 0...1) == 0 { world.hasHA.toggle() } else { world.hasMi.toggle() }
            return "source"
        case 90...91:
            let account = world.mi.accountStatuses.keys.sorted().randomElement(using: &rng)
            switch (rng.int(in: 0...2), account) {
            case (0, _): world.haConnected.toggle()
            case (1, let account?):
                world.mi.accountStatuses[account] = world.mi.accountStatuses[account] == .connected ? .disconnected("offline") : .connected
            default: world.miConnected.toggle()
            }
            return "connection"
        case 92...93:
            guard let id = (world.ha.devices + world.mi.devices).randomElement(using: &rng)?.id else { return "nothing" }
            if rng.int(in: 0...1) == 0 {
                world.known.formSymmetricDifference([id])
            } else {
                world.pinned[id] = world.pinned[id] == nil ? (rng.int(in: 0...1) == 0 ? .homeAssistant : .xiaomiCloud) : nil
            }
            return "preferences"
        case 94...95:
            // Long enough for an absent card's ids to be forgotten.
            world.now += 31 * 86_400
            return "clock"
        case 96...97:
            // A Mi device outside the chosen homes that Home Assistant shows all the same.
            world.mi.outOfScopeIdentities = world.mi.outOfScopeIdentities.isEmpty
                ? world.ha.devices.prefix(2).compactMap { world.ha.deviceIdentities[$0.id] } : []
            return "identity"
        case 98...99:
            addThing(to: &world, rng: &rng)
            return "devices"
        default:
            break
        }
        let onHA = rng.int(in: 0...1) == 0
        var home = onHA ? world.ha : world.mi
        defer { if onHA { world.ha = home } else { world.mi = home } }
        guard !home.devices.isEmpty else { return "nothing" }
        var index = rng.int(in: 0...(home.devices.count - 1))
        // Half the time the change is to a device that lost its card, which a merge reads the least of.
        if rng.int(in: 0...1) == 0,
           let loser = world.losers[onHA ? .homeAssistant : .xiaomiCloud]?.randomElement(using: &rng),
           let position = home.devices.firstIndex(where: { $0.id == loser }) {
            index = position
        }
        let id = home.devices[index].id
        switch roll {
        case 0..<55:
            touch(&home.devices[index], rng: &rng)
            world.touched = (onHA ? .homeAssistant : .xiaomiCloud, id)
            return "content"
        case 55..<63:
            switch rng.int(in: 0...5) {
            case 0: home.scenes = rng.int(in: 0...1) == 0 ? [] : [HomeScene(id: "scene\(rng.int(in: 0...3))", name: "回家", entityId: "scene.home")]
            case 1: home.homes = [HomeOption(id: "home\(rng.int(in: 0...3))", name: "家", deviceCount: rng.int(in: 0...9))]
            case 2: (home.freshAccountIds, home.miAccountsEpoch) = rng.int(in: 0...1) == 0 ? ([], nil) : (["1001"], rng.int(in: 1...9))
            case 3: (home.closesAwayGap, home.isInitialLoadComplete) = (rng.int(in: 0...1) == 0, rng.int(in: 0...1) == 0)
            case 4: home.localNetworkBlockedFeatures = rng.int(in: 0...1) == 0 ? [] : [onHA ? .homeAssistant : .xiaomiLAN]
            default: decorate(&home, id: id, rng: &rng)
            }
            return "side tables"
        case 63..<68:
            guard let light = home.devices.indices.filter({ home.devices[$0].kind.tag == .light }).randomElement(using: &rng),
                  case .light(var spec) = home.devices[light].kind else { return "nothing" }
            spec.isOn.toggle()
            home.devices[light].kind = .light(spec)
            return "light power"
        case 68..<72:
            flip(&home.devices[index], rng: &rng)
            return "capability"
        case 72..<77:
            if rng.int(in: 0...2) == 0 { home.devices[index].telemetryStale.toggle() } else { home.devices[index].isOnline.toggle() }
            return "availability"
        case 77..<80:
            switch rng.int(in: 0...5) {
            case 0: home.devices[index].name = names.randomElement(using: &rng)!
            case 1: home.devices[index].roomId = "\(onHA ? "area" : "room")\(rng.int(in: 0...(roomNames.count - 1)))"
            case 2: home.devices[index].roomName = roomNames.randomElement(using: &rng)!
            case 3: home.devices[index].model = models.randomElement(using: &rng)!
            case 4: home.devices[index].accountLabel = rng.int(in: 0...1) == 0 ? nil : "账号"
            default: home.devices[index].accountId = [nil, "1001", "1002"].randomElement(using: &rng)!
            }
            return "naming"
        case 80..<85:
            switch rng.int(in: 0...4) {
            case 0: home.deviceIdentities[id] = nil
            case 1: home.deviceIdentities[id]?.dids.append("did\(rng.int(in: 0...world.things))")
            case 2: home.lightGroupOwners[id] = home.lightGroupOwners[id] == nil ? home.devices.first { $0.id.hasPrefix("group.") }?.id : nil
            case 3: home.homeAssistantScope = [nil, "instance-a", "instance-b"].randomElement(using: &rng)!
            default: home.rooms = home.rooms.isEmpty ? [RoomArea(id: home.devices[index].roomId, name: home.devices[index].roomName)] : Array(home.rooms.dropLast())
            }
            return "identity"
        default:
            switch rng.int(in: 0...3) {
            case 0: home.devices.remove(at: index)
            case 1: home.devices.swapAt(index, rng.int(in: 0...(home.devices.count - 1)))
            // Three devices under one id leave two cards under one id.
            case 2: home.devices += Array(repeating: home.devices[index], count: rng.int(in: 1...2))
            default:
                // The same device comes back under a new id, as after it is paired again.
                let old = home.devices[index]
                home.devices[index] = SmartDevice(
                    id: "\(id)-again", name: old.name, roomId: old.roomId, roomName: old.roomName, model: old.model,
                    isOnline: old.isOnline, kind: old.kind, isSharedHome: old.isSharedHome, accountId: old.accountId,
                    accountLabel: old.accountLabel, telemetryStale: old.telemetryStale,
                    auxiliarySafetyObservations: old.auxiliarySafetyObservations
                )
                home.deviceIdentities["\(id)-again"] = home.deviceIdentities[id]
            }
            return "devices"
        }
    }

    /// Changes what a device shows and nothing that decides its card.
    private static func touch(_ device: inout SmartDevice, rng: inout SeededFuzzGenerator) {
        switch device.kind {
        case .light(var spec):
            spec.brightnessPercent = spec.brightnessPercent.map { $0 % 100 + 1 }
            spec.hueDegrees = Double(rng.int(in: 0...359))
            device.kind = .light(spec)
        case .sensor(var spec):
            spec.temperature = spec.temperature.map { $0 + 0.5 }
            spec.humidity = spec.humidity.map { $0 + 1 }
            spec.battery = rng.int(in: 1...100)
            for index in spec.observations.indices { spec.observations[index].alarming.toggle() }
            device.kind = .sensor(spec)
        case .plug(var spec):
            spec.isOn.toggle()
            spec.powerWatts = spec.powerWatts.map { $0 + 1.5 }
            device.kind = .plug(spec)
        case .cover(var spec):
            spec.positionPercent = rng.int(in: 0...100)
            device.kind = .cover(spec)
        case .camera(var spec):
            spec.isOn.toggle()
            device.kind = .camera(spec)
        case .climate(var spec):
            spec.targetTemperature += 1
            spec.currentTemperature = spec.currentTemperature.map { $0 + 0.5 }
            device.kind = .climate(spec)
        case .appliance(var spec):
            spec.isOn.toggle()
            spec.currentTemperature = spec.currentTemperature.map { $0 + 1 }
            device.kind = .appliance(spec)
        case .speaker(var spec):
            spec.volumePercent = rng.int(in: 0...100)
            device.kind = .speaker(spec)
        default:
            break
        }
        if rng.int(in: 0...5) == 0 { device.isSharedHome.toggle() }
        if rng.int(in: 0...5) == 0 {
            device.auxiliarySafetyObservations = device.auxiliarySafetyObservations.isEmpty
                ? [SensorObservation(sourceId: "binary_sensor.leak", kind: .leak, alarming: true)] : []
        }
    }

    /// Gives or takes a value whose presence decides which source wins a pair, or whether the card
    /// has a reading.
    private static func flip(_ device: inout SmartDevice, rng: inout SeededFuzzGenerator) {
        if DeviceDeduplicator.capabilityScore(device) == 0, rng.int(in: 0...1) == 0 {
            // Another kind that brings as few features: only what kind the device is changes.
            device.kind = kind([1, 8, 9].randomElement(using: &rng)!, id: device.id, rng: &rng)
            return
        }
        switch device.kind {
        case .light(var spec):
            spec.brightnessPercent = spec.brightnessPercent == nil ? 60 : nil
            device.kind = .light(spec)
        case .sensor(var spec):
            spec.temperature = spec.temperature == nil ? 21 : nil
            device.kind = .sensor(spec)
        case .plug(var spec):
            spec.powerWatts = spec.powerWatts == nil ? 12 : nil
            device.kind = .plug(spec)
        case .climate(var spec):
            spec.currentTemperature = spec.currentTemperature == nil ? 26 : nil
            device.kind = .climate(spec)
        case .camera(var spec):
            if rng.int(in: 0...1) == 0 {
                // As many features as before, with live view gained or lost.
                (spec.streamEntityId, spec.motionDetectionEntityId) = (spec.motionDetectionEntityId, spec.streamEntityId)
            } else {
                spec.streamEntityId = spec.streamEntityId == nil ? spec.entityId : nil
            }
            device.kind = .camera(spec)
        case .cover(var spec):
            spec.subtype = spec.subtype == .curtain ? .garageDoor : .curtain
            device.kind = .cover(spec)
        default:
            device.kind = kind(rng.int(in: 0...9), id: device.id, rng: &rng)
        }
    }
}
