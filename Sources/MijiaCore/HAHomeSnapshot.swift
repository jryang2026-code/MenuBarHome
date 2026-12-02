import Foundation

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
    private var entities: [HAEntityEntry] = []
    private(set) var states: [String: HAEntityState] = [:]
    private(set) var stateCaptureEpochs: [String: ContinuousClock.Instant] = [:]
    private var pendingInitialResults: Set<Int> = [1, 2, 3, 4]
    private var rings: [DoorbellRing] = []
    /// Last valid press timestamp per doorbell entity. It survives `unavailable`, so a doorbell
    /// coming back with a press already seen is not a new press.
    private var doorbellTimestamps: [String: String] = [:]
    private var hasSynthesized = false
    private var consumedEntityIds: Set<String> = []

    static let supportedSmartHomeDomains: Set<String> = [
        "light", "switch", "climate", "cover", "fan", "humidifier",
        "vacuum", "valve", "water_heater", "lock", "camera", "media_player",
        "remote", "scene", "script", "button", "sensor", "binary_sensor", "select",
        "number", "notify", "event",
    ]

    func remoteProfile(for entityId: String) -> HARemoteProfile {
        let entity = entities.first(where: { $0.entity_id == entityId })
        let device = entity?.device_id.flatMap { devId in devices.first(where: { $0.id == devId }) }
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
            switch id {
            case 1:
                areas = try decode([HAAreaEntry].self, from: result)
            case 2:
                devices = try decode([HADeviceEntry].self, from: result)
            case 3:
                entities = try decode([HAEntityEntry].self, from: result)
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
        if let capturedEpoch { stateCaptureEpochs[entityId] = capturedEpoch }
        let previous = states.updateValue(state, forKey: entityId)
        guard Self.isSupportedSmartHomeDomain(entityId) else { return false }
        if let timestamp = DoorbellRing.timestamp(state), timestamp != doorbellTimestamps[entityId] {
            doorbellTimestamps[entityId] = timestamp
            if pendingInitialResults.isEmpty, isActiveEntity(entityId) {
                let deviceId = entities.first { $0.entity_id == entityId }?.device_id ?? entityId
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
            if !consumedEntityIds.contains(entityId),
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
        if let capturedEpoch, removed != nil {
            stateCaptureEpochs[entityId] = capturedEpoch
        }
        guard removed != nil, Self.isSupportedSmartHomeDomain(entityId) else {
            return false
        }
        doorbellTimestamps.removeValue(forKey: entityId)
        guard pendingInitialResults.isEmpty else { return false }
        return !hasSynthesized || consumedEntityIds.contains(entityId)
    }

    mutating func synthesizeCurrent() -> SynthesizedHome? {
        guard pendingInitialResults.isEmpty else { return nil }
        hasSynthesized = true
        var home = DeviceSynthesizer.synthesize(areas: areas, devices: devices, entities: entities, states: states)
        let cardEntities = DeviceSynthesizer.haCardEntities(cardIds: Set(home.devices.map(\.id)), entities: entities)
        consumedEntityIds = Self.collectConsumedEntityIds(
            home: home,
            cardEntities: cardEntities,
            entities: entities,
            states: states
        )
        for device in home.devices {
            let keys = DeviceSynthesizer.haCardReadKeys(
                for: device,
                entities: cardEntities[device.id] ?? [],
                facets: home.deviceFacets[device.id] ?? []
            )
            home.devicePollCapturedEpochs[device.id] = keys.compactMap { stateCaptureEpochs[$0] }.max()
        }
        return home
    }

    private static func collectConsumedEntityIds(
        home: SynthesizedHome,
        cardEntities: [String: [HAEntityEntry]],
        entities: [HAEntityEntry],
        states: [String: HAEntityState]
    ) -> Set<String> {
        var consumed: Set<String> = []
        for device in home.devices {
            consumed.formUnion(device.referencedEntityIds)
            if let rows = cardEntities[device.id] {
                for row in rows {
                    consumed.insert(row.entity_id)
                }
            }
            if let facets = home.deviceFacets[device.id] {
                for facet in facets {
                    consumed.formUnion(facet.referencedEntityIds)
                }
            }
        }
        for scene in home.scenes {
            consumed.insert(scene.entityId)
        }
        for entity in entities where entity.entity_id.hasPrefix("scene.") || entity.entity_id.hasPrefix("script.") {
            consumed.insert(entity.entity_id)
        }
        for entityId in states.keys where entityId.hasPrefix("scene.") || entityId.hasPrefix("script.") {
            consumed.insert(entityId)
        }
        return consumed
    }

    private func isActiveEntity(_ entityId: String) -> Bool {
        guard let entry = entities.first(where: { $0.entity_id == entityId }) else { return true }
        guard entry.disabled_by == nil, entry.hidden_by == nil else { return false }
        if let deviceId = entry.device_id,
           let device = devices.first(where: { $0.id == deviceId }),
           device.disabled_by != nil {
            return false
        }
        return true
    }

    private func decode<T: Decodable>(_ type: T.Type, from value: JSONValue) throws -> T {
        do {
            let data = try JSONEncoder().encode(value)
            return try JSONDecoder().decode(type, from: data)
        } catch {
            throw ReadError.invalidResponse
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
