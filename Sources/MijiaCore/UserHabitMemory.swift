import Foundation

// MARK: - Recently Used Actions (最近常用)

public struct AssistantSuggestion: Codable, Equatable, Sendable, Identifiable {
    public let id: String
    public let title: String
    public let confidencePercent: Int?
    public let intents: [DeviceIntent]

    public init(id: String, title: String, confidencePercent: Int? = nil, intents: [DeviceIntent]) {
        self.id = id
        self.title = title
        self.confidencePercent = confidencePercent
        self.intents = intents
    }
}

/// Pure frequency + recency action tracker driving the panel's "最近常用" row (≤ 4 items) and
/// bare-category usage order. Legacy persisted fields (`bucket`, `dayType`, `phrases`, `sequences`,
/// `lastAction`) are ignored safely on decode, merging duplicate `(targetId, operationKey)` rows.
public struct UserHabitMemory: Codable, Equatable, Sendable {
    public struct HabitEntry: Codable, Equatable, Sendable {
        public var targetId: String
        public var operationKey: String
        public var count: Int
        public var lastRecordedAt: Date?

        public init(targetId: String, operationKey: String, count: Int, lastRecordedAt: Date? = nil) {
            self.targetId = targetId
            self.operationKey = operationKey
            self.count = count
            self.lastRecordedAt = lastRecordedAt
        }
    }

    /// What one `record` call changed, so undoing the action can take the count back (#34).
    public struct RecordingReceipt: Equatable, Sendable {
        public struct EntryChange: Equatable, Sendable {
            public var targetId: String
            public var operationKey: String
            /// `nil` means the entry was inserted by this call and should be removed on undo.
            public var previousCount: Int?
            public var previousLastRecordedAt: Date?

            public init(targetId: String, operationKey: String, previousCount: Int?, previousLastRecordedAt: Date?) {
                self.targetId = targetId
                self.operationKey = operationKey
                self.previousCount = previousCount
                self.previousLastRecordedAt = previousLastRecordedAt
            }
        }

        public var entries: [EntryChange]

        public init(entries: [EntryChange] = []) {
            self.entries = entries
        }
    }

    static let storageKey = "assistant_user_habit_memory_v1"
    private static let maxEntries = 60

    private struct CachedMemoryEntry {
        let rawData: Data
        let decodedMemory: UserHabitMemory
    }

    private static let cacheLock = NSLock()
    private nonisolated(unsafe) static var decodedCache: [ObjectIdentifier: CachedMemoryEntry] = [:]

    public private(set) var entries: [HabitEntry] = []

    private enum CodingKeys: String, CodingKey {
        case entries
    }

    public init(entries: [HabitEntry] = []) {
        self.entries = Self.normalize(entries)
    }

    /// Tolerant decode: ignores removed fields (`phrases`, `sequences`, `lastAction`, `bucket`,
    /// `dayType`) and merges duplicate `(targetId, operationKey)` rows from pre-1.5.0 data.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let rawEntries = try container.decodeIfPresent([HabitEntry].self, forKey: .entries) ?? []
        entries = Self.normalize(rawEntries)
    }

    public static func load(from defaults: UserDefaults) -> UserHabitMemory {
        let key = ObjectIdentifier(defaults)
        guard let data = defaults.data(forKey: storageKey) else {
            _ = cacheLock.withLock { decodedCache.removeValue(forKey: key) }
            return UserHabitMemory()
        }
        if let cached = cacheLock.withLock({ decodedCache[key] }), cached.rawData == data {
            return cached.decodedMemory
        }
        guard let decoded = try? JSONDecoder().decode(UserHabitMemory.self, from: data) else {
            _ = cacheLock.withLock { decodedCache.removeValue(forKey: key) }
            return UserHabitMemory()
        }
        cacheLock.withLock {
            decodedCache[key] = CachedMemoryEntry(rawData: data, decodedMemory: decoded)
        }
        return decoded
    }

    public func save(to defaults: UserDefaults) {
        guard let data = try? JSONEncoder().encode(self) else { return }
        defaults.set(data, forKey: Self.storageKey)
        let key = ObjectIdentifier(defaults)
        Self.cacheLock.withLock {
            Self.decodedCache[key] = CachedMemoryEntry(rawData: data, decodedMemory: self)
        }
    }

    public static func clear(in defaults: UserDefaults) {
        defaults.removeObject(forKey: storageKey)
        let key = ObjectIdentifier(defaults)
        _ = cacheLock.withLock { decodedCache.removeValue(forKey: key) }
    }

    @discardableResult
    public mutating func record(
        intents: [DeviceIntent],
        now: Date = Date()
    ) -> RecordingReceipt? {
        guard !intents.isEmpty else { return nil }
        let encoded = intents.compactMap { intent -> (targetId: String, operationKey: String)? in
            guard let opKey = Self.encodeOperation(intent.operation) else { return nil }
            return (intent.targetId, opKey)
        }
        guard !encoded.isEmpty else { return nil }

        var receipt = RecordingReceipt()
        for intent in encoded {
            if let idx = entries.firstIndex(where: { $0.targetId == intent.targetId && $0.operationKey == intent.operationKey }) {
                receipt.entries.append(
                    RecordingReceipt.EntryChange(
                        targetId: intent.targetId,
                        operationKey: intent.operationKey,
                        previousCount: entries[idx].count,
                        previousLastRecordedAt: entries[idx].lastRecordedAt
                    )
                )
                entries[idx].count += 1
                entries[idx].lastRecordedAt = now
            } else {
                receipt.entries.append(
                    RecordingReceipt.EntryChange(
                        targetId: intent.targetId,
                        operationKey: intent.operationKey,
                        previousCount: nil,
                        previousLastRecordedAt: nil
                    )
                )
                entries.append(HabitEntry(
                    targetId: intent.targetId,
                    operationKey: intent.operationKey,
                    count: 1,
                    lastRecordedAt: now
                ))
            }
        }

        entries.sort(by: Self.ranksBefore)
        if entries.count > Self.maxEntries {
            entries = Array(entries.prefix(Self.maxEntries))
        }
        return receipt
    }

    /// Undoes the exact changes from one `record` call, leaving earlier counts untouched (#34).
    public mutating func unrecord(_ receipt: RecordingReceipt) {
        for change in receipt.entries.reversed() {
            guard let idx = entries.firstIndex(where: {
                $0.targetId == change.targetId && $0.operationKey == change.operationKey
            }) else { continue }
            if let previousCount = change.previousCount {
                entries[idx].count = previousCount
                entries[idx].lastRecordedAt = change.previousLastRecordedAt
            } else {
                entries.remove(at: idx)
            }
        }
        entries.sort(by: Self.ranksBefore)
    }

    /// Devices ordered by total recorded count (ties broken by latest timestamp, then targetId).
    public func usageOrder() -> [String] {
        var totals: [String: (count: Int, latestAt: Date)] = [:]
        for entry in entries where entry.count > 0 {
            let ts = entry.lastRecordedAt ?? .distantPast
            if let existing = totals[entry.targetId] {
                totals[entry.targetId] = (existing.count + entry.count, max(existing.latestAt, ts))
            } else {
                totals[entry.targetId] = (entry.count, ts)
            }
        }
        return totals
            .sorted { a, b in
                if a.value.count != b.value.count { return a.value.count > b.value.count }
                if a.value.latestAt != b.value.latestAt { return a.value.latestAt > b.value.latestAt }
                return a.key < b.key
            }
            .map(\.key)
    }

    /// "最近常用" quick actions: pure frequency + recency ranking over recorded entries, deduplicated
    /// by target, filtered to currently actionable devices/scenes, capped at `limit` (≤ 4) with no
    /// synthetic padding. Pinned by `Tests/Fixtures/habit_golden.json`.
    public func topSuggestions(
        devices: [SmartDevice],
        scenes: [HomeScene],
        limit: Int = 4
    ) -> [AssistantSuggestion] {
        guard limit > 0 else { return [] }
        let sorted = entries.sorted(by: Self.ranksBefore)
        var results: [AssistantSuggestion] = []
        var seenTargets: Set<String> = []

        for entry in sorted {
            guard entry.count > 0, !seenTargets.contains(entry.targetId) else { continue }
            guard let op = Self.decodeOperation(entry.operationKey) else { continue }
            let intent = DeviceIntent(targetId: entry.targetId, operation: op)
            guard Self.isActionable(intent, devices: devices, scenes: scenes),
                  let title = Self.suggestionTitle(for: intent, devices: devices, scenes: scenes) else {
                continue
            }
            seenTargets.insert(entry.targetId)
            results.append(AssistantSuggestion(
                id: "recent:\(entry.targetId):\(entry.operationKey)",
                title: title,
                confidencePercent: nil,
                intents: [intent]
            ))
            if results.count >= limit { break }
        }
        return results
    }

    static func ranksBefore(_ lhs: HabitEntry, _ rhs: HabitEntry) -> Bool {
        if lhs.count != rhs.count { return lhs.count > rhs.count }
        let ta = lhs.lastRecordedAt ?? .distantPast
        let tb = rhs.lastRecordedAt ?? .distantPast
        if ta != tb { return ta > tb }
        if lhs.targetId != rhs.targetId { return lhs.targetId < rhs.targetId }
        return lhs.operationKey < rhs.operationKey
    }

    private static func normalize(_ raw: [HabitEntry]) -> [HabitEntry] {
        var merged: [String: HabitEntry] = [:]
        for entry in raw where entry.count > 0 && !entry.targetId.isEmpty && !entry.operationKey.isEmpty {
            let key = "\(entry.targetId)|\(entry.operationKey)"
            if var existing = merged[key] {
                existing.count += entry.count
                switch (existing.lastRecordedAt, entry.lastRecordedAt) {
                case (let a?, let b?): existing.lastRecordedAt = max(a, b)
                case (nil, let b?): existing.lastRecordedAt = b
                default: break
                }
                merged[key] = existing
            } else {
                merged[key] = entry
            }
        }
        return Array(merged.values.sorted(by: ranksBefore).prefix(maxEntries))
    }

    // MARK: - Encoding & Filtering Helpers

    /// Devices whose `.power` op is a real toggle the assistant can apply (#113).
    static func isPowerToggleable(_ device: SmartDevice) -> Bool {
        guard device.kind.canTogglePower else { return false }
        switch device.kind {
        case .light, .climate, .fan, .plug, .camera, .tv, .humidifier: return true
        case .vacuum, .speaker, .fridge, .sensor, .cover, .appliance, .generic, .valve: return false
        }
    }

    static func encodeOperation(_ op: IntentOperation) -> String? {
        switch op {
        case .power(let on): return on ? "power:on" : "power:off"
        case .lightEffect(let effect): return "effect:\(effect)"
        case .brightness(let pct): return "brightness:\(pct)"
        case .colorTemperature(let k): return "ct:\(k)"
        case .hvacMode(let mode): return "hvac:\(mode)"
        case .targetTemperature(let t):
            guard let rounded = DeviceSynthesizer.roundedInt(t) else { return nil }
            return "temp:\(rounded)"
        case .activateScene: return "scene:activate"
        case .fanSpeed(let v): return "fan:\(v)"
        case .fanPercentage(let pct): return "fanpct:\(pct)"
        case .coverPosition(let pct): return "coverpos:\(pct)"
        case .oscillation(let on): return on ? "swing:on" : "swing:off"
        case .brightnessStep, .temperatureStep: return nil
        }
    }

    static func decodeOperation(_ key: String) -> IntentOperation? {
        let parts = key.split(separator: ":", maxSplits: 1).map(String.init)
        guard parts.count == 2 else { return nil }
        switch (parts[0], parts[1]) {
        case ("power", "on"): return .power(true)
        case ("power", "off"): return .power(false)
        case ("effect", let effect): return .lightEffect(effect)
        case ("brightness", let v): return Int(v).map(IntentOperation.brightness)
        case ("ct", let v): return Int(v).map(IntentOperation.colorTemperature)
        case ("hvac", let mode): return .hvacMode(mode)
        case ("temp", let v): return Double(v).map(IntentOperation.targetTemperature)
        case ("scene", "activate"): return .activateScene
        case ("fan", let v): return .fanSpeed(v)
        case ("fanpct", let v): return Int(v).map(IntentOperation.fanPercentage)
        case ("coverpos", let v): return Int(v).map(IntentOperation.coverPosition)
        case ("swing", "on"): return .oscillation(true)
        case ("swing", "off"): return .oscillation(false)
        default: return nil
        }
    }

    static func isActionable(
        _ intent: DeviceIntent,
        devices: [SmartDevice],
        scenes: [HomeScene]
    ) -> Bool {
        if case .activateScene = intent.operation {
            return scenes.contains { $0.id == intent.targetId }
        }
        guard let dev = devices.first(where: { $0.id == intent.targetId && $0.isOnline }),
              dev.kind.acceptsControlWrites else {
            return false
        }
        switch intent.operation {
        case .power(let on):
            guard dev.kind.canTogglePower else { return false }
            return dev.isActiveOn != on
        case .lightEffect(let effect):
            guard case .light(let spec) = dev.kind, !spec.availableEffects.isEmpty else { return false }
            return !spec.isOn || spec.currentEffect?.caseInsensitiveCompare(effect) != .orderedSame
        case .brightness(let pct):
            guard case .light(let spec) = dev.kind, spec.brightnessWritable else { return false }
            return !spec.isOn || abs((spec.brightnessPercent ?? 0) - pct) >= 10
        case .colorTemperature(let kelvin):
            guard case .light(let spec) = dev.kind, spec.colorWritable else { return false }
            return spec.colorTempKelvin != kelvin
        case .hvacMode(let mode):
            guard case .climate(let spec) = dev.kind, !spec.availableModes.isEmpty else { return false }
            return !spec.isOn || spec.hvacMode != mode
        case .targetTemperature(let temp):
            guard case .climate(let spec) = dev.kind, spec.temperatureWritable else { return false }
            return !spec.isOn || abs(spec.targetTemperature - temp) >= 0.5
        case .activateScene:
            return true
        case .fanSpeed(let v):
            switch dev.kind {
            case .fan(let spec):
                guard !spec.availablePresetModes.isEmpty else { return false }
                return !spec.isOn || spec.presetMode != v
            case .climate(let spec):
                guard !spec.availableFanModes.isEmpty else { return false }
                return spec.fanMode != v
            default: return false
            }
        case .oscillation(let on):
            guard case .fan(let spec) = dev.kind, spec.swingWritable, spec.isOscillating != nil else { return false }
            return !spec.isOn || spec.isOscillating != on
        case .fanPercentage(let pct):
            guard case .fan(let spec) = dev.kind, spec.speedWritable, let current = spec.percentage else { return false }
            return !spec.isOn || current != pct
        case .coverPosition(let pct):
            guard case .cover(let spec) = dev.kind else { return false }
            let writable = spec.positionWritable || (pct == 100 && spec.openDescription != nil) || (pct == 0 && spec.closeDescription != nil)
            return writable && spec.positionPercent != pct
        case .brightnessStep, .temperatureStep:
            return false
        }
    }

    public static func suggestionTitle(
        for intent: DeviceIntent,
        devices: [SmartDevice],
        scenes: [HomeScene]
    ) -> String? {
        if case .activateScene = intent.operation {
            guard let scene = scenes.first(where: { $0.id == intent.targetId }) else { return nil }
            return scene.name
        }
        guard let dev = devices.first(where: { $0.id == intent.targetId }) else { return nil }
        switch intent.operation {
        case .power(true): return L10n.format("打开%@", "Turn on %@", dev.name)
        case .power(false): return L10n.format("关闭%@", "Turn off %@", dev.name)
        case .lightEffect(let effect):
            let label: String
            switch effect.lowercased() {
            case "night": label = L10n.tr("月光模式", "Moonlight")
            case "day": label = L10n.tr("日光模式", "Daylight")
            default: label = effect
            }
            return L10n.format("%@·%@", "%@ · %@", dev.name, label)
        case .brightness(let pct): return L10n.format("%@·亮度%@%", "%@ · %@%", dev.name, String(pct))
        case .colorTemperature(let k): return L10n.format("%@·色温%@K", "%@ · %@K", dev.name, String(k))
        case .hvacMode(let mode):
            return L10n.format("%@·%@", "%@ · %@", dev.name, SmartDevice.localizeHVACMode(mode))
        case .targetTemperature(let t):
            let temperature = IntentReply.formatTemperature(L10n.temperatureNumber(t)) + L10n.temperatureSymbol
            return L10n.format("%@·%@", "%@ · %@", dev.name, temperature)
        case .activateScene: return nil
        case .fanSpeed(let v):
            return L10n.format("%@·风速%@", "%@ · Fan %@", dev.name, IntentReply.fanSpeedLabel(v))
        case .fanPercentage(let pct):
            return L10n.format("%@·风速%@%", "%@ · Fan %@%", dev.name, String(pct))
        case .coverPosition(let pct):
            if pct == 0 { return L10n.format("关闭%@", "Close %@", dev.name) }
            if pct == 100 { return L10n.format("打开%@", "Open %@", dev.name) }
            return L10n.format("%@·开至%@%", "%@ · %@%", dev.name, String(pct))
        case .oscillation(let on):
            return on
                ? L10n.format("%@·摇头", "%@ · Swing On", dev.name)
                : L10n.format("%@·停止摇头", "%@ · Swing Off", dev.name)
        case .brightnessStep, .temperatureStep: return nil
        }
    }
}
