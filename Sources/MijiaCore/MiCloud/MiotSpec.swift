import Foundation
import os

// MARK: - MIoT Spec Model (miot-spec.org instance JSON)

/// Segment 3 of a MIoT URN (`urn:miot-spec-v2:property:brightness:0000000D:...` → `brightness`).
func miotShortName(_ urn: String) -> String {
    let utf8 = urn.utf8
    var colons = 0
    var start = utf8.startIndex
    var idx = utf8.startIndex
    while idx < utf8.endIndex {
        if utf8[idx] == UInt8(ascii: ":") {
            colons += 1
            let next = utf8.index(after: idx)
            if colons == 3 {
                start = next
            } else if colons == 4 {
                return String(urn[start..<idx])
            }
        }
        idx = utf8.index(after: idx)
    }
    return colons == 3 ? String(urn[start...]) : urn
}

public struct MiotValueListItem: Codable, Equatable, Sendable {
    public var value: Int
    public var description: String

    public init(value: Int, description: String) {
        self.value = value
        self.description = description
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        if let i = try? c.decode(Int.self, forKey: .value) {
            value = i
        } else {
            let number = try c.decode(Double.self, forKey: .value)
            guard let i = Int(exactly: number.rounded(.towardZero)) else {
                throw DecodingError.dataCorruptedError(
                    forKey: .value,
                    in: c,
                    debugDescription: "value-list value is outside the supported integer range"
                )
            }
            value = i
        }
        description = (try? c.decode(String.self, forKey: .description)) ?? ""
    }
}

public struct MiotProperty: Codable, Equatable, Sendable {
    public var iid: Int
    public var type: String {
        didSet { shortName = miotShortName(type) }
    }
    public private(set) var shortName: String
    public var description: String?
    public var format: String
    public var access: [String]
    public var valueRange: [Double]?
    public var valueList: [MiotValueListItem]?
    public var unit: String?
    public var comment: String?

    enum CodingKeys: String, CodingKey {
        case iid, type, description, format, access, unit, comment
        case valueRange = "value-range"
        case valueList = "value-list"
    }

    public init(
        iid: Int, type: String, description: String? = nil, format: String, access: [String],
        valueRange: [Double]? = nil, valueList: [MiotValueListItem]? = nil, unit: String? = nil,
        comment: String? = nil
    ) {
        self.iid = iid
        self.type = type
        self.shortName = miotShortName(type)
        self.description = description
        self.format = format
        self.access = access
        self.valueRange = valueRange
        self.valueList = valueList
        self.unit = unit
        self.comment = comment
    }

    /// The bundled fallback table writes `valueRange` / `valueList`, the cloud writes the kebab
    /// case; Windows accepts both, so this decoder does too (#26).
    private enum CamelCaseKeys: String, CodingKey {
        case valueRange
        case valueList
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        iid = try c.decode(Int.self, forKey: .iid)
        type = try c.decode(String.self, forKey: .type)
        shortName = miotShortName(type)
        description = try? c.decode(String.self, forKey: .description)
        format = (try? c.decode(String.self, forKey: .format)) ?? "string"
        access = (try? c.decode([String].self, forKey: .access)) ?? []
        let camel = try? decoder.container(keyedBy: CamelCaseKeys.self)
        valueRange = (try? c.decode([Double].self, forKey: .valueRange))
            ?? (try? camel?.decode([Double].self, forKey: .valueRange)) ?? nil
        valueList = (try? c.decode([MiotValueListItem].self, forKey: .valueList))
            ?? (try? camel?.decode([MiotValueListItem].self, forKey: .valueList)) ?? nil
        unit = try? c.decode(String.self, forKey: .unit)
        comment = try? c.decode(String.self, forKey: .comment)
    }

    public var isReadable: Bool { access.contains("read") }
    public var isWritable: Bool { access.contains("write") }
    public var rangeMin: Double? { valueRange.flatMap { $0.count >= 2 ? $0[0] : nil } }
    public var rangeMax: Double? { valueRange.flatMap { $0.count >= 2 ? $0[1] : nil } }
    public var rangeStep: Double? { valueRange.flatMap { $0.count >= 3 ? $0[2] : nil } }
    public var isIntegerFormat: Bool { format.hasPrefix("int") || format.hasPrefix("uint") }

    public func description(forValue v: Int) -> String? {
        valueList?.first { $0.value == v }?.description
    }
}

public struct MiotAction: Codable, Equatable, Sendable {
    public var inputProperties: [Int]
    enum CodingKeys: String, CodingKey { case iid, type, description; case inputProperties = "in" }
    public var iid: Int
    public var type: String {
        didSet { shortName = miotShortName(type) }
    }
    public private(set) var shortName: String
    public var description: String?

    public init(iid: Int, type: String, description: String? = nil, inputProperties: [Int] = []) {
        self.inputProperties = inputProperties
        self.iid = iid
        self.type = type
        self.shortName = miotShortName(type)
        self.description = description
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        iid = try c.decode(Int.self, forKey: .iid)
        type = try c.decode(String.self, forKey: .type)
        shortName = miotShortName(type)
        description = try c.decodeIfPresent(String.self, forKey: .description)
        inputProperties = try c.decodeIfPresent([Int].self, forKey: .inputProperties) ?? []
    }
}

public struct MiotEvent: Codable, Equatable, Sendable {
    public var iid: Int
    public var type: String {
        didSet { shortName = miotShortName(type) }
    }
    public private(set) var shortName: String
    public var description: String?
    public var arguments: [Int]

    enum CodingKeys: String, CodingKey { case iid, type, description, arguments }

    public init(iid: Int, type: String, description: String? = nil, arguments: [Int] = []) {
        self.iid = iid
        self.type = type
        self.shortName = miotShortName(type)
        self.description = description
        self.arguments = arguments
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        iid = try c.decode(Int.self, forKey: .iid)
        type = try c.decode(String.self, forKey: .type)
        shortName = miotShortName(type)
        description = try c.decodeIfPresent(String.self, forKey: .description)
        arguments = try c.decodeIfPresent([Int].self, forKey: .arguments) ?? []
    }
}

public struct MiotService: Codable, Equatable, Sendable {
    public var iid: Int
    public var type: String {
        didSet { shortName = miotShortName(type) }
    }
    public private(set) var shortName: String
    public var description: String?
    public var properties: [MiotProperty]
    public var actions: [MiotAction]
    public var events: [MiotEvent]

    enum CodingKeys: String, CodingKey { case iid, type, description, properties, actions, events }

    public init(
        iid: Int,
        type: String,
        description: String? = nil,
        properties: [MiotProperty] = [],
        actions: [MiotAction] = [],
        events: [MiotEvent] = []
    ) {
        self.iid = iid
        self.type = type
        self.shortName = miotShortName(type)
        self.description = description
        self.properties = properties
        self.actions = actions
        self.events = events
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        iid = try c.decode(Int.self, forKey: .iid)
        type = try c.decode(String.self, forKey: .type)
        shortName = miotShortName(type)
        description = try? c.decode(String.self, forKey: .description)
        properties = (try? c.decode([MiotProperty].self, forKey: .properties)) ?? []
        actions = (try? c.decode([MiotAction].self, forKey: .actions)) ?? []
        events = (try? c.decode([MiotEvent].self, forKey: .events)) ?? []
    }

    public func property(named name: String) -> MiotProperty? {
        properties.first { $0.shortName == name }
    }

    public func action(named name: String) -> MiotAction? {
        actions.first { $0.shortName == name }
    }

    public func event(named name: String) -> MiotEvent? {
        events.first { $0.shortName == name }
    }
}

public struct MiotDeviceSpec: Codable, Equatable, Sendable {
    public var type: String {
        didSet { shortName = miotShortName(type) }
    }
    public private(set) var shortName: String
    public var description: String?
    public var services: [MiotService]

    enum CodingKeys: String, CodingKey { case type, description, services }

    public init(type: String, description: String? = nil, services: [MiotService]) {
        self.type = type
        self.shortName = miotShortName(type)
        self.description = description
        self.services = services
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        type = try c.decode(String.self, forKey: .type)
        shortName = miotShortName(type)
        description = try c.decodeIfPresent(String.self, forKey: .description)
        services = try c.decode([MiotService].self, forKey: .services)
    }

    public func service(iid: Int) -> MiotService? {
        services.first { $0.iid == iid }
    }

    public func services(named name: String) -> [MiotService] {
        services.filter { $0.shortName == name }
    }

    /// Fallback spec for legacy Xiaomi models whose miot-spec.org instance remains in `debug`
    /// status (e.g. `yunmi.kettle.v1`) and is omitted from the `status=released` index.
    /// The canonical table lives in `Shared/fallbackSpecs.json` (`Resources/fallbackSpecs.json`), and
    /// every guessed property stays read-only (#154, #26).
    public static func inferFallbackSpec(model: String) -> MiotDeviceSpec? {
        MiotFallbackSpec.spec(for: model)
    }
}

// MARK: - Spec Source & Disk-Cached Store

public protocol MiotSpecSource: Sendable {
    /// `specType` is the URN the cloud device list sometimes includes; when absent the model is looked up.
    func spec(model: String, specType: String?) async throws -> MiotDeviceSpec?
}

public actor MiotSpecStore: MiotSpecSource {
    public static let defaultMirrorBaseURLs: [URL] = [
        URL(string: "https://miot-spec.org")!,
        URL(string: "https://spec.miot-spec.com")!,
    ]

    public static let indexCacheFileName = "miot-instances-all-v2.json"
    private static let legacyIndexCacheFileName = "miot-instances.json"
    /// Versioned like the index cache so an older payload cannot poison a newer schema.
    private static let multiLanguageCacheVersion = 1

    public static let defaultMaxCachedTranslations = 64
    private static let maxResolvedModelsCacheSize = 512

    private let logger = Logger(subsystem: "com.jryang1997.MenuBarMijia", category: "MiotSpec")
    private let transport: any MiHTTPTransport
    private let cacheDirectory: URL
    private let indexMaxAge: TimeInterval
    private let specMaxAge: TimeInterval
    private let ttlJitterFraction: Double
    private let mirrorBaseURLs: [URL]
    private let patches: MiotSpecPatches
    private let now: @Sendable () -> Date
    private let jitterRandom: @Sendable () -> Double
    private let indexRetentionDuration: Duration
    private let maxCachedTranslations: Int

    private var typeByModel: [String: String]?
    private var resolvedTypeByModel: [String: String] = [:]
    private var indexEvictionTask: (UUID, Task<Void, Never>)?
    private var indexTask: Task<([String: String], Bool), any Error>?
    private var specByType: [String: MiotDeviceSpec] = [:]
    private var translationsByType: [String: MiotSpecMultiLanguage] = [:]
    private var translationAccessOrder: [String] = []
    private var translationTasksByType: [String: (UUID, Task<Void, Never>)] = [:]
    private var jitteredTTLByKey: [String: TimeInterval] = [:]

    var hasRetainedTypeIndexForTesting: Bool { typeByModel != nil }
    var cachedTranslationCountForTesting: Int { translationsByType.count }

    public static var defaultCacheDirectory: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("MenuBarMijia", isDirectory: true)
    }

    public init(
        transport: any MiHTTPTransport = URLSessionMiTransport(timeout: 60),
        cacheDirectory: URL = MiotSpecStore.defaultCacheDirectory,
        indexMaxAge: TimeInterval = 7 * 24 * 3600,
        specMaxAge: TimeInterval = 30 * 24 * 3600,
        ttlJitterFraction: Double = 0.15,
        mirrorBaseURLs: [URL] = MiotSpecStore.defaultMirrorBaseURLs,
        patches: MiotSpecPatches = .shared,
        now: @escaping @Sendable () -> Date = { Date() },
        jitterRandom: @escaping @Sendable () -> Double = { Double.random(in: -1.0...1.0) },
        indexRetentionDuration: Duration = .seconds(30),
        maxCachedTranslations: Int = MiotSpecStore.defaultMaxCachedTranslations
    ) {
        self.transport = transport
        self.cacheDirectory = cacheDirectory
        self.indexMaxAge = indexMaxAge
        self.specMaxAge = specMaxAge
        self.ttlJitterFraction = ttlJitterFraction
        self.mirrorBaseURLs = mirrorBaseURLs.isEmpty ? Self.defaultMirrorBaseURLs : mirrorBaseURLs
        self.patches = patches
        self.now = now
        self.jitterRandom = jitterRandom
        self.indexRetentionDuration = max(.zero, indexRetentionDuration)
        self.maxCachedTranslations = max(1, maxCachedTranslations)
    }

    public func spec(model: String, specType: String?) async throws -> MiotDeviceSpec? {
        let type: String
        if let specType, !specType.isEmpty {
            type = specType
        } else if let cached = resolvedTypeByModel[model] {
            type = cached
        } else {
            let (index, isFresh) = try await typeIndex()
            guard let found = index[model] else {
                return localizedFallbackSpec(model: model)
            }
            if isFresh {
                if resolvedTypeByModel.count >= Self.maxResolvedModelsCacheSize {
                    resolvedTypeByModel.removeAll(keepingCapacity: true)
                }
                resolvedTypeByModel[model] = found
            }
            type = found
        }
        if let loaded = try? await instance(type: type) {
            return localized(loaded, type: type, model: model)
        }
        return localizedFallbackSpec(model: model)
    }

    private func localized(_ spec: MiotDeviceSpec, type: String, model: String) -> MiotDeviceSpec {
        if translationsByType[type] == nil {
            loadCachedMultiLanguage(type: type, allowStale: false)
        }
        let translated: MiotDeviceSpec
        if let translations = translationsByType[type] {
            touchTranslationAccessOrder(type)
            translated = MiotSpecLocalization.apply(
                to: spec, translations: translations, language: L10n.currentLanguage
            )
        } else {
            translated = spec
        }
        // Declarative patches are applied last so they always beat official translations (#480).
        return patches.apply(to: translated, model: model)
    }

    private func localizedFallbackSpec(model: String) -> MiotDeviceSpec? {
        MiotDeviceSpec.inferFallbackSpec(model: model).map { patches.apply(to: $0, model: model) }
    }

    func effectiveTTL(forKey cacheKey: String, base: TimeInterval) -> TimeInterval {
        guard base > 0 else { return 0 }
        if let cached = jitteredTTLByKey[cacheKey] { return cached }
        let clampedFraction = min(0.5, max(0.0, ttlJitterFraction))
        let delta = clampedFraction > 0 ? max(-1.0, min(1.0, jitterRandom())) * clampedFraction : 0.0
        let ttl = max(1.0, base * (1.0 + delta))
        jitteredTTLByKey[cacheKey] = ttl
        return ttl
    }

    private func isFreshCacheFile(_ file: URL, cacheKey: String, baseMaxAge: TimeInterval) -> Bool {
        let ttl = effectiveTTL(forKey: cacheKey, base: baseMaxAge)
        guard ttl > 0 else { return false }
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: file.path),
              let modified = attrs[.modificationDate] as? Date else {
            return false
        }
        let age = now().timeIntervalSince(modified)
        return age >= 0 && age < ttl
    }

    private func typeIndex() async throws -> ([String: String], Bool) {
        if let typeByModel {
            scheduleTypeIndexEviction()
            return (typeByModel, true)
        }
        // Actor reentrancy: concurrent spec lookups would otherwise each download the 2 MB index.
        if let indexTask { return try await indexTask.value }
        let task = Task { try await self.loadTypeIndex() }
        indexTask = task
        defer { indexTask = nil }
        let (index, isFresh) = try await task.value
        if isFresh, indexRetentionDuration > .zero {
            typeByModel = index
            scheduleTypeIndexEviction()
        }
        return (index, isFresh)
    }

    private func scheduleTypeIndexEviction() {
        indexEvictionTask?.1.cancel()
        guard indexRetentionDuration > .zero else {
            typeByModel = nil
            indexEvictionTask = nil
            return
        }
        let token = UUID()
        let retention = indexRetentionDuration
        let task = Task<Void, Never> { [weak self] in
            try? await Task.sleep(for: retention)
            guard !Task.isCancelled else { return }
            await self?.clearRetainedTypeIndex(token: token)
        }
        indexEvictionTask = (token, task)
    }

    func clearRetainedTypeIndex(token: UUID) {
        guard indexEvictionTask?.0 == token else { return }
        typeByModel = nil
        indexEvictionTask = nil
    }

    private func loadTypeIndex() async throws -> ([String: String], Bool) {
        let file = cacheDirectory.appendingPathComponent(Self.indexCacheFileName)
        let cachedIndex = (try? Data(contentsOf: file)).flatMap(Self.decodeValidInstanceIndex)
        // A modification date in the future (clock skew, copied file) would otherwise keep a stale
        // index forever, so only a non-negative age counts as fresh.
        if let cachedIndex, isFreshCacheFile(file, cacheKey: "__index_all_v2__", baseMaxAge: indexMaxAge) {
            logger.info("MIoT instance index loaded from fresh cache: \(cachedIndex.count, privacy: .public) models")
            return (cachedIndex, true)
        }
        do {
            let (fetched, index) = try await fetchInstanceIndexPayload()
            writeCache(fetched, to: file)
            logger.info("MIoT instance index loaded: \(index.count, privacy: .public) models")
            return (index, true)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            if let cachedIndex {
                logger.warning("MIoT instance index refresh failed, using stale cached index (\(cachedIndex.count, privacy: .public) models): \(error.localizedDescription, privacy: .public)")
                return (cachedIndex, false)
            }
            let legacyFile = cacheDirectory.appendingPathComponent(Self.legacyIndexCacheFileName)
            if let legacyIndex = (try? Data(contentsOf: legacyFile)).flatMap(Self.decodeValidInstanceIndex) {
                logger.warning("MIoT instance index refresh failed, using stale legacy cached index (\(legacyIndex.count, privacy: .public) models): \(error.localizedDescription, privacy: .public)")
                return (legacyIndex, false)
            }
            throw error
        }
    }

    private func fetchInstanceIndexPayload() async throws -> (Data, [String: String]) {
        do {
            let result = try await fetchWithMirrorFallback(
                path: "miot-spec-v2/instances",
                queryItems: [URLQueryItem(name: "status", value: "all")],
                parse: Self.decodeValidInstanceIndex
            )
            return result
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            logger.warning("MIoT status=all index fetch failed, falling back to status=released: \(error.localizedDescription, privacy: .public)")
            let result = try await fetchWithMirrorFallback(
                path: "miot-spec-v2/instances",
                queryItems: [URLQueryItem(name: "status", value: "released")],
                parse: Self.decodeValidInstanceIndex
            )
            return result
        }
    }

    private static func decodeValidInstanceIndex(_ data: Data) -> [String: String]? {
        let index = parseInstanceIndex(data)
        return index.isEmpty ? nil : index
    }

    private static func statusRank(_ status: String?) -> Int {
        guard let raw = status?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !raw.isEmpty else {
            return 2
        }
        switch raw {
        case "released": return 3
        case "preview": return 1
        default: return 0
        }
    }

    /// Best instance per model: `released` preferred over `preview`/`debug`; highest `version` within the same status.
    public static func parseInstanceIndex(_ data: Data) -> [String: String] {
        struct Entry: Decodable { let model: String; let version: Int; let type: String; let status: String? }
        struct Root: Decodable { let instances: [Entry] }
        guard let root = try? JSONDecoder().decode(Root.self, from: data) else { return [:] }
        var best: [String: (rank: Int, version: Int, type: String)] = [:]
        for e in root.instances where !e.model.isEmpty && !e.type.isEmpty {
            let rank = statusRank(e.status)
            if let prev = best[e.model] {
                if rank > prev.rank || (rank == prev.rank && e.version > prev.version) {
                    best[e.model] = (rank, e.version, e.type)
                }
            } else {
                best[e.model] = (rank, e.version, e.type)
            }
        }
        return best.mapValues(\.type)
    }

    private func instance(type: String) async throws -> MiotDeviceSpec? {
        if let cached = specByType[type] { return cached }
        let file = specCacheFile(type: type)
        let cachedSpec = (try? Data(contentsOf: file)).flatMap { try? JSONDecoder().decode(MiotDeviceSpec.self, from: $0) }
        if let cachedSpec, isFreshCacheFile(file, cacheKey: type, baseMaxAge: specMaxAge) {
            specByType[type] = cachedSpec
            loadCachedMultiLanguage(type: type, allowStale: false)
            return cachedSpec
        }
        do {
            let (fetched, spec) = try await fetchWithMirrorFallback(
                path: "miot-spec-v2/instance",
                queryItems: [URLQueryItem(name: "type", value: type)]
            ) { payload in
                try? JSONDecoder().decode(MiotDeviceSpec.self, from: payload)
            }
            writeCache(fetched, to: file)
            specByType[type] = spec
            // Translations are fetched only when this spec itself was fetched/refreshed, but the
            // optional request must never delay an otherwise usable spec.
            startMultiLanguageRefresh(type: type)
            return spec
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            guard let cachedSpec else { throw error }
            loadCachedMultiLanguage(type: type, allowStale: true)
            logger.warning("MIoT spec refresh failed for \(type, privacy: .public), using stale cached spec: \(error.localizedDescription, privacy: .public)")
            return cachedSpec
        }
    }

    private func cacheFileName(for type: String) -> String {
        type.replacingOccurrences(of: ":", with: "_") + ".json"
    }

    private func specCacheFile(type: String) -> URL {
        cacheDirectory.appendingPathComponent("instances", isDirectory: true)
            .appendingPathComponent(cacheFileName(for: type))
    }

    private func multiLanguageCacheFile(type: String) -> URL {
        cacheDirectory.appendingPathComponent("multiLanguage-v\(Self.multiLanguageCacheVersion)", isDirectory: true)
            .appendingPathComponent(cacheFileName(for: type))
    }

    private func cachedMultiLanguage(type: String) -> MiotSpecMultiLanguage? {
        (try? Data(contentsOf: multiLanguageCacheFile(type: type)))
            .flatMap { try? JSONDecoder().decode(MiotSpecMultiLanguage.self, from: $0) }
    }

    private func multiLanguageCacheKey(for type: String) -> String {
        "__multilanguage_v\(Self.multiLanguageCacheVersion)__:\(type)"
    }

    private func storeTranslation(_ document: MiotSpecMultiLanguage, for type: String) {
        translationsByType[type] = document
        touchTranslationAccessOrder(type)
        while translationsByType.count > maxCachedTranslations, !translationAccessOrder.isEmpty {
            let evicted = translationAccessOrder.removeFirst()
            if evicted != type {
                translationsByType.removeValue(forKey: evicted)
            }
        }
    }

    private func touchTranslationAccessOrder(_ type: String) {
        if let existing = translationAccessOrder.firstIndex(of: type) {
            translationAccessOrder.remove(at: existing)
        }
        translationAccessOrder.append(type)
    }

    private func startMultiLanguageRefresh(type: String) {
        let token = UUID()
        let task = Task<Void, Never> { [weak self] in
            await self?.refreshMultiLanguage(type: type, token: token)
        }
        translationTasksByType[type] = (token, task)
    }

    /// Test hook: lets a spec resolve without waiting on the optional translation, then await it.
    internal func waitForMultiLanguageRefresh(type: String) async {
        await translationTasksByType[type]?.1.value
    }

    private func loadCachedMultiLanguage(type: String, allowStale: Bool) {
        guard translationsByType[type] == nil, let cached = cachedMultiLanguage(type: type) else { return }
        let file = multiLanguageCacheFile(type: type)
        // A stale cache is only reused when the spec refresh itself failed (offline).
        if allowStale || isFreshCacheFile(
            file, cacheKey: multiLanguageCacheKey(for: type), baseMaxAge: specMaxAge
        ) {
            storeTranslation(cached, for: type)
        }
    }

    /// Official translations are best effort: a failed fetch leaves the raw spec untouched.
    private func refreshMultiLanguage(type: String, token: UUID) async {
        defer {
            if translationTasksByType[type]?.0 == token {
                translationTasksByType.removeValue(forKey: type)
            }
        }
        let file = multiLanguageCacheFile(type: type)
        let key = multiLanguageCacheKey(for: type)
        if let cached = cachedMultiLanguage(type: type),
           isFreshCacheFile(file, cacheKey: key, baseMaxAge: specMaxAge) {
            storeTranslation(cached, for: type)
            return
        }
        do {
            let (payload, document) = try await fetchWithMirrorFallback(
                path: "instance/v2/multiLanguage",
                queryItems: [URLQueryItem(name: "urn", value: type)]
            ) { data in
                try? JSONDecoder().decode(MiotSpecMultiLanguage.self, from: data)
            }
            writeCache(payload, to: file)
            storeTranslation(document, for: type)
        } catch is CancellationError {
            // Do not discard an otherwise usable spec just because translation was cancelled.
            loadCachedMultiLanguage(type: type, allowStale: true)
        } catch {
            loadCachedMultiLanguage(type: type, allowStale: true)
            logger.warning("MIoT multiLanguage refresh failed for \(type, privacy: .public), keeping cached or raw descriptions: \(error.localizedDescription, privacy: .public)")
        }
    }

    private func fetchWithMirrorFallback<T>(
        path: String,
        queryItems: [URLQueryItem],
        parse: (Data) -> T?
    ) async throws -> (Data, T) {
        var lastError: any Error = MiCloudError.badResponse("mirror unavailable")
        for baseURL in mirrorBaseURLs {
            var comps = URLComponents(url: baseURL.appendingPathComponent(path), resolvingAgainstBaseURL: false)
            comps?.queryItems = queryItems
            guard let url = comps?.url else { continue }
            do {
                let (data, http) = try await transport.send(URLRequest(url: url))
                guard http.statusCode == 200 else {
                    lastError = MiCloudError.http(http.statusCode)
                    continue
                }
                guard let parsed = parse(data) else {
                    lastError = MiCloudError.badResponse("invalid spec payload")
                    continue
                }
                return (data, parsed)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                lastError = error
            }
        }
        throw lastError
    }

    private func writeCache(_ data: Data, to file: URL) {
        do {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: file, options: .atomic)
        } catch {
            logger.error("Spec cache write failed: \(error.localizedDescription, privacy: .public)")
        }
    }
}
