import Foundation

// MARK: - Raw Home Assistant Registry & State DTOs

public struct HAAreaEntry: Codable, Equatable, Sendable {
    public let area_id: String
    public let name: String

    public init(area_id: String, name: String) {
        self.area_id = area_id
        self.name = name
    }
}

public struct HADeviceEntry: Codable, Equatable, Sendable {
    public let id: String
    public let area_id: String?
    public let name: String?
    public let name_by_user: String?
    public let manufacturer: String?
    public let model: String?
    public let disabled_by: String?
    public let identifiers: [[String]]?
    public let connections: [[String]]?
    public let serial_number: String?
    public let configuration_url: String?

    public init(
        id: String,
        area_id: String? = nil,
        name: String? = nil,
        name_by_user: String? = nil,
        manufacturer: String? = nil,
        model: String? = nil,
        disabled_by: String? = nil,
        identifiers: [[String]]? = nil,
        connections: [[String]]? = nil,
        serial_number: String? = nil,
        configuration_url: String? = nil
    ) {
        self.id = id
        self.area_id = area_id
        self.name = name
        self.name_by_user = name_by_user
        self.manufacturer = manufacturer
        self.model = model
        self.disabled_by = disabled_by
        self.identifiers = identifiers
        self.connections = connections
        self.serial_number = serial_number
        self.configuration_url = configuration_url
    }
}

public struct HAEntityEntry: Codable, Equatable, Sendable {
    public let entity_id: String
    public let device_id: String?
    public let area_id: String?
    public let name: String?
    public let original_name: String?
    public let platform: String?
    public let entity_category: String?
    public let disabled_by: String?
    public let hidden_by: String?
    public let unique_id: String?
    /// Integration-defined key (`sensor.temperature_p_3` etc.). Prefer it over entity-id substrings.
    public let translation_key: String?

    public init(
        entity_id: String,
        device_id: String? = nil,
        area_id: String? = nil,
        name: String? = nil,
        original_name: String? = nil,
        platform: String? = nil,
        entity_category: String? = nil,
        disabled_by: String? = nil,
        hidden_by: String? = nil,
        unique_id: String? = nil,
        translation_key: String? = nil
    ) {
        self.entity_id = entity_id
        self.device_id = device_id
        self.area_id = area_id
        self.name = name
        self.original_name = original_name
        self.platform = platform
        self.entity_category = entity_category
        self.disabled_by = disabled_by
        self.hidden_by = hidden_by
        self.unique_id = unique_id
        self.translation_key = translation_key
    }
}

public struct HAEntityState: Equatable, Sendable {
    public let entityId: String
    public var state: String
    public var attributes: [String: JSONValue]
    public var lastChanged: Date?
    var lastUpdated: Date?
    var context: [String: JSONValue] = [:]

    public init(
        entityId: String,
        state: String,
        attributes: [String: JSONValue] = [:],
        lastChanged: Date? = nil
    ) {
        self.entityId = entityId
        self.state = state
        self.attributes = attributes
        self.lastChanged = lastChanged
    }

    public var isAvailable: Bool {
        state != "unavailable" && state != "unknown"
    }
}

public enum JSONValue: Codable, Equatable, Sendable {
    case string(String)
    case number(Double)
    case bool(Bool)
    case array([JSONValue])
    case object([String: JSONValue])
    case null

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let s = try? container.decode(String.self) {
            self = .string(s)
        } else if let b = try? container.decode(Bool.self) {
            self = .bool(b)
        } else if let n = try? container.decode(Double.self) {
            self = .number(n)
        } else if let o = try? container.decode([String: JSONValue].self) {
            self = .object(o)
        } else if let a = try? container.decode([JSONValue].self) {
            self = .array(a)
        } else {
            self = .null
        }
    }

    /// Reads UTF-8 JSON text; a top-level string, number, `true`, `false` or `null` is allowed.
    public static func decode(from data: Data) throws -> JSONValue {
        try JSONValueParser.parse(data)
    }

    public static func decodeObject(from data: Data) -> [String: JSONValue]? {
        guard case .object(let dict)? = try? JSONValueParser.parse(data) else { return nil }
        return dict
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .string(let s): try container.encode(s)
        case .number(let n): try container.encode(n)
        case .bool(let b): try container.encode(b)
        case .array(let a): try container.encode(a)
        case .object(let o): try container.encode(o)
        case .null: try container.encodeNil()
        }
    }

    public var stringValue: String? {
        if case .string(let s) = self { return s }
        return nil
    }

    public var doubleValue: Double? {
        switch self {
        case .number(let n): return n
        case .string(let s): return Double(s)
        default: return nil
        }
    }

    public var intValue: Int? {
        guard let d = doubleValue, d.isFinite else { return nil }
        // JSON numbers and numeric strings can exceed Int; `Int(_:)` traps on overflow.
        return Int(exactly: d.rounded())
    }

    public var boolValue: Bool? {
        if case .bool(let b) = self { return b }
        return nil
    }

    public var stringArrayValue: [String] {
        guard case .array(let items) = self else { return [] }
        return items.compactMap(\.stringValue)
    }
}

// MARK: - Synthesized Home Snapshot

/// A Mi Home "家庭" the account can switch between.
public struct HomeOption: Equatable, Sendable, Identifiable {
    public var id: String
    public var name: String
    public var deviceCount: Int
    /// Set when the home belongs to one of several signed-in Mi accounts.
    public var accountId: String?
    public var accountLabel: String?
    /// Another account shared this home with the signed-in one. Only such a home needs the
    /// `home_device_list` fallback to show its devices (#76, #67).
    public var isSharedHome: Bool

    public init(
        id: String,
        name: String,
        deviceCount: Int,
        accountId: String? = nil,
        accountLabel: String? = nil,
        isSharedHome: Bool = false
    ) {
        self.id = id
        self.name = name
        self.deviceCount = deviceCount
        self.accountId = accountId
        self.accountLabel = accountLabel
        self.isSharedHome = isSharedHome
    }
}

public struct SynthesizedHome: Equatable, Sendable {
    public var rooms: [RoomArea]
    public var devices: [SmartDevice] { didSet { revision = SnapshotRevision() } }
    public var environmentReadings: [EnvironmentReading]
    public var scenes: [HomeScene]
    /// Homes on the account (empty for backends without the concept).
    public var homes: [HomeOption] = []
    /// Per-account connection status when merged across several Mi accounts.
    public var accountStatuses: [String: ConnectionStatus] = [:]
    /// Xiaomi account IDs whose sessions were rejected or expired, carried alongside snapshots so
    /// downstream mergers never treat auth expiry as a transient disconnect.
    public var expiredAccountIDs: Set<String> = []
    /// All Xiaomi account IDs currently reporting each device `did` in preference order, allowing
    /// shared devices to promote a surviving co-owner immediately when one account expires.
    public var deviceAccountIDs: [String: [String]] = [:]
    /// Accounts in `MiAccountsProvider` that have delivered a post-poll snapshot (`closesAwayGap`).
    public var freshAccountIds: Set<String> = []
    /// Monotonic configuration epoch stamped by `MiAccountsProvider` so `HomeStore` ignores buffered pre-rebuild snapshots.
    public var miAccountsEpoch: Int?
    /// Monotonic Mi Home switch generation stamped by Mi providers so `HomeStore` and composite
    /// providers discard stale snapshots from a previously selected home.
    public var miHomeGeneration: UInt64?
    /// False on dual-source snapshots emitted while a Mi Home switch is still waiting for the new
    /// home's first Mi snapshot (so Home Assistant updates can keep rendering without ending the
    /// Mi home-switch loading state prematurely).
    public var hasXiaomiSnapshotForGeneration: Bool = true
    var devicePollCapturedEpochs: [String: ContinuousClock.Instant] = [:] { didSet { revision = SnapshotRevision() } }
    var facetPollCapturedEpochs: [String: ContinuousClock.Instant] = [:] { didSet { revision = SnapshotRevision() } }
    /// A Mi Cloud refresh emits the last values before the poll returns. That snapshot must not
    /// close the away gap, because the door may have opened while polling was paused.
    public var closesAwayGap: Bool = true
    /// False while a merged snapshot still waits for a source's first snapshot. Backends that
    /// deliver one snapshot leave it true.
    public var isInitialLoadComplete: Bool = true
    /// Pairing evidence captured before `SmartDevice` dropped the did / MAC / HA unique id.
    public var deviceIdentities: [String: DeviceSourceIdentity] = [:]
    /// Pairing witnesses for Mi devices hidden by the active home selection so fallback matching
    /// never pairs an out-of-scope Home Assistant device with a different home's Mi device.
    public var outOfScopeIdentities: [DeviceSourceIdentity] = []
    /// Which provider currently drives each merged card; empty on single-source snapshots.
    public var deviceBackends: [String: HomeBackend] = [:]
    /// Cards that matched one physical device in both sources; only these offer a source pin.
    public var pairedDeviceIDs: Set<String> = []
    /// Member did → owning Mi light-group did (`v2/groupv2/query_status`). Empty on backends
    /// without light groups; the panel only folds members whose group card is on screen (#189).
    public var lightGroupOwners: [String: String] = [:]
    /// Sources that contributed this merged snapshot.
    public var activeBackends: Set<HomeBackend> = []
    /// Canonical `ha:<url>` scope of the Home Assistant instance that produced the HA portion of this snapshot.
    public var homeAssistantScope: String?
    /// Per-source connection state for the bottom dual-source summary. Empty on single-source.
    public var sourceStatuses: [HomeBackend: ConnectionStatus] = [:]
    /// Generic drawer rows under 更多设置, keyed by card id (#5). Empty on backends without MIoT
    /// specs. Values travel with the snapshot so the drawer never queries the provider directly.
    public var deviceFacets: [String: [FacetControl]] = [:]
    public var deviceTransportDiagnostics: [String: DeviceTransportDiagnostics] = [:]
    public var localNetworkBlockedFeatures: Set<LocalNetworkBlockedFeature> = []
    // External edits, including in-place writes on a unique buffer, break provenance.
    var revision = SnapshotRevision()

    /// Paired cards whose other source's id also carries stored view preferences: canonical card
    /// id → the orphaned source id. The store merges the orphan's hidden / favorite / alias / tile
    /// preferences onto the canonical id (#24). Empty on single-source snapshots.
    public var preferenceAdoptions: [String: String] = [:]

    public init(
        rooms: [RoomArea] = [],
        devices: [SmartDevice] = [],
        environmentReadings: [EnvironmentReading] = [],
        scenes: [HomeScene] = []
    ) {
        self.rooms = rooms
        self.devices = devices
        self.environmentReadings = environmentReadings
        self.scenes = scenes
    }
}

// MARK: - Deep Synthesizer Module

public enum DeviceSynthesizer {
    public static func synthesize(
        areas: [HAAreaEntry],
        devices: [HADeviceEntry],
        entities: [HAEntityEntry],
        states: [String: HAEntityState]
    ) -> SynthesizedHome {
        let index = RegistryIndex(areas: areas, devices: devices, entities: entities)
        var cards: [HACard] = []
        for position in index.devices.indices {
            cards.append(contentsOf: index.deviceCards(at: position, states: states))
        }
        cards.append(contentsOf: index.orphanCards(states: states).sorted { $0.key < $1.key }.map(\.value))
        return assembleHome(cards: cards, scenes: index.scenes(states: states), roomNameOrder: index.roomNameOrder)
    }

    /// A card with the pairing evidence and drawer rows that travel with it.
    struct HACard: Equatable {
        var device: SmartDevice
        var identity: DeviceSourceIdentity
        var facets: [FacetControl]

        /// Whether `other` sorts to the same place in the same room, so it can take this card's place
        /// without the home being sorted again.
        func hasSamePlacement(as other: HACard) -> Bool {
            device.hasSamePlacement(as: other.device)
        }
    }

    /// What the three registries decide on their own: which cards can exist and which entities feed
    /// each. A state change reuses it and rebuilds only the cards of the source it belongs to.
    struct RegistryIndex {
        enum Source: Hashable {
            /// Position in `devices`.
            case device(Int)
            /// An entity outside every registered device, which is a card of its own.
            case orphan(String)
        }

        private let areaNameById: [String: String]
        let roomNameOrder: [String: Int]
        /// Registry devices; a later row with the same id replaced the earlier one.
        let devices: [HADeviceEntry]
        private let devicePositionById: [String: Int]
        private let entityById: [String: HAEntityEntry]
        private let activeEntitiesByDevice: [String: [HAEntityEntry]]
        private let sceneEntities: [HAEntityEntry]

        init(areas: [HAAreaEntry], devices: [HADeviceEntry], entities: [HAEntityEntry]) {
            areaNameById = Dictionary(areas.map { ($0.area_id, $0.name) }, uniquingKeysWith: { _, latest in latest })
            roomNameOrder = DeviceSynthesizer.roomNameOrder(from: areas.map(\.name))

            var entityIndexById: [String: Int] = [:]
            entityIndexById.reserveCapacity(entities.count)
            var deduplicatedEntities: [HAEntityEntry] = []
            deduplicatedEntities.reserveCapacity(entities.count)
            var entityById: [String: HAEntityEntry] = [:]
            entityById.reserveCapacity(entities.count)
            for entry in entities {
                if let existingIndex = entityIndexById[entry.entity_id] {
                    deduplicatedEntities[existingIndex] = entry
                } else {
                    entityIndexById[entry.entity_id] = deduplicatedEntities.count
                    deduplicatedEntities.append(entry)
                }
                entityById[entry.entity_id] = entry
            }
            self.entityById = entityById

            var devicePositionById: [String: Int] = [:]
            devicePositionById.reserveCapacity(devices.count)
            var deduplicatedDevices: [HADeviceEntry] = []
            deduplicatedDevices.reserveCapacity(devices.count)
            for entry in devices {
                if let existingIndex = devicePositionById[entry.id] {
                    deduplicatedDevices[existingIndex] = entry
                } else {
                    devicePositionById[entry.id] = deduplicatedDevices.count
                    deduplicatedDevices.append(entry)
                }
            }
            self.devices = deduplicatedDevices
            self.devicePositionById = devicePositionById

            // Group active entities by device_id
            var entitiesByDevice: [String: [HAEntityEntry]] = [:]
            for entity in deduplicatedEntities {
                guard entity.disabled_by == nil, entity.hidden_by == nil else { continue }
                if let devId = entity.device_id {
                    entitiesByDevice[devId, default: []].append(entity)
                }
            }
            activeEntitiesByDevice = entitiesByDevice
            sceneEntities = entities.filter { Self.isSceneOrScript($0.entity_id) }
        }

        static func isSceneOrScript(_ entityId: String) -> Bool {
            entityId.hasPrefix("scene.") || entityId.hasPrefix("script.")
        }

        /// The source whose cards read `entityId`, if any does.
        func source(of entityId: String) -> Source? {
            if let deviceId = entityById[entityId]?.device_id, let position = devicePositionById[deviceId] {
                return .device(position)
            }
            return isOrphanCandidate(entityId) ? .orphan(entityId) : nil
        }

        private func card(
            _ built: SmartDevice,
            registry: HADeviceEntry?,
            entities: [HAEntityEntry],
            claimed: Set<String>,
            states: [String: HAEntityState]
        ) -> HACard {
            HACard(
                device: built,
                identity: DeviceSynthesizer.sourceIdentity(device: built, registry: registry, entities: entities),
                facets: HAFacetEngine.controls(entities: entities, states: states, excluding: claimed, device: built)
            )
        }

        /// The cards of one registry device: none, one, or one per track of a multi-track cover.
        func deviceCards(at position: Int, states: [String: HAEntityState]) -> [HACard] {
            let dev = devices[position]
            guard dev.disabled_by == nil else { return [] }
            guard let devEntities = activeEntitiesByDevice[dev.id], !devEntities.isEmpty else { return [] }

            let model = dev.model ?? ""
            // Skip duplicate DLNA/AppleTV discovery or pure gateway indicator devices
            if model == "hyperDLNA" || model.hasPrefix("Apple TV") || model.hasPrefix("lumi.gateway") {
                return []
            }

            let rawAreaId = dev.area_id ?? devEntities.compactMap(\.area_id).first ?? "other"
            let rawRoomName = areaNameById[rawAreaId] ?? "全屋"
            let roomName = normalizeRoomName(rawRoomName)
            let roomId = normalizedRoomId(for: roomName, fallback: rawAreaId)

            let rawDeviceName = dev.name_by_user ?? dev.name ?? "智能设备"
            let cleanName = cleanDeviceName(rawDeviceName, roomName: roomName, model: model)

            var claimed: Set<String> = []
            let deviceNames = [dev.name_by_user, dev.name, cleanName].compactMap { $0 }
            let builtDevice = buildSmartDevice(
                deviceId: dev.id, name: cleanName, deviceNames: deviceNames, roomId: roomId, roomName: roomName, model: model,
                manufacturer: dev.manufacturer, identifiers: dev.identifiers,
                entities: devEntities, states: states, claimed: &claimed
            )
            guard let built = applyingSafetyObservations(
                builtDevice, deviceId: dev.id, name: cleanName, roomId: roomId, roomName: roomName,
                model: model, entities: devEntities, states: states
            ) else { return [] }
            if case .sensor = built.kind {
                claimed.formUnion(devEntities.filter { safetyKind(of: $0, states: states) != nil }.map(\.entity_id))
            }
            let activeCovers = devEntities.filter {
                $0.entity_id.hasPrefix("cover.")
                    && $0.entity_category != "config"
                    && $0.entity_category != "diagnostic"
                    && states[$0.entity_id] != nil
            }
            guard case .cover = built.kind, activeCovers.count > 1 else {
                return [card(built, registry: dev, entities: devEntities, claimed: claimed, states: states)]
            }
            var cards: [HACard] = []
            let nonCoverEntities = devEntities.filter { !$0.entity_id.hasPrefix("cover.") }
            for coverEnt in activeCovers {
                let trackId = "\(dev.id)#\(coverEnt.entity_id)"
                let rawTrackName = coverEnt.name
                    ?? states[coverEnt.entity_id]?.attributes["friendly_name"]?.stringValue
                    ?? coverEnt.original_name
                    ?? rawDeviceName
                let trackName = cleanDeviceName(rawTrackName, roomName: roomName, model: model)
                let trackEntities = [coverEnt] + auxiliaryEntities(
                    for: coverEnt, allCovers: activeCovers, nonCoverEntities: nonCoverEntities, states: states
                )
                var trackClaimed: Set<String> = []
                if let trackBuilt = applyingSafetyObservations(
                    buildSmartDevice(
                        deviceId: trackId, name: trackName, roomId: roomId, roomName: roomName,
                        model: model, entities: trackEntities, states: states, claimed: &trackClaimed
                    ),
                    deviceId: trackId, name: trackName, roomId: roomId, roomName: roomName,
                    model: model, entities: trackEntities, states: states
                ) {
                    cards.append(card(trackBuilt, registry: dev, entities: trackEntities, claimed: trackClaimed, states: states))
                }
            }
            return cards
        }

        /// Whether `eid` gets a card of its own when it has a state: a domain that can stand alone,
        /// not switched off in the registry, and not part of a registered device.
        func isOrphanCandidate(_ eid: String) -> Bool {
            guard eid.hasPrefix("light.") || eid.hasPrefix("climate.")
                    || eid.hasPrefix("fan.") || eid.hasPrefix("vacuum.")
                    || eid.hasPrefix("camera.") || eid.hasPrefix("cover.")
                    || eid.hasPrefix("switch.") || eid.hasPrefix("media_player.")
                    || eid.hasPrefix("sensor.") || eid.hasPrefix("binary_sensor.")
                    || eid.hasPrefix("button.") || eid.hasPrefix("humidifier.")
                    || eid.hasPrefix("water_heater.") || eid.hasPrefix("valve.") else { return false }
            let entity = entityById[eid]
            guard entity?.disabled_by == nil, entity?.hidden_by == nil else { return false }
            if let deviceId = entity?.device_id, devicePositionById[deviceId] != nil { return false }
            return true
        }

        func orphanCard(for eid: String, states: [String: HAEntityState]) -> HACard? {
            guard let state = states[eid], isOrphanCandidate(eid) else { return nil }
            let entity = entityById[eid]
            let areaId = entity?.area_id ?? "other"
            let roomName = normalizeRoomName(areaNameById[areaId] ?? "全屋")
            let name = entity?.name ?? state.attributes["friendly_name"]?.stringValue ?? entity?.original_name ?? eid
            let orphanName = cleanDeviceName(name, roomName: roomName, model: "")
            let orphanRoomId = normalizedRoomId(for: roomName, fallback: areaId)
            let orphanEntities = [entity ?? HAEntityEntry(entity_id: eid)]
            var claimed: Set<String> = []
            guard let built = applyingSafetyObservations(
                buildSmartDevice(
                    deviceId: eid, name: orphanName, deviceNames: [name, orphanName], roomId: orphanRoomId, roomName: roomName,
                    model: "", entities: orphanEntities, states: states, claimed: &claimed
                ),
                deviceId: eid, name: orphanName, roomId: orphanRoomId, roomName: roomName,
                model: "", entities: orphanEntities, states: states
            ) else { return nil }
            if case .sensor = built.kind {
                claimed.formUnion(orphanEntities.filter { safetyKind(of: $0, states: states) != nil }.map(\.entity_id))
            }
            return card(built, registry: nil, entities: orphanEntities, claimed: claimed, states: states)
        }

        func orphanCards(states: [String: HAEntityState]) -> [String: HACard] {
            var cards: [String: HACard] = [:]
            for eid in states.keys {
                if let card = orphanCard(for: eid, states: states) { cards[eid] = card }
            }
            return cards
        }

        /// Home Assistant scenes and scripts, by name.
        func scenes(states: [String: HAEntityState]) -> [HomeScene] {
            var synthesizedScenes: [HomeScene] = []
            var seenSceneEntityIds: Set<String> = []
            let appendScene = { (eid: String, rawTitle: String) in
                let cleanTitle = rawTitle.trimmingCharacters(in: .whitespacesAndNewlines)
                synthesizedScenes.append(
                    HomeScene(
                        id: eid,
                        name: cleanTitle,
                        entityId: eid,
                        iconName: sceneSymbol(for: cleanTitle)
                    )
                )
            }
            for entity in sceneEntities {
                let eid = entity.entity_id
                seenSceneEntityIds.insert(eid)
                guard entity.disabled_by == nil && entity.hidden_by == nil else { continue }
                if let st = states[eid], !st.isAvailable { continue }
                let friendly = states[eid]?.attributes["friendly_name"]?.stringValue
                    ?? entity.name
                    ?? entity.original_name
                    ?? eid
                appendScene(eid, friendly)
            }
            // Sorted so that two scenes with one name keep one order between launches.
            for eid in states.keys.filter({ Self.isSceneOrScript($0) && !seenSceneEntityIds.contains($0) }).sorted() {
                guard let st = states[eid], st.isAvailable else { continue }
                appendScene(eid, st.attributes["friendly_name"]?.stringValue ?? eid)
            }
            synthesizedScenes.sort { $0.name < $1.name }
            return synthesizedScenes
        }
    }

    /// `cards` in the order their sources were read: registry devices first, then orphans by id.
    static func assembleHome(cards: [HACard], scenes: [HomeScene], roomNameOrder: [String: Int]) -> SynthesizedHome {
        var home = assembleHome(
            devices: cards.map(\.device),
            readings: cards.compactMap(\.device.environmentReading),
            scenes: scenes,
            roomNameOrder: roomNameOrder
        )
        for card in cards {
            home.deviceIdentities[card.device.id] = card.identity
            if !card.facets.isEmpty { home.deviceFacets[card.device.id] = card.facets }
        }
        return home
    }

    /// Reconciles virtual light-group cards against their visible member lights: if every member is
    /// offline, the group card cannot actually turn anything on and becomes offline/off; if every
    /// online member is off while the group still claims on, the group's power state clears to off.
    public static func reconcileLightGroups(_ home: inout SynthesizedHome) {
        var groups = LightGroups(home)
        groups.reconcile(&home)
    }

    /// Keep the reported group separately from its displayed state. When the last off member
    /// turns back on the group's original power claim becomes visible again.
    struct LightGroups: Sendable {
        private var members: [Int: [Int]] = [:]
        private var owners: [Int: Int] = [:]
        private var reported: [Int: SmartDevice] = [:]
        private var nested = false

        init(_ home: SynthesizedHome) {
            guard !home.lightGroupOwners.isEmpty else { return }
            var byID: [String: [Int]] = [:]
            for (i, device) in home.devices.enumerated() {
                if let id = home.lightGroupOwners[device.id] { byID[id, default: []].append(i) }
            }
            for (i, device) in home.devices.enumerated() {
                guard let indices = byID[device.id] else { continue }
                members[i] = indices
                reported[i] = device
                for index in indices { owners[index] = i }
                if home.lightGroupOwners[device.id] != nil { nested = true }
            }
        }

        @discardableResult
        mutating func reconcile(_ home: inout SynthesizedHome, changed: [Int]? = nil) -> [Int] {
            guard !members.isEmpty else { return [] }
            var affected = Set<Int>()
            if let changed {
                for i in changed {
                    if let owner = owners[i] { affected.insert(owner) }
                    if members[i] != nil {
                        reported[i] = home.devices[i]
                        affected.insert(i)
                    }
                }
                guard !affected.isEmpty else { return [] }
            }
            // Nested groups read each other in panel order. Replay that order from raw claims.
            let groups = changed == nil || nested ? members.keys.sorted() : Array(affected)
            if changed != nil {
                for i in groups { home.devices[i] = reported[i]! }
            }
            for i in groups {
                let states: [(isOnline: Bool, isOn: Bool)] = members[i]!.compactMap { index in
                    let member = home.devices[index]
                    guard case .light(let light) = member.kind else { return nil }
                    return (member.isOnline, light.isOn)
                }
                reconcileLightGroupDevice(&home.devices[i], memberStates: states)
            }
            return groups
        }
    }

    /// What a light group's members say about the group card.
    enum LightGroupVerdict {
        case keep
        case off
        case offlineAndOff
    }

    static func lightGroupVerdict(memberStates: [(isOnline: Bool, isOn: Bool)]) -> LightGroupVerdict {
        guard !memberStates.isEmpty else { return .keep }
        if memberStates.allSatisfy({ !$0.isOnline }) { return .offlineAndOff }
        return memberStates.filter(\.isOnline).allSatisfy({ !$0.isOn }) ? .off : .keep
    }

    static func reconcileLightGroupDevice(
        _ groupDevice: inout SmartDevice,
        memberStates: [(isOnline: Bool, isOn: Bool)]
    ) {
        let verdict = lightGroupVerdict(memberStates: memberStates)
        guard verdict != .keep else { return }
        if verdict == .offlineAndOff { groupDevice.isOnline = false }
        if case .light(var spec) = groupDevice.kind, spec.isOn {
            spec.isOn = false
            groupDevice.kind = .light(spec)
        }
    }

    private static func sourceIdentity(
        device: SmartDevice,
        registry: HADeviceEntry?,
        entities: [HAEntityEntry]
    ) -> DeviceSourceIdentity {
        var rawDidValues: [String] = []
        var rawMacValues: [String] = []
        if let registry {
            for pair in registry.identifiers ?? [] where pair.count >= 2 {
                let domain = pair[0].lowercased()
                if domain.contains("xiaomi") || domain == "miio" || domain == "miot" {
                    rawDidValues.append(pair[1])
                } else if domain == "mac" {
                    rawMacValues.append(pair[1])
                }
            }
            for pair in registry.connections ?? [] where pair.count >= 2 && pair[0].lowercased() == "mac" {
                rawMacValues.append(pair[1])
            }
        }
        let uniqueIds = entities.compactMap(\.unique_id)
        rawDidValues.append(contentsOf: uniqueIds)
        return DeviceSourceIdentity(
            dids: DeviceIdentityNormalizer.didCandidates(from: rawDidValues),
            macAddresses: rawMacValues.compactMap { DeviceIdentityNormalizer.macAddress(from: $0) },
            uniqueIds: uniqueIds,
            model: device.model,
            name: device.name,
            roomName: device.roomName,
            kindTag: device.kind.tag
        )
    }

    /// Provider order for rooms (HA area registry, Mi Home room list) — no built-in name weights (#36).
    static func roomNameOrder(from rawNames: [String]) -> [String: Int] {
        var order: [String: Int] = [:]
        for (idx, rawName) in rawNames.enumerated() {
            let name = normalizeRoomName(rawName)
            if order[name] == nil { order[name] = idx }
        }
        return order
    }

    /// Shared tail of every backend's synthesis: derive the room list and apply the panel sort order.
    /// `roomNameOrder` comes from the provider's own room list; rooms missing from it keep their
    /// first-seen order after the provider rooms (#36).
    static func assembleHome(
        devices smartDevices: [SmartDevice],
        readings envReadings: [EnvironmentReading],
        scenes synthesizedScenes: [HomeScene],
        roomNameOrder: [String: Int] = [:]
    ) -> SynthesizedHome {
        var firstSeen: [String: Int] = [:]
        for d in smartDevices where firstSeen[d.roomName] == nil {
            firstSeen[d.roomName] = firstSeen.count
        }
        for reading in envReadings where firstSeen[reading.roomName] == nil {
            firstSeen[reading.roomName] = firstSeen.count
        }
        let fallbackBase = roomNameOrder.count + 1
        let roomOrder: (String) -> Int = { name in
            roomNameOrder[name] ?? (fallbackBase + (firstSeen[name] ?? 999))
        }

        // Build deduplicated room list from active smartDevices
        var roomDict: [String: RoomArea] = [:]
        for d in smartDevices {
            if roomDict[d.roomId] == nil {
                roomDict[d.roomId] = RoomArea(
                    id: d.roomId,
                    name: d.roomName,
                    sortOrder: roomOrder(d.roomName)
                )
            }
        }
        let sortedRooms = roomDict.values.sorted {
            if $0.sortOrder != $1.sortOrder { return $0.sortOrder < $1.sortOrder }
            if $0.name != $1.name { return $0.name < $1.name }
            return $0.id < $1.id
        }

        // Sort devices: Online first -> Kind priority -> Room order -> Name
        let sortedDevices = smartDevices.sorted { a, b in
            if a.isOnline != b.isOnline { return a.isOnline && !b.isOnline }
            let pa = kindPriority(a.kind)
            let pb = kindPriority(b.kind)
            if pa != pb { return pa < pb }
            let ra = roomOrder(a.roomName)
            let rb = roomOrder(b.roomName)
            if ra != rb { return ra < rb }
            return a.name < b.name
        }

        var readingPriorityById: [String: Int] = [:]
        for d in smartDevices {
            readingPriorityById[d.id] = d.kind.environmentReadingPriority
        }
        let sortedReadings = envReadings.sorted { a, b in
            let pa = readingPriorityById[a.id] ?? 0
            let pb = readingPriorityById[b.id] ?? 0
            if pa != pb { return pa < pb }
            let ra = roomOrder(a.roomName)
            let rb = roomOrder(b.roomName)
            if ra != rb { return ra < rb }
            return a.label < b.label
        }

        return SynthesizedHome(
            rooms: sortedRooms,
            devices: sortedDevices,
            environmentReadings: sortedReadings,
            scenes: synthesizedScenes
        )
    }

    private static func sceneSymbol(for name: String) -> String {
        if name.contains("观影") || name.contains("影院") || name.contains("电视") { return "tv.fill" }
        if name.contains("睡眠") || name.contains("晚安") || name.contains("夜") { return "moon.stars.fill" }
        if name.contains("离家") || name.contains("外出") { return "figure.walk.departure" }
        if name.contains("回家") || name.contains("欢迎") { return "house.fill" }
        if name.contains("阅读") || name.contains("工作") { return "book.fill" }
        return "sparkles"
    }

    // MARK: - Device Builders

    private static func auxiliaryEntities(
        for cover: HAEntityEntry,
        allCovers: [HAEntityEntry],
        nonCoverEntities: [HAEntityEntry],
        states: [String: HAEntityState]
    ) -> [HAEntityEntry] {
        let coverTokensById: [String: Set<String>] = Dictionary(
            allCovers.map { entry in
                let stem = entry.entity_id.dropFirst("cover.".count).lowercased()
                let tokens = Set(stem.split(separator: "_").map(String.init))
                return (entry.entity_id, tokens)
            },
            uniquingKeysWith: { first, _ in first }
        )
        let commonTokens: Set<String> = coverTokensById.values.reduce(into: coverTokensById.values.first ?? []) { acc, next in
            acc.formIntersection(next)
        }
        let uniqueCoverTokens: [String: Set<String>] = coverTokensById.mapValues { $0.subtracting(commonTokens) }

        func matches(_ candidateCover: HAEntityEntry, aux: HAEntityEntry) -> Bool {
            let coverStem = candidateCover.entity_id.dropFirst("cover.".count).lowercased()
            let auxStem = (aux.entity_id.split(separator: ".", maxSplits: 1).last ?? "").lowercased()
            if !coverStem.isEmpty, auxStem.contains(coverStem) {
                return true
            }
            if let distinguishing = uniqueCoverTokens[candidateCover.entity_id], !distinguishing.isEmpty {
                let auxTokens = Set(auxStem.split(separator: "_").map(String.init))
                if distinguishing.isSubset(of: auxTokens) {
                    return true
                }
            }
            if let coverUid = candidateCover.unique_id?.lowercased(), !coverUid.isEmpty,
               let auxUid = aux.unique_id?.lowercased(), !auxUid.isEmpty,
               auxUid.contains(coverUid) || coverUid.contains(auxUid) {
                return true
            }
            let coverLabel = (
                candidateCover.name
                ?? states[candidateCover.entity_id]?.attributes["friendly_name"]?.stringValue
                ?? candidateCover.original_name
            )?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
            let auxLabel = (
                aux.name
                ?? states[aux.entity_id]?.attributes["friendly_name"]?.stringValue
                ?? aux.original_name
            )?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
            if !coverLabel.isEmpty, !auxLabel.isEmpty, auxLabel.contains(coverLabel) {
                return true
            }
            return false
        }

        let batteryCount = nonCoverEntities.filter { entity in
            guard entity.entity_id.hasPrefix("sensor.") else { return false }
            if let deviceClass = states[entity.entity_id]?.attributes["device_class"]?.stringValue {
                return deviceClass == "battery"
            }
            return entity.entity_id.contains("battery_level")
        }.count

        var matched: [HAEntityEntry] = []
        var shared: [HAEntityEntry] = []
        for aux in nonCoverEntities {
            let matchingCovers = allCovers.filter { matches($0, aux: aux) }
            if matchingCovers.count == 1 {
                if matchingCovers[0].entity_id == cover.entity_id {
                    matched.append(aux)
                }
                continue
            }
            if matchingCovers.contains(where: { $0.entity_id == cover.entity_id }) {
                matched.append(aux)
                continue
            }
            if matchingCovers.isEmpty {
                let isBattery = aux.entity_id.hasPrefix("sensor.")
                    && (states[aux.entity_id]?.attributes["device_class"]?.stringValue == "battery"
                        || aux.entity_id.contains("battery_level"))
                if isBattery && batteryCount > 1 {
                    continue
                }
                shared.append(aux)
            }
        }
        return matched + shared
    }

    private static func applyingSafetyObservations(
        _ built: SmartDevice?,
        deviceId: String,
        name: String,
        roomId: String,
        roomName: String,
        model: String,
        entities: [HAEntityEntry],
        states: [String: HAEntityState]
    ) -> SmartDevice? {
        let observations = safetyObservations(deviceId: deviceId, entities: entities, states: states)
        if var built {
            guard case .sensor(var spec) = built.kind else {
                // An alarm row on another kind of card (a valve's gas row) still alerts by entity;
                // the card keeps its own state.
                built.auxiliarySafetyObservations = observations
                return built
            }
            spec.observations = observations
            built.kind = .sensor(spec)
            return built
        }
        let safetyEntities = entities.filter { safetyKind(of: $0, states: states) != nil }
        guard !safetyEntities.isEmpty else { return nil }
        // A safety sensor keeps its card while offline so its starred offline alert can fire (#199).
        let isOnline = safetyEntities.contains { states[$0.entity_id]?.isAvailable == true }
        return SmartDevice(
            id: deviceId,
            name: name,
            roomId: roomId,
            roomName: roomName,
            model: model,
            isOnline: isOnline,
            kind: .sensor(SensorSpec(observations: observations))
        )
    }

    private static func safetyObservations(
        deviceId: String,
        entities: [HAEntityEntry],
        states: [String: HAEntityState]
    ) -> [SensorObservation] {
        var observations: [SensorObservation] = []
        for entity in entities {
            guard let kind = safetyKind(of: entity, states: states),
                  let state = states[entity.entity_id] else { continue }
            let alarming: Bool
            switch state.state.lowercased() {
            case "on": alarming = true
            case "off": alarming = false
            default: continue
            }
            observations.append(SensorObservation(
                sourceId: "\(deviceId)#\(entity.entity_id)",
                kind: kind,
                alarming: alarming,
                reportedAt: state.lastChanged
            ))
        }
        return observations
    }

    private static func safetyKind(
        of entity: HAEntityEntry,
        states: [String: HAEntityState]
    ) -> SensorAlertKind? {
        guard entity.entity_id.hasPrefix("binary_sensor.") else { return nil }
        if entity.disabled_by != nil || entity.hidden_by != nil { return nil }
        switch entity.entity_category?.lowercased() {
        case "config", "diagnostic":
            return nil
        default:
            break
        }
        return safetyKind(deviceClass: states[entity.entity_id]?.attributes["device_class"]?.stringValue)
    }

    private static func safetyKind(deviceClass: String?) -> SensorAlertKind? {
        switch deviceClass?.lowercased() {
        case "moisture": .leak
        case "smoke": .smoke
        case "gas": .gas
        case "door", "window", "opening", "garage_door": .contact
        case "motion", "occupancy", "presence": .motion
        default: nil
        }
    }

    private static func buildSmartDevice(
        deviceId: String,
        name: String,
        deviceNames: [String]? = nil,
        roomId: String,
        roomName: String,
        model: String,
        manufacturer: String? = nil,
        identifiers: [[String]]? = nil,
        entities: [HAEntityEntry],
        states: [String: HAEntityState],
        claimed: inout Set<String>
    ) -> SmartDevice? {
        let eids = entities.map(\.entity_id)

        func makeDevice(isOnline: Bool, kind: DeviceKind) -> SmartDevice {
            SmartDevice(id: deviceId, name: name, roomId: roomId, roomName: roomName, model: model, isOnline: isOnline, kind: kind)
        }

        func sensorId(deviceClass: String, fallbackTokens: [String], strictDeviceClass: Bool = false) -> String? {
            eids.first { eid in
                guard eid.hasPrefix("sensor.") else { return false }
                if let dc = states[eid]?.attributes["device_class"]?.stringValue {
                    if dc == deviceClass { return true }
                    if strictDeviceClass { return false }
                }
                return fallbackTokens.contains { eid.contains($0) }
            }
        }

        // Prefer the integration's stable translation key; keep the entity-id substring as the
        // fallback for older fixtures and integrations that do not publish one (#307).
        func entityId(prefix: String, translationKeys: [String], legacyContains token: String) -> String? {
            for entity in entities where entity.entity_id.hasPrefix(prefix) {
                if let key = entity.translation_key, translationKeys.contains(key) {
                    return entity.entity_id
                }
            }
            return eids.first { $0.hasPrefix(prefix) && $0.contains(token) }
        }

        // 1. Climate (AC / Baseboard Heater)
        if let climateId = eids.first(where: { $0.hasPrefix("climate.") }),
           let st = states[climateId] {
            claimed.insert(climateId)
            return makeDevice(isOnline: st.isAvailable, kind: .climate(parseClimateSpec(entityId: climateId, state: st)))
        }

        // 2. Primary Light (excluding indicator lights)
        let primaryLights = entities.filter {
            $0.entity_id.hasPrefix("light.") && $0.entity_category != "config" && !$0.entity_id.hasSuffix("_indicator_light")
        }
        if let lightEnt = primaryLights.first, let st = states[lightEnt.entity_id] {
            claimed.insert(lightEnt.entity_id)
            let briPct = st.attributes["brightness"]?.doubleValue.flatMap { Self.roundedInt($0 / 255.0 * 100.0).map { max(1, min(100, $0)) } }
            let kelvinBounds = MiotSynthesizer.normalizedKelvinBounds(
                rawMin: st.attributes["min_color_temp_kelvin"]?.doubleValue,
                rawMax: st.attributes["max_color_temp_kelvin"]?.doubleValue
            )
            let writable = Self.haLightWritability(st.attributes)
            return makeDevice(isOnline: st.isAvailable, kind: .light(LightSpec(
                entityId: lightEnt.entity_id,
                isOn: st.state == "on",
                brightnessPercent: briPct,
                colorTempKelvin: st.attributes["color_temp_kelvin"]?.intValue,
                minKelvin: kelvinBounds.min,
                maxKelvin: kelvinBounds.max,
                currentEffect: st.attributes["effect"]?.stringValue,
                availableEffects: st.attributes["effect_list"]?.stringArrayValue ?? [],
                brightnessWritable: writable.brightness,
                colorWritable: writable.colorTemperature
            )))
        }

        // 3. Fan & Air Purifier
        if let fanId = eids.first(where: { $0.hasPrefix("fan.") }), let st = states[fanId] {
            let pm25Id = sensorId(deviceClass: "pm25", fallbackTokens: ["pm2_5", "pm25"])
            let aqId = sensorId(deviceClass: "aqi", fallbackTokens: ["air_quality"])
            let fanTempId = sensorId(deviceClass: "temperature", fallbackTokens: ["temperature"])
            let fanHumId = sensorId(deviceClass: "humidity", fallbackTokens: ["humidity"])
            let filterId = entities.first {
                $0.entity_id.hasPrefix("sensor.") && ($0.translation_key == "filter_life_remaining" || $0.entity_id.contains("filter_life"))
            }?.entity_id

            let pm25 = pm25Id.flatMap { states[$0] }.flatMap { $0.isAvailable ? Double($0.state).flatMap(Self.roundedInt) : nil }
                ?? st.attributes["pm25"]?.intValue
            let aq = aqId.flatMap { states[$0] }.flatMap { $0.isAvailable ? $0.state : nil }
                ?? st.attributes["air_quality"]?.stringValue
            let temp = fanTempId.flatMap { states[$0] }.flatMap { $0.isAvailable ? Double($0.state) : nil }
                ?? st.attributes["temperature"]?.doubleValue
            let hum = fanHumId.flatMap { states[$0] }.flatMap { $0.isAvailable ? Double($0.state) : nil }
                ?? st.attributes["humidity"]?.doubleValue
            let filterLife = filterId.flatMap { states[$0] }.flatMap { $0.isAvailable ? Double($0.state).flatMap(Self.roundedInt) : nil }
                ?? st.attributes["filter_life_remaining"]?.intValue

            for id in [fanId, pm25Id, aqId, fanTempId, fanHumId, filterId].compactMap({ $0 }) { claimed.insert(id) }
            return makeDevice(isOnline: st.isAvailable, kind: .fan(FanSpec(
                entityId: fanId,
                isOn: st.state == "on",
                percentage: st.attributes["percentage"]?.intValue,
                presetMode: st.attributes["preset_mode"]?.stringValue,
                availablePresetModes: st.attributes["preset_modes"]?.stringArrayValue ?? [],
                isOscillating: st.attributes["oscillating"]?.boolValue,
                pm25Density: pm25,
                airQuality: aq,
                temperature: temp,
                humidity: hum,
                filterLifePercent: filterLife
            )))
        }

        // 4. Humidifier (#307)
        if let humId = eids.first(where: { $0.hasPrefix("humidifier.") }), let st = states[humId] {
            let features = st.attributes["supported_features"]?.intValue
            let modes = st.attributes["available_modes"]?.stringArrayValue ?? []
            let target = (st.attributes["target_humidity"]?.doubleValue ?? st.attributes["humidity"]?.doubleValue).flatMap(Self.roundedInt)
            let humiditySensorId = sensorId(deviceClass: "humidity", fallbackTokens: [], strictDeviceClass: true)
            let rawCurrent = st.attributes["current_humidity"]?.doubleValue
                ?? humiditySensorId.flatMap { states[$0] }.flatMap { $0.isAvailable ? Double($0.state) : nil }
            for id in [humId, humiditySensorId].compactMap({ $0 }) { claimed.insert(id) }
            return makeDevice(isOnline: st.isAvailable, kind: .humidifier(HumidifierSpec(
                entityId: humId,
                isOn: st.state == "on",
                currentMode: st.attributes["mode"]?.stringValue,
                availableModes: modes,
                // HumidifierEntityFeature has a single bit, MODES = 1; target humidity is a base
                // capability with no bit of its own (#712).
                modeWritable: !modes.isEmpty && (features.map { $0 & 1 != 0 } ?? true),
                targetHumidity: target,
                minHumidity: st.attributes["min_humidity"]?.intValue ?? 0,
                maxHumidity: st.attributes["max_humidity"]?.intValue ?? 100,
                step: max(1, st.attributes["target_humidity_step"]?.intValue ?? 1),
                humidityWritable: target != nil,
                currentHumidity: rawCurrent?.isFinite == true ? rawCurrent : nil,
                powerWritable: true
            )))
        }

        // 5. Water heater (#307) reuses the shared appliance card.
        if let waterHeaterId = eids.first(where: { $0.hasPrefix("water_heater.") }), let st = states[waterHeaterId] {
            let modes = st.attributes["operation_list"]?.stringArrayValue ?? []
            let target = st.attributes["temperature"]?.doubleValue
            let features = st.attributes["supported_features"]?.intValue
            let temperatureSensorId = sensorId(deviceClass: "temperature", fallbackTokens: [], strictDeviceClass: true)
            let current = st.attributes["current_temperature"]?.doubleValue
                ?? temperatureSensorId.flatMap { states[$0] }.flatMap { $0.isAvailable ? Double($0.state) : nil }
            claimed.insert(waterHeaterId)
            if let temperatureSensorId, current != nil { claimed.insert(temperatureSensorId) }
            return makeDevice(isOnline: st.isAvailable, kind: .appliance(ApplianceSpec(
                entityId: waterHeaterId,
                isOn: st.isAvailable && st.state != "off",
                powerPresent: true,
                // WaterHeaterEntityFeature.ON_OFF = 8: without it Home Assistant refuses turn_on/turn_off.
                powerWritable: features.map { $0 & 8 != 0 } ?? true,
                currentMode: st.attributes["operation_mode"]?.stringValue,
                availableModes: modes,
                modeWritable: !modes.isEmpty,
                targetTemperature: target,
                currentTemperature: current,
                minTemp: st.attributes["min_temp"]?.doubleValue ?? 30,
                maxTemp: st.attributes["max_temp"]?.doubleValue ?? 60,
                step: st.attributes["target_temp_step"]?.doubleValue ?? 1,
                temperatureWritable: target != nil,
                powerEntityId: waterHeaterId,
                modeEntityId: waterHeaterId,
                temperatureEntityId: waterHeaterId,
                symbolName: "water.waves",
                heats: true
            )))
        }

        // 6. Vacuum
        if let vacId = eids.first(where: { $0.hasPrefix("vacuum.") }), let st = states[vacId] {
            let batId = sensorId(deviceClass: "battery", fallbackTokens: ["battery_level"])
            let bat = batId.flatMap { states[$0]?.state }.flatMap { Self.roundedInt(Double($0) ?? -1) ?? -1 }
            let modeId = eids.first(where: { $0.hasPrefix("select.") && $0.contains("mode") })
            let modeState = modeId.flatMap { states[$0] }
            for id in [vacId, batId, modeId].compactMap({ $0 }) { claimed.insert(id) }
            return makeDevice(isOnline: st.isAvailable, kind: .vacuum(VacuumSpec(
                entityId: vacId,
                status: st.state,
                battery: (bat ?? -1) >= 0 ? bat : nil,
                modeEntityId: modeId,
                currentMode: (modeState?.isAvailable == true) ? modeState?.state : nil,
                availableModes: modeState?.attributes["options"]?.stringArrayValue ?? []
            )))
        }

        // 5. Smart Refrigerator (midjd6.fridge.*)
        if model.contains("fridge") || eids.contains(where: { $0.contains("midjd6") }) {
            let modeId = eids.first(where: { $0.hasPrefix("select.") && $0.contains("mode") })
            let modeSt = modeId.flatMap { states[$0] }
            let fridgeTempId = entityId(prefix: "sensor.", translationKeys: ["temperature_p_3"], legacyContains: "temperature_p_3")
            let freezerTempId = entityId(prefix: "sensor.", translationKeys: ["temperature_p_4"], legacyContains: "temperature_p_4")
            let fridgeTargetId = entityId(prefix: "number.", translationKeys: ["target_temperature_p_3"], legacyContains: "target_temperature_p_3")
            let freezerTargetId = entityId(prefix: "number.", translationKeys: ["target_temperature_p_4"], legacyContains: "target_temperature_p_4")
            let fCur = fridgeTempId.flatMap { states[$0]?.state }.flatMap(Double.init)
            let zCur = freezerTempId.flatMap { states[$0]?.state }.flatMap(Double.init)
            let rawFridgeTarget = fridgeTargetId.flatMap { states[$0]?.state }.flatMap(Double.init)
            let rawFreezerTarget = freezerTargetId.flatMap { states[$0]?.state }.flatMap(Double.init)
            for id in [modeId, fridgeTempId, freezerTempId, fridgeTargetId, freezerTargetId].compactMap({ $0 }) { claimed.insert(id) }
            return makeDevice(isOnline: (modeSt?.isAvailable == true) || (fCur != nil), kind: .fridge(FridgeSpec(
                modeEntityId: modeId,
                currentMode: modeSt?.state ?? "手动",
                availableModes: modeSt?.attributes["options"]?.stringArrayValue ?? ["手动", "智能", "速冷", "速冻", "假日"],
                fridgeCurrentTemp: fCur,
                fridgeTargetTemp: rawFridgeTarget ?? 4,
                fridgeTargetEntityId: fridgeTargetId,
                freezerCurrentTemp: zCur,
                freezerTargetTemp: rawFreezerTarget ?? -18,
                freezerTargetEntityId: freezerTargetId,
                fridgeTargetPresent: rawFridgeTarget != nil,
                freezerTargetPresent: rawFreezerTarget != nil
            )))
        }

        // 5b. Smart Camera (camera.* or camera model with control switches)
        let cameraEntityId = eids.first(where: { $0.hasPrefix("camera.") })
        let isCameraModel = model.contains("camera") || model.contains("cateye") || model.contains("doorbell")
        if cameraEntityId != nil || isCameraModel {
            let powerSwitchId = eids.first { eid in
                guard eid.hasPrefix("switch.") else { return false }
                let lower = eid.lowercased()
                return !["motion", "indicator", "watermark", "wdr", "tracking", "distortion"].contains { lower.contains($0) }
            }
            let camSt = cameraEntityId.flatMap { states[$0] }
            let powerSt = powerSwitchId.flatMap { states[$0] }
            if let primarySt = camSt ?? powerSt {
                let targetEntityId = powerSwitchId ?? cameraEntityId ?? deviceId
                let isOn = powerSt.map { $0.state == "on" } ?? camSt.map { $0.state != "off" } ?? false
                let motionSw = eids.first { $0.hasPrefix("switch.") && $0.lowercased().contains("motion") }
                let motionEntityId = motionSw ?? (camSt?.attributes["motion_detection"]?.boolValue != nil && cameraEntityId != nil ? "\(cameraEntityId!)#motion" : nil)
                let isMotionOn = motionSw.flatMap { id -> Bool? in
                    guard let state = states[id], state.isAvailable else { return nil }
                    return state.state == "on"
                } ?? camSt?.attributes["motion_detection"]?.boolValue
                let nightSelectId = eids.first {
                    $0.hasPrefix("select.") && ($0.lowercased().contains("night") || $0.lowercased().contains("ir_mode"))
                }
                let nightSt = nightSelectId.flatMap { states[$0] }
                let controlEntityId = nightSelectId != nil ? "\(targetEntityId)|\(nightSelectId!)" : targetEntityId
                let snapshotPath = camSt?.attributes["entity_picture"]?.stringValue
                    ?? camSt?.attributes["access_token"]?.stringValue.flatMap { token in
                        cameraEntityId.map { "/api/camera_proxy/\($0)?token=\(token)" }
                    }
                // CameraEntityFeature.ON_OFF = 1: a stream-only camera entity cannot be put to sleep.
                let cameraFeatures = powerSwitchId == nil ? camSt?.attributes["supported_features"]?.intValue : nil
                for id in [cameraEntityId, powerSwitchId, motionSw, nightSelectId].compactMap({ $0 }) { claimed.insert(id) }
                return makeDevice(isOnline: primarySt.isAvailable, kind: .camera(CameraSpec(
                    entityId: controlEntityId,
                    isOn: isOn,
                    nightShot: (nightSt?.isAvailable == true) ? nightSt?.state : nil,
                    availableNightShots: nightSt?.attributes["options"]?.stringArrayValue ?? [],
                    motionDetectionEntityId: motionEntityId,
                    isMotionDetectionOn: isMotionOn,
                    streamEntityId: cameraEntityId,
                    snapshotPath: snapshotPath,
                    powerWritable: cameraFeatures.map { $0 & 1 != 0 } ?? true
                )))
            }
        }

        let tempId = sensorId(deviceClass: "temperature", fallbackTokens: ["temperature"], strictDeviceClass: true)
        let humId = sensorId(deviceClass: "humidity", fallbackTokens: ["humidity"], strictDeviceClass: true)
        let batId = sensorId(deviceClass: "battery", fallbackTokens: ["battery_level"], strictDeviceClass: true)

        // 5c. Cover (curtain, blind, window opener, garage door / gate, #280)
        if let coverEnt = entities.first(where: {
            $0.entity_id.hasPrefix("cover.") && $0.entity_category != "config" && $0.entity_category != "diagnostic" && states[$0.entity_id] != nil
        }), let st = states[coverEnt.entity_id] {
            let friendlyName = st.attributes["friendly_name"]?.stringValue ?? coverEnt.name ?? coverEnt.original_name ?? ""
            let subtype = CoverSubtype(haDeviceClass: st.attributes["device_class"]?.stringValue, name: (name.isEmpty || name == "智能设备") ? friendlyName : name)
            let rawPosition = st.attributes["current_position"]?.doubleValue.flatMap(Self.roundedInt).map { max(0, min(100, $0)) }
            let stateLower = st.state.lowercased()
            let positionPercent: Int? = rawPosition ?? (stateLower == "open" ? 100 : (stateLower == "closed" ? 0 : nil))
            let supportedFeatures = st.attributes["supported_features"]?.intValue
            let motion: CoverMotion = stateLower == "opening" ? .opening : (stateLower == "closing" ? .closing : .stopped)
            let batSt = batId.flatMap { states[$0] }
            let batteryPercent = (batSt?.isAvailable == true ? batSt.flatMap { Double($0.state).flatMap(Self.roundedInt) } : nil)
                ?? st.attributes["battery_level"]?.intValue ?? st.attributes["battery"]?.intValue
            for id in [coverEnt.entity_id, batId].compactMap({ $0 }) { claimed.insert(id) }
            return makeDevice(isOnline: st.isAvailable, kind: .cover(CoverSpec(
                entityId: coverEnt.entity_id,
                subtype: subtype,
                positionPercent: positionPercent,
                positionWritable: supportedFeatures.map { ($0 & 4) != 0 } ?? (rawPosition != nil),
                openDescription: supportedFeatures.map { ($0 & 1) != 0 ? "Open" : nil } ?? "Open",
                closeDescription: supportedFeatures.map { ($0 & 2) != 0 ? "Close" : nil } ?? "Close",
                pauseDescription: supportedFeatures.map { ($0 & 8) != 0 ? "Pause" : nil } ?? "Pause",
                batteryPercent: batteryPercent,
                motion: motion
            )))
        }

        // 5d. Valve (#307): a binary open/close card, never a position.
        if let valveEnt = entities.first(where: {
            $0.entity_id.hasPrefix("valve.") && $0.entity_category != "config" && $0.entity_category != "diagnostic"
        }), let st = states[valveEnt.entity_id] {
            let stateLower = st.state.lowercased()
            let features = st.attributes["supported_features"]?.intValue
            claimed.insert(valveEnt.entity_id)
            return makeDevice(isOnline: st.isAvailable, kind: .valve(ValveSpec(
                entityId: valveEnt.entity_id,
                isOpen: stateLower == "open" || stateLower == "opening",
                deviceClass: st.attributes["device_class"]?.stringValue,
                openWritable: features.map { $0 & 1 != 0 } ?? true,
                closeWritable: features.map { $0 & 2 != 0 } ?? true,
                motion: (stateLower == "opening" || stateLower == "closing") ? stateLower : nil
            )))
        }

        let primarySwitches = Self.haRankedPrimarySwitches(
            entities: entities, states: states, deviceNames: deviceNames ?? [name]
        )
        let outletSwitch = primarySwitches.first {
            (states[$0.entity_id]?.attributes["device_class"]?.stringValue ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "outlet"
        }
        // Companion switch.* entities (door relay, vendor power) must not hide lock.*.
        if Self.isLockModel(model) || eids.contains(where: { $0.hasPrefix("lock.") }) {
            let lockId = eids.first(where: { $0.hasPrefix("lock.") })
            let lockSt = lockId.flatMap { states[$0] }
            let batSt = batId.flatMap { states[$0] }
            for id in [lockId, batId].compactMap({ $0 }) { claimed.insert(id) }
            return makeDevice(
                isOnline: (lockSt?.isAvailable == true) || (batSt?.isAvailable == true),
                kind: .sensor(SensorSpec(battery: batSt.flatMap { Double($0.state).flatMap(Self.roundedInt) }, statusText: Self.haLockStatusText(lockSt)))
            )
        }
        if !primarySwitches.isEmpty
            && !eids.contains(where: { $0.hasPrefix("media_player.") })
            && (model.contains("plug") || eids.contains(where: { $0.hasPrefix("switch.cuco") })
                || outletSwitch != nil || (tempId == nil && humId == nil)) {
            guard let swId = primarySwitches.first?.entity_id,
                  let st = states[swId] else { return nil }
            let powerId = sensorId(deviceClass: "power", fallbackTokens: [], strictDeviceClass: true) ?? eids.first {
                guard $0.hasPrefix("sensor.") else { return false }
                let dc = states[$0]?.attributes["device_class"]?.stringValue ?? ""
                if ["energy", "power_factor", "apparent_power", "reactive_power"].contains(dc) { return false }
                if ["power_consumption", "power_factor", "apparent_power", "reactive_power"].contains(where: $0.contains) { return false }
                return $0.contains("electric_power") || $0.contains("power")
            }
            let energyId = sensorId(deviceClass: "energy", fallbackTokens: [], strictDeviceClass: true) ?? eids.first {
                guard $0.hasPrefix("sensor.") else { return false }
                let dc = states[$0]?.attributes["device_class"]?.stringValue ?? ""
                if ["power", "power_factor", "apparent_power", "reactive_power"].contains(dc) { return false }
                return $0.contains("power_consumption") || $0.contains("energy")
            }
            let lockId = Self.haChildLockSwitchEntityId(entities: entities, states: states)
            for id in [swId, powerId, energyId, lockId].compactMap({ $0 }) { claimed.insert(id) }
            return makeDevice(isOnline: st.isAvailable, kind: .plug(PlugSpec(
                switchEntityId: swId,
                isOn: st.state == "on",
                powerWatts: Self.haPowerWatts(from: powerId.flatMap { states[$0] }),
                energyKwh: Self.haEnergyKwh(from: energyId.flatMap { states[$0] }),
                childLockEntityId: lockId,
                isChildLocked: lockId.flatMap { states[$0]?.state == "on" } ?? false
            )))
        }

        // 7. Smart Speaker / TV (media_player.*)
        if let mediaId = eids.first(where: { $0.hasPrefix("media_player.") }), let st = states[mediaId] {
            let rawVol = st.attributes["volume_level"]?.doubleValue
            let volPct = rawVol.flatMap { Self.roundedInt($0 * 100.0) }.map { max(0, min(100, $0)) } ?? 0
            let features = st.attributes["supported_features"]?.intValue
            let volumeWritable = st.isAvailable && (features.map { ($0 & 4) != 0 } ?? (rawVol != nil))
            let volumePresent = rawVol != nil
            let supportsMute = features.map { ($0 & 8) != 0 } ?? (st.attributes["is_volume_muted"]?.boolValue != nil)
            let devClass = st.attributes["device_class"]?.stringValue ?? ""
            let muteSw = eids.first(where: { $0.hasPrefix("switch.") && $0.contains("mute") })
            let isMuted = muteSw.flatMap { states[$0]?.state == "on" } ?? st.attributes["is_volume_muted"]?.boolValue ?? false
            let muteSwitchEntityId = muteSw ?? (supportsMute ? "\(mediaId)#mute" : nil)
            let playback = st.isAvailable ? MediaPlaybackState.fromHomeAssistant(state: st.state, attributes: st.attributes, parseDate: HAHomeSnapshot.parseLastChanged) : nil

            if devClass == "tv" || model.lowercased().contains("tv") {
                let turnOnBtn = eids.first(where: { $0.hasPrefix("button.") && $0.contains("turn_on") })
                let remoteId = eids.first(where: { $0.hasPrefix("remote.") && states[$0]?.isAvailable == true })
                let remoteProfile = remoteId.map { id in
                    HARemoteProfile.infer(
                        platform: entities.first(where: { $0.entity_id == id })?.platform, manufacturer: manufacturer, model: model,
                        identifiers: identifiers, entityId: id, friendlyName: states[id]?.attributes["friendly_name"]?.stringValue ?? name
                    )
                } ?? .generic
                let rawState = st.state.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                let supportsPowerToggle = turnOnBtn != nil || features == nil || ((features ?? 0) & (128 | 256)) != 0 || rawState == "off" || rawState == "standby"
                for id in [mediaId, turnOnBtn, muteSw, remoteId].compactMap({ $0 }) { claimed.insert(id) }
                return makeDevice(isOnline: st.isAvailable, kind: .tv(TVSpec(
                    mediaEntityId: mediaId, state: st.state, volumePercent: volPct, isMuted: isMuted,
                    muteSwitchEntityId: muteSwitchEntityId, currentSource: st.attributes["source"]?.stringValue,
                    availableSources: st.attributes["source_list"]?.stringArrayValue ?? [], turnOnButtonId: turnOnBtn,
                    powerWritable: st.isAvailable && supportsPowerToggle, volumeWritable: volumeWritable,
                    volumePresent: volumePresent, playback: playback, remoteEntityId: remoteId,
                    remoteProfile: remoteProfile, supportsRemotePad: remoteId != nil
                )))
            } else {
                let sleepSw = eids.first(where: { $0.hasPrefix("switch.") && $0.contains("sleep_mode") })
                let ttsNotify = eids.first(where: { $0.hasPrefix("notify.") && $0.contains("play_text") })
                let dirNotify = eids.first(where: { $0.hasPrefix("notify.") && $0.contains("execute_text_directive") })
                let playMusicBtn = eids.first(where: { $0.hasPrefix("button.") && $0.contains("play_music") })
                let stopAlarmBtn = eids.first(where: { $0.hasPrefix("button.") && $0.contains("stop_alarm") })
                for id in [mediaId, muteSw, sleepSw, ttsNotify, dirNotify, playMusicBtn, stopAlarmBtn].compactMap({ $0 }) { claimed.insert(id) }
                return makeDevice(isOnline: st.isAvailable, kind: .speaker(SpeakerSpec(
                    mediaEntityId: mediaId, state: st.state, volumePercent: volPct, isMuted: isMuted,
                    muteSwitchEntityId: muteSwitchEntityId, sleepModeEntityId: sleepSw,
                    isSleepMode: sleepSw.flatMap { states[$0]?.state == "on" } ?? false,
                    ttsNotifyEntityId: ttsNotify, directiveNotifyEntityId: dirNotify,
                    playMusicButtonId: playMusicBtn, stopAlarmButtonId: stopAlarmBtn,
                    volumeWritable: volumeWritable, volumePresent: volumePresent, playback: playback
                )))
            }
        }

        if tempId != nil || humId != nil {
            let tempSt = tempId.flatMap { states[$0] }
            let humSt = humId.flatMap { states[$0] }
            let batSt = batId.flatMap { states[$0] }
            for id in [tempId, humId, batId].compactMap({ $0 }) { claimed.insert(id) }
            return makeDevice(
                isOnline: (tempSt?.isAvailable == true) || (humSt?.isAvailable == true),
                kind: .sensor(SensorSpec(
                    temperature: tempSt.flatMap { Double($0.state) },
                    humidity: humSt.flatMap { Double($0.state) },
                    battery: batSt.flatMap { Double($0.state).flatMap(Self.roundedInt) }
                ))
            )
        }

        // 9. Standalone Action Button (e.g. Home Assistant Wake on LAN button.* entities, #100)
        let primaryButtons = entities.filter { entity in
            guard entity.entity_id.hasPrefix("button."), entity.entity_category == nil else { return false }
            if let devClass = states[entity.entity_id]?.attributes["device_class"]?.stringValue,
               devClass == "restart" || devClass == "update" || devClass == "identify" { return false }
            return !Self.containsUnderscoreBoundedToken(entity.entity_id.dropFirst("button.".count), anyOf: Self.excludedButtonTokens)
        }
        if let btn = primaryButtons.first(where: { $0.entity_id.contains("wake_on_lan") }) ?? primaryButtons.first,
           let st = states[btn.entity_id] {
            claimed.insert(btn.entity_id)
            return makeDevice(isOnline: st.state != "unavailable", kind: .plug(PlugSpec(switchEntityId: btn.entity_id, isOn: false)))
        }

        return nil
    }

    /// `clock` and `block` contain the letters "lock" but are not door locks.
    static func isLockModel(_ model: String) -> Bool {
        let lower = model.lowercased()
        if lower.contains(".lock.") || lower.hasPrefix("lock.") || lower.hasSuffix(".lock") {
            return true
        }
        if lower.contains("clock") || lower.contains("block") {
            return false
        }
        return lower.contains("lock")
    }

    /// Home Assistant `lock.*` states. Unavailable, unknown, and unrecognized values stay neutral.
    static func haLockStatusText(_ state: HAEntityState?) -> String {
        guard let state, state.isAvailable else {
            return L10n.tr("锁状态未知", "Lock status unknown")
        }
        switch state.state.lowercased() {
        case "locked":
            return L10n.tr("已上锁", "Locked")
        case "unlocked", "open":
            return L10n.tr("已开锁", "Unlocked")
        case "locking":
            return L10n.tr("正在上锁", "Locking")
        case "unlocking":
            return L10n.tr("正在开锁", "Unlocking")
        case "jammed":
            return L10n.tr("门锁卡住", "Jammed")
        default:
            return L10n.tr("锁状态未知", "Lock status unknown")
        }
    }

    private static func haPowerWatts(from state: HAEntityState?) -> Double? {
        guard let state, state.isAvailable,
              let raw = Double(state.state), raw.isFinite, raw >= 0 else { return nil }
        let unit = (state.attributes["unit_of_measurement"]?.stringValue ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let scale: Double
        switch unit {
        case "mW": scale = 0.001
        case "MW": scale = 1_000_000
        case "GW": scale = 1_000_000_000
        default:
            switch unit.lowercased() {
            case "", "w", "watt", "watts": scale = 1
            case "milliwatt", "milliwatts": scale = 0.001
            case "kw", "kilowatt", "kilowatts": scale = 1000
            case "megawatt", "megawatts": scale = 1_000_000
            case "gw", "gigawatt", "gigawatts": scale = 1_000_000_000
            default: return nil
            }
        }
        let scaled = (raw * scale * 1_000_000).rounded() / 1_000_000
        return scaled.isFinite ? scaled : nil
    }

    private static func haEnergyKwh(from state: HAEntityState?) -> Double? {
        guard let state, state.isAvailable,
              let raw = Double(state.state), raw.isFinite, raw >= 0 else { return nil }
        let unit = (state.attributes["unit_of_measurement"]?.stringValue ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let scale: Double
        switch unit {
        case "mWh": scale = 0.000_001
        case "MWh": scale = 1000
        default:
            switch unit.lowercased() {
            case "", "kwh", "kilowatt-hour", "kilowatt-hours", "kw·h": scale = 1
            case "wh", "watt-hour", "watt-hours", "w·h": scale = 0.001
            case "milliwatt-hour", "milliwatt-hours": scale = 0.000_001
            case "megawatt-hour", "megawatt-hours": scale = 1000
            case "gwh", "gigawatt-hour", "gigawatt-hours": scale = 1_000_000
            case "j", "joule", "joules": scale = 1.0 / 3_600_000.0
            case "kj": scale = 1.0 / 3_600.0
            case "mj": scale = 1.0 / 3.6
            case "gj": scale = 1000.0 / 3.6
            default: return nil
            }
        }
        let scaled = (raw * scale * 1_000_000).rounded() / 1_000_000
        return scaled.isFinite ? scaled : nil
    }

    private static func parseClimateSpec(entityId: String, state st: HAEntityState) -> ClimateSpec {
        let isOn = st.isAvailable && st.state != "off"
        let modes = st.attributes["hvac_modes"]?.stringArrayValue ?? ["cool", "heat", "dry", "fan_only", "off"]
        let rawTarget = st.attributes["temperature"]?.doubleValue
            ?? st.attributes["target_temp_low"]?.doubleValue
        let target = rawTarget ?? 26.0
        let current = st.attributes["current_temperature"]?.doubleValue
        let minT = st.attributes["min_temp"]?.doubleValue ?? 16.0
        let maxT = st.attributes["max_temp"]?.doubleValue ?? 30.0
        let step = st.attributes["target_temp_step"]?.doubleValue ?? 1.0
        let fanMode = st.attributes["fan_mode"]?.stringValue
        let fanModes = st.attributes["fan_modes"]?.stringArrayValue ?? []
        let swingMode = st.attributes["swing_mode"]?.stringValue
        let swingModes = st.attributes["swing_modes"]?.stringArrayValue ?? []
        // ClimateEntityFeature.TARGET_TEMPERATURE = 1: range-only thermostats refuse a single target.
        let takesSingleTarget = st.attributes["supported_features"]?.intValue.map { $0 & 1 != 0 } ?? true

        return ClimateSpec(
            entityId: entityId,
            isOn: isOn,
            hvacMode: st.state,
            availableModes: modes,
            targetTemperature: target,
            currentTemperature: current,
            minTemp: minT,
            maxTemp: maxT,
            step: step,
            fanMode: fanMode,
            availableFanModes: fanModes,
            swingMode: swingMode,
            availableSwingModes: swingModes,
            temperatureWritable: st.isAvailable && rawTarget != nil && takesSingleTarget
        )
    }

    // MARK: - Naming & Normalization Helpers

    /// External numbers (HA attributes, sensor states) can be non-finite or exceed `Int`;
    /// converting them directly traps, so an unusable number degrades to "no reading".
    /// Home Assistant colour modes that dim (`onoff` is the only one that cannot).
    static let haBrightnessColorModes: Set<String> = [
        "brightness", "color_temp", "hs", "xy", "rgb", "rgbw", "rgbww", "white",
    ]
    /// Modes that accept `color_temp_kelvin`: `light.turn_on` emulates it on colour lights
    /// (`color_temperature_to_hs` / `color_temperature_to_rgbww`).
    static let haColorTemperatureColorModes: Set<String> = ["color_temp", "hs", "xy", "rgb", "rgbw", "rgbww"]

    /// Whether an HA light can dim and take a colour temperature. Mirrors
    /// `haLightCapabilityFlags` in `windows/src/core/homeAssistant.ts`; an entity that reports
    /// nothing either way stays writable, as before.
    static func haLightWritability(_ a: [String: JSONValue]) -> (brightness: Bool, colorTemperature: Bool) {
        let hasColorTempAttr = ["color_temp_kelvin", "min_color_temp_kelvin", "max_color_temp_kelvin",
                                "color_temp", "min_mireds", "max_mireds"]
            .contains { a[$0]?.doubleValue != nil }
        if case .array = a["supported_color_modes"] {
            let modes = (a["supported_color_modes"]?.stringArrayValue ?? [])
                .map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
            return (!haBrightnessColorModes.isDisjoint(with: modes),
                    !haColorTemperatureColorModes.isDisjoint(with: modes))
        }
        let colorMode = (a["color_mode"]?.stringValue ?? "").trimmingCharacters(in: .whitespaces).lowercased()
        if colorMode == "onoff" { return (false, false) }
        if !colorMode.isEmpty, colorMode != "unknown" {
            return (haBrightnessColorModes.contains(colorMode),
                    haColorTemperatureColorModes.contains(colorMode) || hasColorTempAttr)
        }
        let hasBrightness = a["brightness"]?.doubleValue != nil
        if let features = a["supported_features"]?.intValue {
            // Legacy bits: SUPPORT_BRIGHTNESS 1, SUPPORT_COLOR_TEMP 2, SUPPORT_COLOR 16, SUPPORT_WHITE_VALUE 128.
            return ((features & (1 | 2 | 16 | 128)) != 0 || hasBrightness || hasColorTempAttr,
                    (features & (2 | 16)) != 0 || hasColorTempAttr)
        }
        // Nothing advertised either way: keep the controls rather than hide them on a guess.
        return (true, true)
    }

    public static func roundedInt(_ value: Double) -> Int? {
        guard value.isFinite else { return nil }
        return Int(exactly: value.rounded())
    }

    public static func normalizeRoomName(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty || trimmed == "默认房间" { return "全屋" }
        return trimmed
    }

    static func normalizedRoomId(for roomName: String, fallback: String) -> String {
        if !fallback.isEmpty && fallback != "other" && !fallback.hasPrefix("mi_room_") {
            return fallback
        }
        switch roomName {
        case "客厅": return "ke_ting"
        case "书房": return "shu_fang"
        case "卧室": return "wo_shi"
        case "主卧": return "zhu_wo"
        case "次卧": return "ci_wo"
        case "小卧室": return "xiao_wo_shi"
        case "厨房": return "chu_fang"
        case "阳台": return "yang_tai"
        default: return fallback
        }
    }

    public static func cleanDeviceName(_ raw: String, roomName: String, model: String) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        // Strip verbose duplicate suffixes appended by Home Assistant entity naming
        for suffix in ["  灯", "  电暖器", "  风扇", "  音箱", "  电视", "  开关 开关", "  窗帘"] {
            if s.hasSuffix(suffix) {
                s = String(s.dropLast(suffix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        // Prefix generic ceiling light names with their room name for clarity
        if s == "吸顶灯" && roomName != "全屋" {
            return "\(roomName)吸顶灯"
        }
        // Shorten verbose official Xiaomi product model names for compact cards
        if s.hasPrefix("米家互联网对开门冰箱") {
            return "对开门冰箱"
        }
        if s.contains("直流变频循环扇") {
            return "变频循环扇"
        }
        if s.hasPrefix("米家踢脚线电暖器") {
            return "踢脚线电暖器"
        }
        if s.hasPrefix("Yeelight LED 彩光灯带") {
            return roomName != "全屋" ? "\(roomName)彩光灯带" : "彩光灯带"
        }
        return s
    }

    private static func kindPriority(_ kind: DeviceKind) -> Int {
        kind.tag.rank
    }

    private static let excludedSwitchTokens: [String] = [
        "physical_controls_locked", "physical_control_locked", "child_lock", "indicator", "mute",
        "sleep_mode", "countdown", "quick_countdown", "charging_protection", "charge_protection",
        "max_power_limit", "over_use_ele_alert", "power_limit", "cycle",
    ]

    private static let childLockSwitchTokens: [String] = [
        "physical_controls_locked", "physical_control_locked", "child_lock",
    ]

    private static let auxiliarySwitchLabelMarkers: [String] = [
        "倒计时", "充电保护", "最大功率限制", "过度用电提醒", "指示灯", "物理控制锁", "童锁",
        "勿扰", "循环任务", "countdown", "charging protection", "max power limit", "over-use",
        "overuse", "indicator", "physical control", "child lock", "status, true", "status,true",
        "状态，true", "状态, true", "状态,true",
    ]

    private static let mainSwitchLabels: Set<String> = [
        "开关", "開關", "插座", "主开关", "电源",
        "switch", "switch status", "outlet", "power",
    ]

    private static let mainSwitchTranslationKeys: Set<String> = [
        "switch", "switch.on", "switch_status", "outlet", "power",
    ]

    private static let mainSwitchObjectIdSuffixes: [String] = [
        "_switch", "_switch_status", "_outlet", "_power",
    ]

    private static func haObjectId(_ entityId: String) -> String {
        guard let dot = entityId.firstIndex(of: ".") else { return entityId.lowercased() }
        return String(entityId[entityId.index(after: dot)...]).lowercased()
    }

    private static func haNormalizedLower(_ raw: String?) -> String {
        (raw ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    private static func haNormalizedTranslationKey(_ raw: String) -> String {
        raw.replacingOccurrences(of: ".", with: "_").replacingOccurrences(of: "-", with: "_")
    }

    /// Strip a leading device name (e.g. `电热蚊香液 开关` → `开关`, `Countdown Plug` → `""`)
    /// so entity labels can be inspected without matching a user-chosen device name.
    private static func haStrippedSubLabel(_ raw: String, deviceNames: [String]) -> String {
        let label = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !label.isEmpty else { return "" }
        for dev in deviceNames {
            if let range = label.range(of: dev, options: [.caseInsensitive, .anchored]) {
                return String(label[range.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        return label
    }

    private static func haLabelHasAuxiliaryMarker(_ label: String) -> Bool {
        let lower = label.lowercased()
        return auxiliarySwitchLabelMarkers.contains { lower.contains($0) }
    }

    /// `xiaomi_home` encodes MIoT service/property pairs as `on_p_<siid>_<piid>`.
    private static func haXiaomiHomeOnPParts(_ text: String) -> (siid: Int, piid: Int)? {
        let parts = text.split(separator: "_").filter { !$0.isEmpty }
        guard parts.count >= 4,
              parts[parts.count - 4] == "on",
              parts[parts.count - 3] == "p" else { return nil }
        let siidText = parts[parts.count - 2]
        let piidText = parts[parts.count - 1]
        guard !siidText.isEmpty, !piidText.isEmpty,
              siidText.allSatisfy({ $0.isASCII && $0.isNumber }),
              piidText.allSatisfy({ $0.isASCII && $0.isNumber }),
              let siid = Int(siidText), let piid = Int(piidText),
              siid > 0, piid > 0 else { return nil }
        return (siid, piid)
    }

    private static func haIsNumberedOnSuffix(_ objectId: String) -> Bool {
        let parts = objectId.split(separator: "_").filter { !$0.isEmpty }
        guard parts.count >= 2, parts[parts.count - 2] == "on" else { return false }
        let last = parts[parts.count - 1]
        return !last.isEmpty && last.allSatisfy { $0.isASCII && $0.isNumber }
    }

    private static func haIsGenericOnOrStatusSuffix(_ objectId: String) -> Bool {
        objectId == "on" || objectId == "status"
            || objectId.hasSuffix("_on") || objectId.hasSuffix("_status")
    }

    private static func haSlugifyAscii(_ raw: String) -> String {
        var out = ""
        var prevUnderscore = false
        for scalar in raw.lowercased().unicodeScalars {
            if (scalar.value >= 97 && scalar.value <= 122) || (scalar.value >= 48 && scalar.value <= 57) {
                out.unicodeScalars.append(scalar)
                prevUnderscore = false
            } else if !out.isEmpty && !prevUnderscore {
                out.append("_")
                prevUnderscore = true
            }
        }
        while out.hasSuffix("_") { out.removeLast() }
        return out
    }

    /// Strip a leading slugified device name (e.g. `countdown_plug` → `""`,
    /// `countdown_plug_quick_countdown` → `quick_countdown`) so device-name words in
    /// `entity_id` do not trigger auxiliary switch exclusion.
    private static func haStrippedObjectId(_ objectId: String, deviceNameSlugs: [String]) -> String {
        for slug in deviceNameSlugs {
            if objectId == slug { return "" }
            if objectId.hasPrefix(slug + "_") {
                return String(objectId.dropFirst(slug.count + 1))
            }
        }
        return objectId
    }

    private static func haRankedPrimarySwitches(
        entities: [HAEntityEntry],
        states: [String: HAEntityState],
        deviceNames: [String]
    ) -> [HAEntityEntry] {
        let normalizedDeviceNames = Array(Set(
            deviceNames.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        )).sorted { $0.count > $1.count }
        let deviceNameLowers = Set(normalizedDeviceNames.map { $0.lowercased() })
        let deviceNameSlugs = Array(Set(
            normalizedDeviceNames.map(haSlugifyAscii).filter { !$0.isEmpty }
        )).sorted { $0.count > $1.count }
        var ranked: [(entry: HAEntityEntry, tier: Int, siid: Int, piid: Int, index: Int)] = []
        for (index, entity) in entities.enumerated() {
            guard entity.entity_id.hasPrefix("switch."),
                  entity.entity_category != "config", entity.entity_category != "diagnostic",
                  let entityState = states[entity.entity_id] else { continue }
            let deviceClass = (entityState.attributes["device_class"]?.stringValue ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let isOutlet = deviceClass == "outlet"
            let objectId = haObjectId(entity.entity_id)
            let strippedObjectId = haStrippedObjectId(objectId, deviceNameSlugs: deviceNameSlugs)
            let rawTranslationKey = haNormalizedLower(entity.translation_key)
            let normalizedTranslationKey = haNormalizedTranslationKey(rawTranslationKey)
            let originalRaw = entity.original_name ?? ""
            let originalLabel = haNormalizedLower(originalRaw)
            let strippedOriginal = haStrippedSubLabel(originalRaw, deviceNames: normalizedDeviceNames).lowercased()
            let friendlyRaw = entityState.attributes["friendly_name"]?.stringValue ?? ""
            let friendlyLabel = haNormalizedLower(friendlyRaw)
            let strippedFriendly = haStrippedSubLabel(friendlyRaw, deviceNames: normalizedDeviceNames).lowercased()
            let auxLabels = [strippedOriginal, strippedFriendly].filter { !$0.isEmpty }
            let mainByTranslationKey = mainSwitchTranslationKeys.contains(rawTranslationKey)
            let auxByTranslationKey = containsUnderscoreBoundedToken(normalizedTranslationKey[...], anyOf: excludedSwitchTokens)
            let auxByObjectId = containsUnderscoreBoundedToken(strippedObjectId[...], anyOf: excludedSwitchTokens)
            let auxByLabel = auxLabels.contains(where: haLabelHasAuxiliaryMarker)
            let auxByMetadata = auxByTranslationKey || auxByLabel
            if !isOutlet && (auxByMetadata || (auxByObjectId && !mainByTranslationKey)) { continue }

            let onP = haXiaomiHomeOnPParts(objectId) ?? haXiaomiHomeOnPParts(normalizedTranslationKey)
            let allLabels = [originalLabel, strippedOriginal, friendlyLabel, strippedFriendly].filter { !$0.isEmpty }
            let mainByObjectId = objectId == "switch" || objectId == "outlet" || objectId == "power"
                || mainSwitchObjectIdSuffixes.contains { objectId.hasSuffix($0) }
            let mainByLabel = auxLabels.contains { mainSwitchLabels.contains($0) }
                || allLabels.contains { deviceNameLowers.contains($0) }
            let explicitMain = mainByTranslationKey || mainByObjectId || mainByLabel
            let generic = haIsGenericOnOrStatusSuffix(objectId)
            let tier: Int
            if isOutlet {
                tier = 0
            } else if explicitMain && onP == nil {
                tier = 1
            } else if explicitMain {
                tier = 2
            } else if let onP {
                tier = onP.siid == 2 ? 3 : 4
            } else if !haIsNumberedOnSuffix(objectId) && !generic {
                tier = 5
            } else if generic {
                tier = 6
            } else {
                tier = 7
            }
            ranked.append((entity, tier, onP?.siid ?? Int.max, onP?.piid ?? Int.max, index))
        }
        return ranked.sorted { lhs, rhs in
            if lhs.tier != rhs.tier { return lhs.tier < rhs.tier }
            if lhs.siid != rhs.siid { return lhs.siid < rhs.siid }
            if lhs.piid != rhs.piid { return lhs.piid < rhs.piid }
            return lhs.index < rhs.index
        }.map { $0.entry }
    }

    private static func haChildLockSwitchEntityId(
        entities: [HAEntityEntry],
        states: [String: HAEntityState]
    ) -> String? {
        entities.first { entity in
            guard entity.entity_id.hasPrefix("switch."),
                  states[entity.entity_id] != nil else { return false }
            let objectId = haObjectId(entity.entity_id)
            if containsUnderscoreBoundedToken(objectId[...], anyOf: childLockSwitchTokens) { return true }
            let normalizedTranslationKey = haNormalizedTranslationKey(haNormalizedLower(entity.translation_key))
            return containsUnderscoreBoundedToken(normalizedTranslationKey[...], anyOf: childLockSwitchTokens)
        }?.entity_id
    }

    private static let excludedButtonTokens: [String] = [
        "reboot",
        "restart",
        "reset",
        "identify",
        "calibrate",
    ]

    static func containsUnderscoreBoundedToken(_ text: Substring, anyOf tokens: [String]) -> Bool {
        guard !text.isEmpty else { return false }
        for token in tokens {
            var searchStart = text.startIndex
            while let range = text[searchStart...].range(of: token) {
                let validStart = range.lowerBound == text.startIndex
                    || text[text.index(before: range.lowerBound)] == "_"
                let validEnd = range.upperBound == text.endIndex
                    || text[range.upperBound] == "_"
                if validStart && validEnd {
                    return true
                }
                guard range.lowerBound < text.endIndex else { break }
                searchStart = text.index(after: range.lowerBound)
            }
        }
        return false
    }
}

extension DeviceSynthesizer {
    /// The registry rows each card is built from: a device's rows belong to its card, or to every
    /// split cover track `<device>#<entity>` of it; an orphan row is its own card.
    static func haCardEntities(cardIds: Set<String>, entities: [HAEntityEntry]) -> [String: [HAEntityEntry]] {
        var cardsByDevice: [String: [String]] = [:]
        for id in cardIds {
            let deviceId = id.split(separator: "#", maxSplits: 1).first.map(String.init) ?? id
            cardsByDevice[deviceId, default: []].append(id)
        }
        var result: [String: [HAEntityEntry]] = [:]
        for entity in entities where !entity.entity_id.hasPrefix("scene.") && !entity.entity_id.hasPrefix("script.") {
            let owners = entity.device_id.flatMap { cardsByDevice[$0] }
                ?? (cardIds.contains(entity.entity_id) ? [entity.entity_id] : [])
            for owner in owners { result[owner, default: []].append(entity) }
        }
        // A card no row feeds is an entity the registry does not list, built from its state alone.
        for id in cardIds where result[id] == nil { result[id] = [HAEntityEntry(entity_id: id)] }
        return result
    }

    static func haCardReadKeys(for device: SmartDevice, entities: [HAEntityEntry], facets: [FacetControl]) -> Set<String> {
        Set(entities.map(\.entity_id) + device.referencedEntityIds + facets.flatMap(\.referencedEntityIds))
    }
}
