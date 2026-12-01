import Foundation

public enum LaunchIdentityMode: String, Equatable, Sendable {
    case explicit, legacyPreserved, freshInstall, uncertainFallback
}

public enum ConnectionSourceKind: String, CaseIterable, Codable, Hashable, Sendable {
    case xiaomiCloud = "xiaomi-cloud"
    case homeAssistant = "home-assistant"

    public var homeBackend: HomeBackend {
        switch self {
        case .xiaomiCloud: .xiaomiCloud
        case .homeAssistant: .homeAssistant
        }
    }

    public static func forScope(_ scope: String) -> ConnectionSourceKind? {
        scope.hasPrefix("mi:") ? .xiaomiCloud : (scope.hasPrefix("ha:") ? .homeAssistant : nil)
    }
}

public enum ControlTargetRejectionReason: Equatable, Sendable {
    case deviceNotFound, sceneNotFound
    case connectionDisabled(ConnectionSourceKind?, scope: String)
    case connectionScopeDisabled(ConnectionSourceKind?, scope: String)
    case connectionUnavailable(ConnectionSourceKind?, scope: String)

    public var code: String {
        switch self {
        case .deviceNotFound: "deviceNotFound"
        case .sceneNotFound: "sceneNotFound"
        case .connectionDisabled: "connectionDisabled"
        case .connectionScopeDisabled: "connectionScopeDisabled"
        case .connectionUnavailable: "connectionUnavailable"
        }
    }

    public var userMessage: String {
        switch self {
        case .deviceNotFound: L10n.tr("设备不存在", "Device not found")
        case .sceneNotFound: L10n.tr("场景不存在", "Scene not found")
        case .connectionDisabled(.xiaomiCloud, _): L10n.tr("米家已停用", "Xiaomi Home is turned off")
        case .connectionDisabled(.homeAssistant, _): L10n.tr("Home Assistant 已停用", "Home Assistant is turned off")
        case .connectionDisabled(nil, _): L10n.tr("该连接已停用", "This connection is turned off")
        case .connectionScopeDisabled(.xiaomiCloud, _): L10n.tr("该米家账号已停用", "This Xiaomi account is turned off")
        case .connectionScopeDisabled(.homeAssistant, _): L10n.tr("该 Home Assistant 连接已停用", "This Home Assistant connection is turned off")
        case .connectionScopeDisabled(nil, _): L10n.tr("该连接来源已停用", "This connection source is turned off")
        case .connectionUnavailable(.xiaomiCloud, _): L10n.tr("米家暂不可用，部分设备暂无数据", "Xiaomi Home is temporarily unavailable")
        case .connectionUnavailable(.homeAssistant, _): L10n.tr("Home Assistant 暂不可用，部分设备暂无数据", "Home Assistant is temporarily unavailable")
        case .connectionUnavailable(nil, _): L10n.tr("该连接暂不可用", "This connection is temporarily unavailable")
        }
    }
}

public struct ConnectionControlBlockedError: LocalizedError, Equatable, Sendable {
    public let reason: ControlTargetRejectionReason
    public init(reason: ControlTargetRejectionReason) { self.reason = reason }
    public var errorDescription: String? { reason.userMessage }
}

public struct LaunchIdentityResolution: Equatable, Sendable {
    public let mode: LaunchIdentityMode
    public let disabledConnections: Set<ConnectionSourceKind>
    public let disabledScopes: Set<String>
    public let retryDiagnostic: String?
}

/// Minimal launch-identity and disabled-connection persistence (1.5.0 B4).
/// Reads `disabled_connections_v1` first and falls back to the legacy 1.4.x `capability_selection_v1`
/// blob for disabled connections and disabled account scopes only, ignoring retired feature/category fields.
public enum ConnectionDisableStore {
    public static let storageKey = "disabled_connections_v1"
    public static let legacyStorageKey = "capability_selection_v1"
    public static let schemaVersion = 1
    static let maxUnreadableBackups = 64
    private static let storeLock = NSLock()

    private struct StoredEnvelope: Codable {
        let schemaVersion: Int
        let migrationComplete: Bool?
        let disabledConnections: [String]?
        let disabledConnectionScopes: [String]?
    }

    private struct ReadRecord {
        let fromCurrentKey: Bool
        let isExplicit: Bool
        let corruptDiagnostic: String?
        let disabledConnections: Set<ConnectionSourceKind>
        let disabledScopes: Set<String>
    }

    public static func canPersist(defaults: UserDefaults = .standard) -> Bool {
        storeLock.withLock { readUnlocked(defaults: defaults).corruptDiagnostic == nil }
    }

    public static func disabledConnections(defaults: UserDefaults = .standard) -> Set<ConnectionSourceKind> {
        storeLock.withLock { readUnlocked(defaults: defaults).disabledConnections }
    }

    public static func disabledScopes(defaults: UserDefaults = .standard) -> Set<String> {
        storeLock.withLock { readUnlocked(defaults: defaults).disabledScopes }
    }

    static func resolveAtLaunch(
        defaults: UserDefaults,
        vault: CredentialVault?,
        configuredScopes: [String],
        miAccountsResult: MiSessionStore.AccountsLoadResult,
        checkMiVault: Bool,
        checkHATokenVault: Bool,
        hasLegacySettingsOrOnboarding: Bool,
        hasPersistedLocalData: Bool,
        connectionRemovalReadError: Bool = false
    ) -> LaunchIdentityResolution {
        let record = storeLock.withLock { readUnlocked(defaults: defaults) }
        var failure = record.corruptDiagnostic
        if failure == nil && connectionRemovalReadError { failure = "corrupt_connection_removal" }
        if failure == nil && checkMiVault, case .unavailable = miAccountsResult { failure = "mi_accounts_unavailable" }
        if failure == nil && checkHATokenVault, KeychainHelper.isTokenVaultUnavailable(defaults: defaults, vault: vault) {
            failure = "ha_token_unavailable"
        }
        if let failure {
            return LaunchIdentityResolution(
                mode: .uncertainFallback,
                disabledConnections: record.disabledConnections,
                disabledScopes: record.disabledScopes,
                retryDiagnostic: failure
            )
        }
        let mode: LaunchIdentityMode = if record.isExplicit {
            .explicit
        } else if hasLegacySettingsOrOnboarding || !configuredScopes.isEmpty || hasPersistedLocalData {
            .legacyPreserved
        } else {
            .freshInstall
        }
        if !record.fromCurrentKey {
            _ = save(disabledConnections: record.disabledConnections, disabledScopes: record.disabledScopes, defaults: defaults)
        }
        return LaunchIdentityResolution(
            mode: mode,
            disabledConnections: record.disabledConnections,
            disabledScopes: record.disabledScopes,
            retryDiagnostic: nil
        )
    }

    @discardableResult
    public static func save(
        disabledConnections: Set<ConnectionSourceKind>,
        disabledScopes: Set<String>,
        defaults: UserDefaults = .standard
    ) -> Bool {
        update(defaults: defaults) { conns, scopes in
            conns = disabledConnections
            scopes = disabledScopes
        }.succeeded
    }

    @discardableResult
    static func update(
        defaults: UserDefaults = .standard,
        recoverFromCorrupt: (disabledConnections: Set<ConnectionSourceKind>, disabledScopes: Set<String>)? = nil,
        _ mutate: (inout Set<ConnectionSourceKind>, inout Set<String>) -> Void
    ) -> (succeeded: Bool, disabledConnections: Set<ConnectionSourceKind>, disabledScopes: Set<String>) {
        storeLock.withLock {
            let current = readUnlocked(defaults: defaults)
            let isRecovering = current.corruptDiagnostic != nil
            var (conns, scopes) = (current.disabledConnections, current.disabledScopes)
            if isRecovering {
                guard let base = recoverFromCorrupt, !base.disabledConnections.isEmpty || !base.disabledScopes.isEmpty else {
                    return (false, current.disabledConnections, current.disabledScopes)
                }
                (conns, scopes) = base
            }
            mutate(&conns, &scopes)
            let payload = StoredEnvelope(
                schemaVersion: schemaVersion,
                migrationComplete: nil,
                disabledConnections: conns.map(\.rawValue).sorted(),
                disabledConnectionScopes: scopes.sorted()
            )
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            guard let data = try? encoder.encode(payload) else {
                return (false, current.disabledConnections, current.disabledScopes)
            }
            let previousStorageValue = isRecovering ? defaults.object(forKey: storageKey) : nil
            let backupKey = isRecovering
                ? backupCorruptValueUnlocked(forKey: current.fromCurrentKey ? storageKey : legacyStorageKey, defaults: defaults)
                : nil
            if isRecovering && backupKey == nil { return (false, current.disabledConnections, current.disabledScopes) }
            defaults.set(data, forKey: storageKey)
            guard defaults.data(forKey: storageKey) == data else {
                if isRecovering {
                    if let previousStorageValue { defaults.set(previousStorageValue, forKey: storageKey) }
                    else { defaults.removeObject(forKey: storageKey) }
                }
                return (false, current.disabledConnections, current.disabledScopes)
            }
            if isRecovering && !current.fromCurrentKey { defaults.removeObject(forKey: legacyStorageKey) }
            return (true, conns, scopes)
        }
    }

    private static func backupCorruptValueUnlocked(forKey corruptKey: String, defaults: UserDefaults) -> String? {
        guard let raw = defaults.object(forKey: corruptKey) else { return nil }
        for suffix in 0..<maxUnreadableBackups {
            let key = suffix == 0 ? "\(corruptKey).unreadable" : "\(corruptKey).unreadable.\(suffix)"
            guard defaults.object(forKey: key) == nil else { continue }
            defaults.set(raw, forKey: key)
            let ok = (raw as? Data).map { defaults.data(forKey: key) == $0 }
                ?? (raw as? String).map { defaults.string(forKey: key) == $0 }
                ?? (defaults.object(forKey: key) != nil)
            return ok ? key : nil
        }
        return nil
    }

    private static func readUnlocked(defaults: UserDefaults) -> ReadRecord {
        if defaults.object(forKey: storageKey) != nil {
            guard let env = decodeEnvelope(defaults.data(forKey: storageKey), requireBothLists: true) else {
                return ReadRecord(
                    fromCurrentKey: true,
                    isExplicit: false,
                    corruptDiagnostic: "corrupt_disabled_connections",
                    disabledConnections: Set(ConnectionSourceKind.allCases),
                    disabledScopes: []
                )
            }
            return ReadRecord(
                fromCurrentKey: true,
                isExplicit: true,
                corruptDiagnostic: nil,
                disabledConnections: parseConnections(env),
                disabledScopes: Set(env.disabledConnectionScopes ?? [])
            )
        }
        if defaults.object(forKey: legacyStorageKey) != nil {
            guard let env = decodeEnvelope(defaults.data(forKey: legacyStorageKey), requireBothLists: false) else {
                return ReadRecord(
                    fromCurrentKey: false,
                    isExplicit: false,
                    corruptDiagnostic: "corrupt_capability_selection",
                    disabledConnections: Set(ConnectionSourceKind.allCases),
                    disabledScopes: []
                )
            }
            return ReadRecord(
                fromCurrentKey: false,
                isExplicit: env.migrationComplete == true,
                corruptDiagnostic: nil,
                disabledConnections: parseConnections(env),
                disabledScopes: Set(env.disabledConnectionScopes ?? [])
            )
        }
        return ReadRecord(fromCurrentKey: false, isExplicit: false, corruptDiagnostic: nil, disabledConnections: [], disabledScopes: [])
    }

    private static func decodeEnvelope(_ data: Data?, requireBothLists: Bool) -> StoredEnvelope? {
        guard let data,
              let env = try? JSONDecoder().decode(StoredEnvelope.self, from: data),
              env.schemaVersion == schemaVersion else { return nil }
        if requireBothLists {
            guard env.disabledConnections != nil, env.disabledConnectionScopes != nil else { return nil }
        } else {
            guard env.disabledConnections != nil || env.disabledConnectionScopes != nil else { return nil }
        }
        return env
    }

    private static func parseConnections(_ env: StoredEnvelope) -> Set<ConnectionSourceKind> {
        Set((env.disabledConnections ?? []).compactMap(ConnectionSourceKind.init(rawValue:)))
    }
}
