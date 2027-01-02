import Foundation

/// A change set describes exactly one step of HA synthesis, in the device order shared by both
/// homes. Keep the two identities alive, never the homes or a chain of previous changes.
struct HARevision: Sendable, Equatable {
    struct Changes: Sendable {
        var devices: [Int] = []
        var captures: [Int] = []
        var isEmpty: Bool { devices.isEmpty && captures.isEmpty }
    }

    private final class Identity: Sendable {}
    private let current: Identity?
    private let base: Identity?
    private let changes: Changes
    private let deviceBuffer: UInt

    /// Homes from other providers and copies edited outside synthesis have no known identity.
    init() {
        current = nil
        base = nil
        changes = Changes()
        deviceBuffer = 0
    }

    init(after previous: HARevision?, changes: Changes = Changes(), deviceBuffer: UInt) {
        current = Identity()
        base = previous?.current
        self.changes = changes
        self.deviceBuffer = deviceBuffer
    }

    func changes(since previous: HARevision, deviceBuffer: UInt, previousDeviceBuffer: UInt) -> Changes? {
        guard let previousID = previous.current else { return nil }
        guard self.deviceBuffer == deviceBuffer, previous.deviceBuffer == previousDeviceBuffer else { return nil }
        if previousID === current { return Changes() }
        return previousID === base ? changes : nil
    }

    // Provenance is not part of a home's value. A fresh synthesis can produce the same home.
    static func == (lhs: Self, rhs: Self) -> Bool { true }
}

struct HAHomeSnapshot {
    enum ReadError: LocalizedError {
        case rejected
        case invalidResponse

        var errorDescription: String? {
            switch self {
            case .rejected: L10n.tr(
                "HA 未允许读取设备或注册表，请检查访问令牌的账号权限",
                "Home Assistant refused to read devices or registries; check the access token's user permissions"
            )
            case .invalidResponse: L10n.tr(
                "HA 返回的设备或注册表数据格式无效，请检查 HA 版本和连接地址",
                "Home Assistant returned invalid device or registry data; check its version and address"
            )
            }
        }
    }

    private var areas: [HAAreaEntry] = []
    private var devices: [HADeviceEntry] = []
    private var devicesById: [String: HADeviceEntry] = [:]
    private var entities: [HAEntityEntry] = []
    private var entitiesById: [String: HAEntityEntry] = [:]
    private(set) var states: [String: HAEntityState] = [:]
    private(set) var stateCaptureEpochs: [String: ContinuousClock.Instant] = [:]
    private var pendingInitialResults: Set<Int> = [1, 2, 3, 4]
    private var rings: [DoorbellRing] = []
    /// Last valid press timestamp per doorbell entity. It survives `unavailable`, so a doorbell
    /// coming back with a press already seen is not a new press.
    private var doorbellTimestamps: [String: String] = [:]
    private var hasSynthesized = false
    /// What the last synthesis built, so a state change rebuilds only the cards it feeds.
    private var synthesis: Synthesis?
    /// Set when a registry or a full state list arrives: the next synthesis starts from nothing.
    private var needsFullSynthesis = true
    /// Entities whose state changed since the last synthesis, and those captured again since then.
    private var changedEntityIds: Set<String> = []
    private var recapturedEntityIds: Set<String> = []

    static let supportedSmartHomeDomains: Set<String> = [
        "light", "switch", "climate", "cover", "fan", "humidifier",
        "vacuum", "valve", "water_heater", "lock", "camera", "media_player",
        "remote", "scene", "script", "button", "sensor", "binary_sensor", "select",
        "number", "notify", "event",
    ]

    func remoteProfile(for entityId: String) -> HARemoteProfile {
        let entity = entitiesById[entityId]
        let device = entity?.device_id.flatMap { devicesById[$0] }
        let friendly = states[entityId]?.attributes["friendly_name"]?.stringValue ?? entity?.name ?? device?.name_by_user ?? device?.name
        return HARemoteProfile.infer(platform: entity?.platform, manufacturer: device?.manufacturer, model: device?.model, identifiers: device?.identifiers, entityId: entityId, friendlyName: friendly)
    }

    func climateCapabilities(for entityId: String) -> HAClimateCapabilities? {
        guard entityId.hasPrefix("climate."), let attributes = states[entityId]?.attributes else { return nil }
        return HAClimateCapabilities(
            supportedFeatures: attributes["supported_features"]?.intValue,
            hvacModes: attributes["hvac_modes"]?.stringArrayValue ?? []
        )
    }

    static func isSupportedSmartHomeDomain(_ entityId: String) -> Bool {
        guard let dotIndex = entityId.firstIndex(of: ".") else { return false }
        return supportedSmartHomeDomains.contains(String(entityId[..<dotIndex]))
    }

    mutating func resetForReconnect() {
        self = HAHomeSnapshot()
    }

    /// Doorbell presses seen since the last call. Initial loads and `get_states` refreshes never ring.
    mutating func takeDoorbellRings() -> [DoorbellRing] {
        defer { rings = [] }
        return rings
    }

    mutating func receive(
        _ message: [String: JSONValue],
        isInitialStatesResult: Bool = false,
        isRefreshStatesResult: Bool = false,
        pollCapturedEpoch: ContinuousClock.Instant? = nil
    ) throws -> SynthesizedHome? {
        if message["type"]?.stringValue == "result", let id = message["id"]?.intValue {
            guard (1...4).contains(id) || isInitialStatesResult || isRefreshStatesResult else { return nil }
            guard message["success"]?.boolValue == true else { throw ReadError.rejected }
            guard let result = message["result"] else { throw ReadError.invalidResponse }
            needsFullSynthesis = true
            switch id {
            case 1:
                areas = try Self.parseAreas(from: result)
            case 2:
                let parsedDevices = try Self.parseDevices(from: result)
                devices = parsedDevices
                devicesById = Dictionary(parsedDevices.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            case 3:
                let parsedEntities = try Self.parseEntities(from: result)
                entities = parsedEntities
                entitiesById = Dictionary(parsedEntities.map { ($0.entity_id, $0) }, uniquingKeysWith: { first, _ in first })
            case _ where id == 4 || isInitialStatesResult || isRefreshStatesResult:
                guard case .array(let entries) = result else { throw ReadError.invalidResponse }
                var nextStates: [String: HAEntityState] = [:]
                for value in entries {
                    guard let state = Self.parseState(value) else { throw ReadError.invalidResponse }
                    if let pollCapturedEpoch, let previousEpoch = stateCaptureEpochs[state.entityId], previousEpoch > pollCapturedEpoch {
                        nextStates[state.entityId] = states[state.entityId]
                        continue
                    }
                    nextStates[state.entityId] = state
                    if let pollCapturedEpoch { stateCaptureEpochs[state.entityId] = pollCapturedEpoch }
                    if let timestamp = DoorbellRing.timestamp(state) { doorbellTimestamps[state.entityId] = timestamp }
                }
                if let pollCapturedEpoch {
                    for (entityId, epoch) in stateCaptureEpochs where epoch > pollCapturedEpoch {
                        nextStates[entityId] = states[entityId]
                    }
                    stateCaptureEpochs = stateCaptureEpochs.filter { entityId, recordedEpoch in
                        nextStates[entityId] != nil || !(pollCapturedEpoch > recordedEpoch)
                    }
                }
                states = nextStates
                if isInitialStatesResult { pendingInitialResults.remove(4) }
            default:
                return nil
            }
            pendingInitialResults.remove(id)
        } else if message["type"]?.stringValue == "event" {
            guard ingestStateChangedEvent(message) else {
                return nil
            }
        } else {
            return nil
        }
        guard var home = synthesizeCurrent() else { return nil }
        if let pollCapturedEpoch {
            home.devicePollCapturedEpochs = home.devicePollCapturedEpochs.mapValues { min($0, pollCapturedEpoch) }
            // The poll boundary rewrites capture metadata after synthesis. Do not let the merge
            // reuse a change list whose capture values were produced before that clamp.
            home.haRevision = HARevision()
        }
        return home
    }

    mutating func ingestStateChangedEvent(
        _ message: [String: JSONValue],
        capturedEpoch: ContinuousClock.Instant? = nil
    ) -> Bool {
        guard message["type"]?.stringValue == "event",
              case .object(let event) = message["event"],
              event["event_type"]?.stringValue == "state_changed",
              case .object(let data) = event["data"] else {
            return false
        }
        if let newState = data["new_state"], let state = Self.parseState(newState) {
            guard Self.isSupportedSmartHomeDomain(state.entityId) else { return false }
            return ingestLiveState(state, capturedEpoch: capturedEpoch)
        } else if data["new_state"] == .null {
            let entityId = data["entity_id"]?.stringValue ?? data["old_state"]?["entity_id"]?.stringValue
            guard let entityId, Self.isSupportedSmartHomeDomain(entityId) else { return false }
            return removeLiveState(entityId, capturedEpoch: capturedEpoch)
        }
        return false
    }

    mutating func ingestCompressedStates(
        _ event: JSONValue?,
        capturedEpoch: ContinuousClock.Instant? = nil
    ) throws -> Bool {
        guard case .object(let updates) = event else { throw ReadError.invalidResponse }
        let isInitial = pendingInitialResults.contains(4)
        var needsSynthesis = false
        if isInitial {
            let additions: [String: JSONValue]
            if let rawAdditions = updates["a"] {
                guard case .object(let object) = rawAdditions else { throw ReadError.invalidResponse }
                additions = object
            } else {
                additions = [:]
            }
            var initialStates: [String: HAEntityState] = [:]
            for (entityId, value) in additions {
                initialStates[entityId] = try Self.parseCompressedState(entityId, value)
                if let capturedEpoch { stateCaptureEpochs[entityId] = capturedEpoch }
            }
            states = initialStates
            doorbellTimestamps = initialStates.compactMapValues(DoorbellRing.timestamp)
            pendingInitialResults.remove(4)
            needsSynthesis = pendingInitialResults.isEmpty
        } else if case .object(let additions) = updates["a"] {
            for (entityId, value) in additions {
                let state = try Self.parseCompressedState(entityId, value)
                if ingestLiveState(state, capturedEpoch: capturedEpoch) { needsSynthesis = true }
            }
        }
        for entityId in updates["r"]?.stringArrayValue ?? [] {
            if removeLiveState(entityId, capturedEpoch: capturedEpoch) { needsSynthesis = true }
        }
        if case .object(let changes) = updates["c"] {
            for (entityId, diff) in changes {
                guard var state = states[entityId] else { continue }
                let additions = diff["+"]
                if let value = additions?["s"]?.stringValue { state.state = value }
                state.attributes.merge(Self.fields(additions?["a"])) { _, new in new }
                for key in diff["-"]?["a"]?.stringArrayValue ?? [] {
                    state.attributes.removeValue(forKey: key)
                }
                if let context = additions?["c"] {
                    if let id = context.stringValue {
                        state.context["id"] = .string(id)
                    } else {
                        state.context.merge(Self.fields(context)) { _, new in new }
                    }
                }
                if let lastChanged = Self.parseCompressedTimestamp(additions?["lc"]) {
                    state.lastChanged = lastChanged
                    state.lastUpdated = lastChanged
                } else if let lastUpdated = Self.parseCompressedTimestamp(additions?["lu"]) {
                    state.lastUpdated = lastUpdated
                }
                if ingestLiveState(state, capturedEpoch: capturedEpoch) { needsSynthesis = true }
            }
        }
        return needsSynthesis
    }

    private mutating func ingestLiveState(
        _ state: HAEntityState,
        capturedEpoch: ContinuousClock.Instant? = nil
    ) -> Bool {
        let entityId = state.entityId
        if let capturedEpoch {
            stateCaptureEpochs[entityId] = capturedEpoch
            recapturedEntityIds.insert(entityId)
        }
        let previous = states.updateValue(state, forKey: entityId)
        if previous != state { changedEntityIds.insert(entityId) }
        guard Self.isSupportedSmartHomeDomain(entityId) else { return false }
        if let timestamp = DoorbellRing.timestamp(state), timestamp != doorbellTimestamps[entityId] {
            doorbellTimestamps[entityId] = timestamp
            if pendingInitialResults.isEmpty, isActiveEntity(entityId) {
                let deviceId = entitiesById[entityId]?.device_id ?? entityId
                rings.append(DoorbellRing(deviceId: deviceId, entityId: entityId, firedAt: timestamp))
            }
        }
        guard pendingInitialResults.isEmpty else { return false }
        if entityId.hasPrefix("event.") {
            let wasDoorbell = previous.map(DoorbellRing.isDoorbellEvent) ?? false
            return wasDoorbell != DoorbellRing.isDoorbellEvent(state)
        }
        if hasSynthesized, let previous {
            if previous.state == state.state && previous.attributes == state.attributes {
                return false
            }
            if synthesis?.reads(entityId) != true,
               previous.isAvailable == state.isAvailable,
               previous.attributes["device_class"] == state.attributes["device_class"],
               previous.attributes["unit_of_measurement"] == state.attributes["unit_of_measurement"] {
                return false
            }
        }
        return true
    }

    private mutating func removeLiveState(
        _ entityId: String,
        capturedEpoch: ContinuousClock.Instant? = nil
    ) -> Bool {
        let removed = states.removeValue(forKey: entityId)
        if removed != nil { changedEntityIds.insert(entityId) }
        if let capturedEpoch, removed != nil {
            stateCaptureEpochs[entityId] = capturedEpoch
            recapturedEntityIds.insert(entityId)
        }
        guard removed != nil, Self.isSupportedSmartHomeDomain(entityId) else {
            return false
        }
        doorbellTimestamps.removeValue(forKey: entityId)
        guard pendingInitialResults.isEmpty else { return false }
        return !hasSynthesized || synthesis?.reads(entityId) == true
    }

    mutating func synthesizeCurrent() -> SynthesizedHome? {
        guard pendingInitialResults.isEmpty else { return nil }
        hasSynthesized = true
        defer {
            changedEntityIds.removeAll(keepingCapacity: true)
            recapturedEntityIds.removeAll(keepingCapacity: true)
        }
        // Card text such as a lock's status is written in the language current when it was built.
        let language = L10n.currentLanguage
        if needsFullSynthesis || synthesis?.language != language {
            synthesis = Synthesis(
                index: DeviceSynthesizer.RegistryIndex(areas: areas, devices: devices, entities: entities),
                language: language, entities: entities, states: states, captureEpochs: stateCaptureEpochs
            )
            needsFullSynthesis = false
        } else {
            synthesis?.update(
                changed: changedEntityIds, recaptured: recapturedEntityIds,
                entities: entities, states: states, captureEpochs: stateCaptureEpochs
            )
        }
        return synthesis?.home
    }

    /// Everything one synthesis built. The next one rebuilds only the cards whose entities changed,
    /// and sorts the home again only when a card moved, appeared or went away.
    private struct Synthesis {
        typealias Card = DeviceSynthesizer.HACard

        let index: DeviceSynthesizer.RegistryIndex
        let language: AppLanguage
        /// Cards per registry device, in registry order, and the cards of entities outside them.
        private var deviceCards: [[Card]]
        private var orphanCards: [String: Card]
        private(set) var home = SynthesizedHome()
        /// The registry rows each card is built from.
        private var cardEntities: [String: [HAEntityEntry]] = [:]
        /// The state keys each card reads, and the cards that read each key.
        private var readKeys: [String: Set<String>] = [:]
        private var readers: [String: Set<String>] = [:]
        /// Where each card sits in `home.devices`; nil when two cards share an id, so the home is
        /// assembled again on every update.
        private var devicePositions: [String: Int]?
        private var readingPositions: [String: Int] = [:]

        init(
            index: DeviceSynthesizer.RegistryIndex,
            language: AppLanguage,
            entities: [HAEntityEntry],
            states: [String: HAEntityState],
            captureEpochs: [String: ContinuousClock.Instant]
        ) {
            self.index = index
            self.language = language
            deviceCards = index.devices.indices.map { index.deviceCards(at: $0, states: states) }
            orphanCards = index.orphanCards(states: states)
            assemble(entities: entities, states: states, captureEpochs: captureEpochs)
        }

        /// Whether a card or the scene list read `entityId` the last time they were built. The
        /// scene list reads every scene and script that has a state.
        func reads(_ entityId: String) -> Bool {
            readers[entityId] != nil || DeviceSynthesizer.RegistryIndex.isSceneOrScript(entityId)
        }

        /// Sorts the cards into a home and derives everything that depends on which cards exist.
        private mutating func assemble(
            entities: [HAEntityEntry],
            states: [String: HAEntityState],
            captureEpochs: [String: ContinuousClock.Instant]
        ) {
            let cards = deviceCards.flatMap { $0 } + orphanCards.sorted { $0.key < $1.key }.map(\.value)
            home = DeviceSynthesizer.assembleHome(
                cards: cards, scenes: index.scenes(states: states), roomNameOrder: index.roomNameOrder
            )
            cardEntities = DeviceSynthesizer.haCardEntities(cardIds: Set(home.devices.map(\.id)), entities: entities)
            var positions: [String: Int] = [:]
            for (position, device) in home.devices.enumerated() { positions[device.id] = position }
            devicePositions = positions.count == home.devices.count ? positions : nil
            readingPositions = [:]
            for (position, reading) in home.environmentReadings.enumerated() { readingPositions[reading.id] = position }
            readKeys = [:]
            readers = [:]
            for device in home.devices {
                let keys = DeviceSynthesizer.haCardReadKeys(
                    for: device, entities: cardEntities[device.id] ?? [], facets: home.deviceFacets[device.id] ?? []
                )
                readKeys[device.id] = keys
                for key in keys { readers[key, default: []].insert(device.id) }
                home.devicePollCapturedEpochs[device.id] = keys.compactMap { captureEpochs[$0] }.max()
            }
            home.haRevision = HARevision(after: nil, deviceBuffer: home.haDeviceBufferIdentity)
        }

        /// Rebuilds the cards fed by `changed` and restamps the ones fed by `recaptured`.
        mutating func update(
            changed: Set<String>,
            recaptured: Set<String>,
            entities: [HAEntityEntry],
            states: [String: HAEntityState],
            captureEpochs: [String: ContinuousClock.Instant]
        ) {
            var sources: Set<DeviceSynthesizer.RegistryIndex.Source> = []
            var scenesChanged = false
            for entityId in changed {
                if DeviceSynthesizer.RegistryIndex.isSceneOrScript(entityId) { scenesChanged = true }
                if let source = index.source(of: entityId) { sources.insert(source) }
            }
            let previous = home.haRevision
            var changes = HARevision.Changes()
            var inPlace = true
            for source in sources {
                let old: [Card]
                let new: [Card]
                switch source {
                case .device(let position):
                    old = deviceCards[position]
                    new = index.deviceCards(at: position, states: states)
                    guard new != old else { continue }
                    deviceCards[position] = new
                case .orphan(let entityId):
                    let card = index.orphanCard(for: entityId, states: states)
                    guard card != orphanCards[entityId] else { continue }
                    old = orphanCards[entityId].map { [$0] } ?? []
                    new = card.map { [$0] } ?? []
                    orphanCards[entityId] = card
                }
                inPlace = inPlace && replace(old, with: new, changes: &changes)
            }
            guard inPlace else {
                assemble(entities: entities, states: states, captureEpochs: captureEpochs)
                return
            }
            if scenesChanged {
                let scenes = index.scenes(states: states)
                if scenes != home.scenes { home.scenes = scenes }
            }
            for entityId in recaptured {
                for cardId in readers[entityId] ?? [] {
                    let epoch = readKeys[cardId]?.compactMap { captureEpochs[$0] }.max()
                    guard home.devicePollCapturedEpochs[cardId] != epoch else { continue }
                    guard let position = devicePositions?[cardId] else {
                        assemble(entities: entities, states: states, captureEpochs: captureEpochs)
                        return
                    }
                    home.devicePollCapturedEpochs[cardId] = epoch
                    changes.captures.append(position)
                }
            }
            home.haRevision = HARevision(
                after: previous, changes: changes, deviceBuffer: home.haDeviceBufferIdentity
            )
        }

        /// Puts `new` where `old` sat in the home. False when a card appeared, went away, moved in
        /// the order or between rooms, or reads other states than before, so the home has to be
        /// assembled again.
        private mutating func replace(_ old: [Card], with new: [Card], changes: inout HARevision.Changes) -> Bool {
            guard let devicePositions, old.count == new.count,
                  zip(old, new).allSatisfy({ $0.hasSamePlacement(as: $1) }) else { return false }
            for card in new {
                let id = card.device.id
                let keys = DeviceSynthesizer.haCardReadKeys(
                    for: card.device, entities: cardEntities[id] ?? [], facets: card.facets
                )
                guard let position = devicePositions[id], keys == readKeys[id] else { return false }
                if home.devices[position] != card.device {
                    changes.devices.append(position)
                    home.devices[position] = card.device
                    if let reading = card.device.environmentReading {
                        guard let readingPosition = readingPositions[id] else { return false }
                        home.environmentReadings[readingPosition] = reading
                    }
                }
                if home.deviceIdentities[id] != card.identity { home.deviceIdentities[id] = card.identity }
                let facets = card.facets.isEmpty ? nil : card.facets
                if home.deviceFacets[id] != facets { home.deviceFacets[id] = facets }
            }
            return true
        }
    }

    private func isActiveEntity(_ entityId: String) -> Bool {
        guard let entry = entitiesById[entityId] else { return true }
        guard entry.disabled_by == nil, entry.hidden_by == nil else { return false }
        if let deviceId = entry.device_id,
           let device = devicesById[deviceId],
           device.disabled_by != nil {
            return false
        }
        return true
    }

    private static func parseAreas(from value: JSONValue) throws -> [HAAreaEntry] {
        guard case .array(let items) = value else { throw ReadError.invalidResponse }
        return try items.map { item in
            guard case .object(let obj) = item,
                  let areaId = obj["area_id"]?.stringValue,
                  let name = obj["name"]?.stringValue else { throw ReadError.invalidResponse }
            return HAAreaEntry(area_id: areaId, name: name)
        }
    }

    private static func parseStringPairs(_ value: JSONValue?) throws -> [[String]]? {
        guard let value, value != .null else { return nil }
        guard case .array(let outer) = value else { throw ReadError.invalidResponse }
        return try outer.map { row in
            guard case .array(let inner) = row else { throw ReadError.invalidResponse }
            return try inner.map { elem in
                guard case .string(let s) = elem else { throw ReadError.invalidResponse }
                return s
            }
        }
    }

    private static func optionalString(_ value: JSONValue?) throws -> String? {
        guard let value, value != .null else { return nil }
        guard case .string(let s) = value else { throw ReadError.invalidResponse }
        return s
    }

    private static func parseDevices(from value: JSONValue) throws -> [HADeviceEntry] {
        guard case .array(let items) = value else { throw ReadError.invalidResponse }
        return try items.map { item in
            guard case .object(let obj) = item,
                  let id = obj["id"]?.stringValue else { throw ReadError.invalidResponse }
            return HADeviceEntry(
                id: id,
                area_id: try optionalString(obj["area_id"]),
                name: try optionalString(obj["name"]),
                name_by_user: try optionalString(obj["name_by_user"]),
                manufacturer: try optionalString(obj["manufacturer"]),
                model: try optionalString(obj["model"]),
                disabled_by: try optionalString(obj["disabled_by"]),
                identifiers: try parseStringPairs(obj["identifiers"]),
                connections: try parseStringPairs(obj["connections"]),
                serial_number: try optionalString(obj["serial_number"]),
                configuration_url: try optionalString(obj["configuration_url"])
            )
        }
    }

    private static func parseEntities(from value: JSONValue) throws -> [HAEntityEntry] {
        guard case .array(let items) = value else { throw ReadError.invalidResponse }
        return try items.map { item in
            guard case .object(let obj) = item,
                  let entityId = obj["entity_id"]?.stringValue else { throw ReadError.invalidResponse }
            return HAEntityEntry(
                entity_id: entityId,
                device_id: try optionalString(obj["device_id"]),
                area_id: try optionalString(obj["area_id"]),
                name: try optionalString(obj["name"]),
                original_name: try optionalString(obj["original_name"]),
                platform: try optionalString(obj["platform"]),
                entity_category: try optionalString(obj["entity_category"]),
                disabled_by: try optionalString(obj["disabled_by"]),
                hidden_by: try optionalString(obj["hidden_by"]),
                unique_id: try optionalString(obj["unique_id"]),
                translation_key: try optionalString(obj["translation_key"])
            )
        }
    }

    private static func parseState(_ value: JSONValue) -> HAEntityState? {
        guard case .object(let object) = value,
              let entityId = object["entity_id"]?.stringValue,
              let state = object["state"]?.stringValue else { return nil }
        var entity = HAEntityState(
            entityId: entityId,
            state: state,
            attributes: fields(object["attributes"]),
            lastChanged: parseLastChanged(object["last_changed"])
        )
        entity.lastUpdated = parseLastChanged(object["last_updated"])
        entity.context = fields(object["context"])
        return entity
    }

    private static func parseCompressedState(_ entityId: String, _ value: JSONValue) throws -> HAEntityState {
        guard let state = value["s"]?.stringValue,
              let lastChanged = parseCompressedTimestamp(value["lc"]) else { throw ReadError.invalidResponse }
        var entity = HAEntityState(
            entityId: entityId, state: state, attributes: fields(value["a"]), lastChanged: lastChanged
        )
        entity.lastUpdated = parseCompressedTimestamp(value["lu"]) ?? lastChanged
        if let contextId = value["c"]?.stringValue {
            entity.context = ["id": .string(contextId), "parent_id": .null, "user_id": .null]
        } else {
            entity.context = fields(value["c"])
        }
        return entity
    }

    private static func fields(_ value: JSONValue?) -> [String: JSONValue] {
        if case .object(let fields) = value { return fields }
        return [:]
    }

    private static func parseCompressedTimestamp(_ value: JSONValue?) -> Date? {
        guard case .number(let seconds) = value, seconds.isFinite else { return nil }
        return Date(timeIntervalSince1970: seconds)
    }

    private static let dateFormatterLock = NSLock()
    nonisolated(unsafe) private static let fractionalISO8601Formatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()
    nonisolated(unsafe) private static let wholeSecondISO8601Formatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter
    }()

    static func parseLastChanged(_ value: JSONValue?) -> Date? {
        guard let raw = value?.stringValue else { return nil }
        dateFormatterLock.lock()
        defer { dateFormatterLock.unlock() }
        if let date = fractionalISO8601Formatter.date(from: raw) { return date }
        return wholeSecondISO8601Formatter.date(from: raw)
    }
}
