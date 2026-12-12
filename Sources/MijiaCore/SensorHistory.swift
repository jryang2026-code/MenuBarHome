import Foundation
import Observation

/// Time window displayed by the expandable sensor trend chart.
public enum SensorHistoryWindow: String, CaseIterable, Codable, Equatable, Sendable, Identifiable {
    case last24Hours = "24h"
    case last7Days = "7d"

    public var id: String { rawValue }

    public var bucketCount: Int {
        switch self {
        case .last24Hours: return 24
        case .last7Days: return 7
        }
    }
}

/// Metric selectable in the sensor trend chart.
public enum SensorMetricKind: String, CaseIterable, Codable, Equatable, Sendable, Identifiable {
    case temperature = "temperature"
    case humidity = "humidity"

    public var id: String { rawValue }
}

/// One historical reading or pre-aggregated bucket returned by a backend provider (e.g. Xiaomi Cloud).
public struct SensorHistorySample: Codable, Equatable, Sendable {
    public let timestamp: Date
    public let temperature: Double?
    public let minTemperature: Double?
    public let maxTemperature: Double?
    public let humidity: Double?
    public let minHumidity: Double?
    public let maxHumidity: Double?

    public init(
        timestamp: Date,
        temperature: Double? = nil,
        minTemperature: Double? = nil,
        maxTemperature: Double? = nil,
        humidity: Double? = nil,
        minHumidity: Double? = nil,
        maxHumidity: Double? = nil
    ) {
        self.timestamp = timestamp
        self.temperature = temperature
        self.minTemperature = minTemperature ?? temperature
        self.maxTemperature = maxTemperature ?? temperature
        self.humidity = humidity
        self.minHumidity = minHumidity ?? humidity
        self.maxHumidity = maxHumidity ?? humidity
    }
}

/// One time-aligned slot in a sensor trend chart (`24h` hourly or `7d` daily).
public struct SensorHistoryPoint: Equatable, Sendable, Identifiable {
    public let bucketStart: Date
    public let temperature: Double?
    public let minTemperature: Double?
    public let maxTemperature: Double?
    public let humidity: Double?
    public let minHumidity: Double?
    public let maxHumidity: Double?

    public var id: Date { bucketStart }

    public var isObserved: Bool {
        temperature != nil || humidity != nil
    }

    public init(
        bucketStart: Date,
        temperature: Double? = nil,
        minTemperature: Double? = nil,
        maxTemperature: Double? = nil,
        humidity: Double? = nil,
        minHumidity: Double? = nil,
        maxHumidity: Double? = nil
    ) {
        self.bucketStart = bucketStart
        self.temperature = temperature
        self.minTemperature = minTemperature ?? temperature
        self.maxTemperature = maxTemperature ?? temperature
        self.humidity = humidity
        self.minHumidity = minHumidity ?? humidity
        self.maxHumidity = maxHumidity ?? humidity
    }

    public func value(for metric: SensorMetricKind) -> Double? {
        switch metric {
        case .temperature: return temperature
        case .humidity: return humidity
        }
    }

    public func range(for metric: SensorMetricKind) -> (min: Double, max: Double)? {
        switch metric {
        case .temperature:
            guard let lo = minTemperature ?? temperature, let hi = maxTemperature ?? temperature else { return nil }
            return (min(lo, hi), max(lo, hi))
        case .humidity:
            guard let lo = minHumidity ?? humidity, let hi = maxHumidity ?? humidity else { return nil }
            return (min(lo, hi), max(lo, hi))
        }
    }
}

/// Summary statistics across the observed points of a chart window.
public struct SensorMetricSummary: Equatable, Sendable {
    public let min: Double
    public let max: Double
    public let average: Double
    public let latest: Double
    public let observedCount: Int

    public init(min: Double, max: Double, average: Double, latest: Double, observedCount: Int) {
        self.min = min
        self.max = max
        self.average = average
        self.latest = latest
        self.observedCount = observedCount
    }
}

private struct SensorBucketRecord: Codable, Equatable, Sendable {
    var bucketStart: Date
    var temperatureSum: Double = 0
    var temperatureCount: Int = 0
    var minTemperature: Double?
    var maxTemperature: Double?
    var humiditySum: Double = 0
    var humidityCount: Int = 0
    var minHumidity: Double?
    var maxHumidity: Double?

    var temperature: Double? {
        guard temperatureCount > 0 else { return nil }
        return ((temperatureSum / Double(temperatureCount)) * 10).rounded() / 10
    }

    var humidity: Double? {
        guard humidityCount > 0 else { return nil }
        return ((humiditySum / Double(humidityCount)) * 10).rounded() / 10
    }

    private static func updateMetric(
        raw: Double?, lo rawLo: Double?, hi rawHi: Double?,
        threshold: Double, replace: Bool,
        sanitize: (Double?) -> Double?,
        sum: inout Double, count: inout Int, minVal: inout Double?, maxVal: inout Double?
    ) -> Bool {
        guard let v = sanitize(raw) else { return false }
        let prevAvg = count > 0 ? ((sum / Double(count)) * 10).rounded() / 10 : nil
        let prevMin = minVal, prevMax = maxVal
        let lo = sanitize(rawLo) ?? v, hi = sanitize(rawHi) ?? v
        if replace || count == 0 {
            sum = v; count = 1; minVal = min(lo, hi); maxVal = max(lo, hi)
        } else {
            sum += v; count += 1
            minVal = min(minVal ?? lo, min(lo, hi))
            maxVal = max(maxVal ?? hi, max(lo, hi))
        }
        let cur = ((sum / Double(count)) * 10).rounded() / 10
        return prevAvg == nil || abs(cur - (prevAvg ?? cur)) >= threshold || prevMin != minVal || prevMax != maxVal
    }

    private static func replaceMetric(
        incomingSum: Double, incomingCount: Int, incomingMin: Double?, incomingMax: Double?, incomingAvg: Double?,
        sum: inout Double, count: inout Int, minVal: inout Double?, maxVal: inout Double?, currentAvg: Double?
    ) -> Bool {
        guard incomingCount > 0 else { return false }
        let changed = currentAvg != incomingAvg || minVal != incomingMin || maxVal != incomingMax || count != incomingCount
        sum = incomingSum; count = incomingCount; minVal = incomingMin; maxVal = incomingMax
        return changed
    }

    mutating func addSample(
        temperature t: Double?, minTemp tLo: Double? = nil, maxTemp tHi: Double? = nil,
        humidity h: Double?, minHum hLo: Double? = nil, maxHum hHi: Double? = nil,
        replace: Bool = false
    ) -> Bool {
        let tChanged = Self.updateMetric(
            raw: t, lo: tLo, hi: tHi, threshold: 0.05, replace: replace,
            sanitize: SensorHistory.sanitizeTemperature,
            sum: &temperatureSum, count: &temperatureCount, minVal: &minTemperature, maxVal: &maxTemperature
        )
        let hChanged = Self.updateMetric(
            raw: h, lo: hLo, hi: hHi, threshold: 0.2, replace: replace,
            sanitize: SensorHistory.sanitizeHumidity,
            sum: &humiditySum, count: &humidityCount, minVal: &minHumidity, maxVal: &maxHumidity
        )
        return tChanged || hChanged
    }

    mutating func mergeReplacingMetrics(from incoming: SensorBucketRecord) -> Bool {
        let tChanged = Self.replaceMetric(
            incomingSum: incoming.temperatureSum, incomingCount: incoming.temperatureCount,
            incomingMin: incoming.minTemperature, incomingMax: incoming.maxTemperature, incomingAvg: incoming.temperature,
            sum: &temperatureSum, count: &temperatureCount, minVal: &minTemperature, maxVal: &maxTemperature, currentAvg: temperature
        )
        let hChanged = Self.replaceMetric(
            incomingSum: incoming.humiditySum, incomingCount: incoming.humidityCount,
            incomingMin: incoming.minHumidity, incomingMax: incoming.maxHumidity, incomingAvg: incoming.humidity,
            sum: &humiditySum, count: &humidityCount, minVal: &minHumidity, maxVal: &maxHumidity, currentAvg: humidity
        )
        return tChanged || hChanged
    }

    func toPoint() -> SensorHistoryPoint {
        SensorHistoryPoint(
            bucketStart: bucketStart,
            temperature: temperature,
            minTemperature: minTemperature ?? temperature,
            maxTemperature: maxTemperature ?? temperature,
            humidity: humidity,
            minHumidity: minHumidity ?? humidity,
            maxHumidity: maxHumidity ?? humidity
        )
    }
}

private struct SensorHistoryStored: Codable, Equatable, Sendable {
    var hourlyByDevice: [String: [SensorBucketRecord]] = [:]
    var dailyByDevice: [String: [SensorBucketRecord]] = [:]
    var cloudSyncedDevices: Set<String> = []
}

/// Local + Cloud merged time-series store for temperature and humidity sensors.
///
/// Local snapshots feed `record(devices:now:)` continuously while the app runs; opening a sensor's
/// chart drawer also triggers an on-demand cloud history fetch (`mergeCloudSamples`), filling in
/// hours or days reported by the home's Bluetooth/Zigbee gateway while the Mac was asleep.
@Observable
@MainActor
public final class SensorHistory {
    public static let retentionHours = 48
    public static let retentionDays = 14
    public static let storageKey = "sensor_history_v1"
    public static let cloudFetchCooldown: TimeInterval = 5 * 60

    private let defaults: UserDefaults
    private let calendar: Calendar
    private let persistDebounce: Duration
    private var persistTask: Task<Void, Never>?
    @ObservationIgnored private var lastPrunedHour: Date?
    private var stored: SensorHistoryStored
    private var lastCloudFetchAt: [String: Date] = [:]
    private var loadingKeys: Set<String> = []
    /// Active source connection namespace (e.g. HA server URL, Xiaomi Cloud account, or `"demo"`).
    /// Keeps identical device/entity IDs across different servers or accounts isolated.
    public private(set) var connectionScope: String
    /// Revision counter bumped on every mutation so SwiftUI views observing `SensorHistory` re-render.
    public private(set) var revision: Int = 0

    public init(
        defaults: UserDefaults = .standard,
        calendar: Calendar = .current,
        connectionScope: String = "default",
        persistDebounce: Duration = .zero
    ) {
        self.defaults = defaults
        self.calendar = calendar
        self.persistDebounce = persistDebounce
        let normalizedScope = connectionScope.trimmingCharacters(in: .whitespacesAndNewlines)
        self.connectionScope = normalizedScope.isEmpty ? "default" : normalizedScope
        let loaded = Self.decode(from: defaults)
        self.stored = Self.sanitized(loaded, calendar: calendar)
        if self.connectionScope != "default" {
            migrateUnscopedEntriesIfNeeded(to: self.connectionScope)
        }
    }

    /// Switches the active connection namespace so sensors from another Home Assistant server or
    /// backend do not display or overwrite the previous connection's history.
    public func setConnectionScope(_ scope: String) {
        let normalized = scope.trimmingCharacters(in: .whitespacesAndNewlines)
        let next = normalized.isEmpty ? "default" : normalized
        guard next != connectionScope else { return }
        if connectionScope == "default", next != "default" {
            migrateUnscopedEntriesIfNeeded(to: next)
        }
        connectionScope = next
        loadingKeys.removeAll()
        revision &+= 1
    }

    /// Migrates pre-scoped sensor history keys (bare device IDs without `"::"`) into the initial
    /// non-default connection namespace so upgrades do not hide existing Home Assistant or Xiaomi readings.
    private func migrateUnscopedEntriesIfNeeded(to scope: String) {
        guard !scope.isEmpty, scope != "default" else { return }
        func migrateMap(
            _ map: inout [String: [SensorBucketRecord]],
            retention: Int,
            sameBucket: (Date, Date) -> Bool
        ) -> Bool {
            var migrated = false
            for bareKey in map.keys.filter({ !$0.contains("::") }) {
                guard let legacy = map.removeValue(forKey: bareKey) else { continue }
                let targetKey = "\(scope)::\(bareKey)"
                if var existing = map[targetKey] {
                    for bucket in legacy where !existing.contains(where: { sameBucket($0.bucketStart, bucket.bucketStart) }) {
                        existing.append(bucket)
                    }
                    existing.sort { $0.bucketStart < $1.bucketStart }
                    map[targetKey] = Array(existing.suffix(retention))
                } else {
                    map[targetKey] = legacy
                }
                migrated = true
            }
            return migrated
        }
        var didMigrate = migrateMap(&stored.hourlyByDevice, retention: Self.retentionHours, sameBucket: isSameHour)
        didMigrate = migrateMap(&stored.dailyByDevice, retention: Self.retentionDays) { calendar.isDate($0, inSameDayAs: $1) } || didMigrate
        for bareKey in stored.cloudSyncedDevices.filter({ !$0.contains("::") }) {
            stored.cloudSyncedDevices.remove(bareKey)
            stored.cloudSyncedDevices.insert("\(scope)::\(bareKey)")
            didMigrate = true
        }
        if didMigrate { persist() }
    }

    // MARK: - Local Snapshot Recording

    private func upsertSample(
        in buckets: inout [SensorBucketRecord],
        bucketStart: Date,
        temperature: Double?,
        humidity: Double?,
        sameBucket: (Date, Date) -> Bool
    ) -> Bool {
        if let last = buckets.indices.last, buckets[last].bucketStart == bucketStart,
           last == 0 || !sameBucket(buckets[last - 1].bucketStart, bucketStart) {
            return buckets[last].addSample(temperature: temperature, humidity: humidity)
        }
        if let idx = buckets.firstIndex(where: { sameBucket($0.bucketStart, bucketStart) }) {
            return buckets[idx].addSample(temperature: temperature, humidity: humidity)
        }
        var bucket = SensorBucketRecord(bucketStart: bucketStart)
        _ = bucket.addSample(temperature: temperature, humidity: humidity)
        buckets.append(bucket)
        lastPrunedHour = nil
        return true
    }

    public func record(devices: [SmartDevice], now: Date = Date()) {
        let hourStart = startOfHour(for: now)
        let dayStart = calendar.startOfDay(for: now)
        var shouldPersist = false

        for device in devices {
            guard device.isOnline, !device.telemetryStale, case .sensor(let spec) = device.kind else { continue }
            let t = Self.sanitizeTemperature(spec.temperature)
            let h = Self.sanitizeHumidity(spec.humidity)
            guard t != nil || h != nil else { continue }
            let key = scopedKey(for: device.id)
            if upsertSample(in: &stored.hourlyByDevice[key, default: []], bucketStart: hourStart, temperature: t, humidity: h, sameBucket: isSameHour) {
                shouldPersist = true
            }
            if upsertSample(in: &stored.dailyByDevice[key, default: []], bucketStart: dayStart, temperature: t, humidity: h, sameBucket: { calendar.isDate($0, inSameDayAs: $1) }) {
                shouldPersist = true
            }
        }

        guard shouldPersist else { return }
        if lastPrunedHour != hourStart { prune(now: now) }
        schedulePersist()
        revision &+= 1
    }

    // MARK: - Cloud History Merging

    private func bucketStart(_ date: Date, window: SensorHistoryWindow) -> Date {
        window == .last24Hours ? startOfHour(for: date) : calendar.startOfDay(for: date)
    }

    private func bucketIndices(_ buckets: [SensorBucketRecord], window: SensorHistoryWindow) -> [Date: Int] {
        var indices = [Date: Int](minimumCapacity: buckets.count)
        for index in buckets.indices.reversed() {
            indices[bucketStart(buckets[index].bucketStart, window: window)] = index
        }
        return indices
    }

    public func mergeCloudSamples(
        deviceId: String,
        window: SensorHistoryWindow,
        samples: [SensorHistorySample],
        now: Date = Date()
    ) {
        lastCloudFetchAt[syncKey(deviceId: deviceId, window: window)] = now
        guard !samples.isEmpty else { revision &+= 1; return }

        let key = scopedKey(for: deviceId)
        var aggregatedIncoming: [Date: SensorBucketRecord] = [:]

        for sample in samples {
            let t = Self.sanitizeTemperature(sample.temperature)
            let h = Self.sanitizeHumidity(sample.humidity)
            guard t != nil || h != nil else { continue }
            let bucketDate = bucketStart(sample.timestamp, window: window)
            _ = aggregatedIncoming[bucketDate, default: SensorBucketRecord(bucketStart: bucketDate)].addSample(
                temperature: t, minTemp: sample.minTemperature, maxTemp: sample.maxTemperature,
                humidity: h, minHum: sample.minHumidity, maxHum: sample.maxHumidity, replace: false
            )
        }

        guard !aggregatedIncoming.isEmpty else { revision &+= 1; return }

        var didChange = false
        var existing = (window == .last24Hours ? stored.hourlyByDevice[key] : stored.dailyByDevice[key]) ?? []
        let indices = bucketIndices(existing, window: window)
        for (date, incoming) in aggregatedIncoming {
            if let idx = indices[date] {
                if existing[idx].mergeReplacingMetrics(from: incoming) { didChange = true }
            } else {
                existing.append(incoming)
                didChange = true
            }
        }
        if window == .last24Hours { stored.hourlyByDevice[key] = existing } else { stored.dailyByDevice[key] = existing }

        if stored.cloudSyncedDevices.insert(key).inserted { didChange = true }
        if didChange { prune(now: now); persist() }
        revision &+= 1
    }

    // MARK: - Reading

    public func points(
        forDevice deviceId: String,
        window: SensorHistoryWindow,
        now: Date = Date()
    ) -> [SensorHistoryPoint] {
        _ = revision
        let key = scopedKey(for: deviceId)
        let count = window.bucketCount
        let isHourly = window == .last24Hours
        let component: Calendar.Component = isHourly ? .hour : .day
        let anchor = bucketStart(now, window: window)
        guard let firstSlot = calendar.date(byAdding: component, value: -(count - 1), to: anchor) else { return [] }
        let buckets = (isHourly ? stored.hourlyByDevice[key] : stored.dailyByDevice[key]) ?? []
        let indices = bucketIndices(buckets, window: window)
        var result: [SensorHistoryPoint] = []
        result.reserveCapacity(count)
        for offset in 0..<count {
            guard let slot = calendar.date(byAdding: component, value: offset, to: firstSlot) else { continue }
            if !indices.isEmpty, let index = indices[bucketStart(slot, window: window)] {
                result.append(buckets[index].toPoint())
            } else {
                result.append(SensorHistoryPoint(bucketStart: slot))
            }
        }
        return result
    }

    public func summary(
        forDevice deviceId: String,
        window: SensorHistoryWindow,
        metric: SensorMetricKind,
        now: Date = Date()
    ) -> SensorMetricSummary? {
        Self.summary(points: points(forDevice: deviceId, window: window, now: now), metric: metric)
    }

    public static func summary(points: [SensorHistoryPoint], metric: SensorMetricKind) -> SensorMetricSummary? {
        var sum = 0.0
        var observedCount = 0
        var lo = Double.infinity
        var hi = -Double.infinity
        var latest: Double?

        for pt in points {
            guard let v = pt.value(for: metric) else { continue }
            sum += v
            observedCount += 1
            latest = v
            if let r = pt.range(for: metric) {
                lo = min(lo, r.min)
                hi = max(hi, r.max)
            } else {
                lo = min(lo, v)
                hi = max(hi, v)
            }
        }
        guard let latest, lo.isFinite, hi.isFinite else { return nil }
        let avg = ((sum / Double(observedCount)) * 10).rounded() / 10
        return SensorMetricSummary(
            min: lo,
            max: hi,
            average: avg,
            latest: latest,
            observedCount: observedCount
        )
    }

    public func hasCloudHistory(forDevice deviceId: String) -> Bool {
        _ = revision
        return stored.cloudSyncedDevices.contains(scopedKey(for: deviceId))
    }

    public func isLoading(deviceId: String, window: SensorHistoryWindow) -> Bool {
        _ = revision
        return loadingKeys.contains(syncKey(deviceId: deviceId, window: window))
    }

    public func setLoading(_ loading: Bool, deviceId: String, window: SensorHistoryWindow) {
        let key = syncKey(deviceId: deviceId, window: window)
        if loading {
            loadingKeys.insert(key)
        } else {
            loadingKeys.remove(key)
        }
        revision &+= 1
    }

    public func shouldFetchCloud(
        deviceId: String,
        window: SensorHistoryWindow,
        now: Date = Date(),
        cooldown: TimeInterval = SensorHistory.cloudFetchCooldown
    ) -> Bool {
        let key = syncKey(deviceId: deviceId, window: window)
        if loadingKeys.contains(key) { return false }
        if let last = lastCloudFetchAt[key], now.timeIntervalSince(last) < cooldown {
            return false
        }
        return true
    }

    public func clear() {
        persistTask?.cancel()
        persistTask = nil
        stored = SensorHistoryStored()
        lastCloudFetchAt.removeAll()
        loadingKeys.removeAll()
        persistNow()
        revision &+= 1
    }

    public func flushPendingPersist() {
        guard persistTask != nil else { return }
        persistTask?.cancel()
        persistTask = nil
        persistNow()
    }

    // MARK: - Helpers & Persistence

    public nonisolated static func sanitizeTemperature(_ value: Double?) -> Double? {
        guard let value, value.isFinite, value >= -50, value <= 100 else { return nil }
        return (value * 10).rounded() / 10
    }

    public nonisolated static func sanitizeHumidity(_ value: Double?) -> Double? {
        guard let value, value.isFinite, value >= 0, value <= 100 else { return nil }
        return (value * 10).rounded() / 10
    }

    private func scopedKey(for deviceId: String) -> String {
        guard !connectionScope.isEmpty, connectionScope != "default" else {
            return deviceId
        }
        return "\(connectionScope)::\(deviceId)"
    }

    private func syncKey(deviceId: String, window: SensorHistoryWindow) -> String {
        "\(scopedKey(for: deviceId))|\(window.rawValue)"
    }

    private func startOfHour(for date: Date) -> Date {
        let comps = calendar.dateComponents([.year, .month, .day, .hour], from: date)
        return calendar.date(from: comps) ?? date
    }

    private func isSameHour(_ lhs: Date, _ rhs: Date) -> Bool {
        if lhs == rhs { return true }
        return abs(startOfHour(for: lhs).timeIntervalSince(startOfHour(for: rhs))) < 1
    }

    private func pruneMap(
        _ map: inout [String: [SensorBucketRecord]],
        retention: Int,
        keep: (SensorBucketRecord) -> Bool
    ) {
        for (deviceId, buckets) in map {
            var trimmed = buckets.filter(keep).sorted { $0.bucketStart < $1.bucketStart }
            if trimmed.count > retention { trimmed.removeFirst(trimmed.count - retention) }
            map[deviceId] = trimmed.isEmpty ? nil : trimmed
        }
    }

    private func prune(now: Date) {
        let hourStart = startOfHour(for: now)
        lastPrunedHour = hourStart
        let hourCutoff = calendar.date(byAdding: .hour, value: -(Self.retentionHours - 1), to: hourStart) ?? .distantPast
        pruneMap(&stored.hourlyByDevice, retention: Self.retentionHours) { $0.bucketStart >= hourCutoff }
        let dayCutoff = calendar.date(byAdding: .day, value: -(Self.retentionDays - 1), to: calendar.startOfDay(for: now)) ?? .distantPast
        pruneMap(&stored.dailyByDevice, retention: Self.retentionDays) { calendar.startOfDay(for: $0.bucketStart) >= dayCutoff }
    }

    private func schedulePersist() {
        guard persistDebounce > .zero else {
            persistNow()
            return
        }
        guard persistTask == nil else { return }
        let delay = persistDebounce
        persistTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled, let self else { return }
            self.persistTask = nil
            self.persistNow()
        }
    }

    private func persist() {
        persistTask?.cancel()
        persistTask = nil
        persistNow()
    }

    private func persistNow() {
        guard let data = try? JSONEncoder().encode(stored) else { return }
        defaults.set(data, forKey: Self.storageKey)
    }

    private static func decode(from defaults: UserDefaults) -> SensorHistoryStored {
        guard let data = defaults.data(forKey: storageKey),
              let decoded = try? JSONDecoder().decode(SensorHistoryStored.self, from: data) else {
            return SensorHistoryStored()
        }
        return decoded
    }

    private static func sanitizeMap(_ map: inout [String: [SensorBucketRecord]], retention: Int) {
        for (deviceId, buckets) in map {
            let valid = buckets.filter { $0.temperatureCount > 0 || $0.humidityCount > 0 }.sorted { $0.bucketStart < $1.bucketStart }
            map[deviceId] = valid.isEmpty ? nil : Array(valid.suffix(retention))
        }
    }

    private static func sanitized(_ stored: SensorHistoryStored, calendar: Calendar) -> SensorHistoryStored {
        var result = stored
        sanitizeMap(&result.hourlyByDevice, retention: retentionHours)
        sanitizeMap(&result.dailyByDevice, retention: retentionDays)
        return result
    }
}
