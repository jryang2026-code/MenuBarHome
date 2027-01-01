import Foundation

/// Locally-redacted plain-text diagnostics summary for clipboard copy.
/// Nothing leaves the machine; redaction reuses the existing patterns from `FeedbackDiagnostics`.
public enum DiagnosticsSummary {
    public struct ConnectionEntry: Equatable, Sendable {
        public var type: String
        public var state: String
        public init(type: String, state: String) { self.type = type; self.state = state }
    }

    public struct SourceDeviceCount: Equatable, Sendable {
        public var source: String
        public var total: Int
        public var online: Int
        public init(source: String, total: Int, online: Int) { self.source = source; self.total = total; self.online = online }
    }

    public struct Input: Equatable, Sendable {
        public var appVersion: String
        public var osVersion: String
        public var connections: [ConnectionEntry]
        public var deviceCounts: [SourceDeviceCount]
        public var lastSyncErrors: [String]

        public init(
            appVersion: String, osVersion: String,
            connections: [ConnectionEntry] = [],
            deviceCounts: [SourceDeviceCount] = [],
            lastSyncErrors: [String] = []
        ) {
            self.appVersion = appVersion; self.osVersion = osVersion
            self.connections = connections; self.deviceCounts = deviceCounts; self.lastSyncErrors = lastSyncErrors
        }
    }

    public static func plainText(_ input: Input) -> String {
        let conns = input.connections.isEmpty
            ? L10n.tr("未配置", "Not configured")
            : input.connections.map { "\(sanitized($0.type)) (\(sanitized($0.state)))" }.joined(separator: ", ")
        let devs = input.deviceCounts.isEmpty
            ? "0"
            : input.deviceCounts.map {
                "\(sanitized($0.source)): \($0.total) (\(L10n.tr("在线", "online")) \($0.online))"
            }.joined(separator: ", ")
        let errors = input.lastSyncErrors.map(sanitized).filter { !$0.isEmpty }
        return [
            "MenuBarHome \(L10n.tr("诊断信息", "Diagnostics"))",
            "\(L10n.tr("版本", "Version")): \(sanitized(input.appVersion))",
            "\(L10n.tr("系统", "OS")): \(sanitized(input.osVersion))",
            "\(L10n.tr("连接", "Connections")): \(conns)",
            "\(L10n.tr("设备", "Devices")): \(devs)",
            "\(L10n.tr("最近同步错误", "Last sync errors")): \(errors.isEmpty ? L10n.tr("无", "none") : errors.joined(separator: " | "))",
        ].joined(separator: "\n")
    }

    /// Reuses the existing redaction patterns verbatim from `FeedbackDiagnostics`.
    public static func sanitized(_ raw: String) -> String {
        var out = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        for (pattern, replacement) in redactionPatterns {
            out = out.replacingOccurrences(of: pattern, with: replacement, options: [.regularExpression, .caseInsensitive])
        }
        return out
    }

    private static let redactionPatterns: [(String, String)] = [
        (#"\beyJ[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{8,}(?:\.[A-Za-z0-9_-]*)?"#, "[redacted-jwt]"),
        (#"\b(?:Bearer\s+[A-Za-z0-9._~+/=-]{8,}|sk-[A-Za-z0-9_-]{12,}|gh[pousr]_[A-Za-z0-9]{16,})\b"#, "[redacted-token]"),
        (#"\b(?:https?|wss?|rtsp|rtsps)://[^\s)`"'>]+"#, "[redacted-url]"),
        (#"\b(?:[0-9A-Fa-f]{2}[:-]){5}[0-9A-Fa-f]{2}\b"#, "[redacted-mac]"),
        (#"\b(?:25[0-5]|2[0-4]\d|1\d\d|[1-9]?\d)(?:\.(?:25[0-5]|2[0-4]\d|1\d\d|[1-9]?\d)){3}\b"#, "[redacted-ip]"),
        (#"\b(?:fe80|fc[0-9a-f]{2}|fd[0-9a-f]{2}):[0-9a-f:]+"#, "[redacted-ip]"),
        (#"\b[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}\b"#, "[redacted-email]"),
        (#"\b(?:miot(?:-action)?:|blt\.|group\.\d{4,})[^\s)`"'>]*"#, "[redacted-did]"),
        (#"\b\d{6,}(?:\.s\d+)?\b"#, "[redacted-id]"),
        (#"\b[A-Za-z0-9+/=_-]{32,}\b"#, "[redacted-token]"),
    ]
}

extension HomeStore {
    public func diagnosticsSummaryText(appVersion: String, osVersion: String) -> String {
        var connections: [DiagnosticsSummary.ConnectionEntry] = []
        var counts: [DiagnosticsSummary.SourceDeviceCount] = []
        var syncErrors: [String] = []
        func addError(_ raw: String) {
            let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if !text.isEmpty && !syncErrors.contains(text) { syncErrors.append(text) }
        }
        func stateLabel(_ status: ConnectionStatus) -> String {
            switch status {
            case .connected: return L10n.tr("已连接", "connected")
            case .connecting: return L10n.tr("连接中", "connecting")
            case .disconnected(let reason): addError(reason); return L10n.tr("未连接", "disconnected")
            }
        }
        if homeBackend == .demo {
            connections.append(.init(type: HomeBackend.demo.title, state: L10n.tr("离线演示", "offline demo")))
            counts.append(.init(source: HomeBackend.demo.title, total: devices.count, online: onlineDeviceCount))
        } else {
            let hasMi = hasMiSource || !miAccounts.isEmpty || explicitlyDisabledConnections.contains(.xiaomiCloud)
            let hasHA = hasHASource || explicitlyDisabledConnections.contains(.homeAssistant)
            if hasMi {
                let state = !hasEnabledMiSource ? L10n.tr("已停用", "disabled")
                    : miSessionShowsExpired ? L10n.tr("会话已过期", "session expired")
                    : stateLabel(sourceStatuses[.xiaomiCloud] ?? connectionStatus)
                for id in miAccountStatuses.keys.sorted() {
                    if case .disconnected(let reason) = miAccountStatuses[id] { addError(reason) }
                }
                if let err = lastSyncErrorsBySource[.xiaomiCloud] { addError(err) }
                connections.append(.init(type: HomeBackend.xiaomiCloud.title, state: state))
                let list = devices.filter { (deviceBackends[$0.id] ?? preferredLiveBackend) == .xiaomiCloud }
                counts.append(.init(source: HomeBackend.xiaomiCloud.title, total: list.count, online: list.filter(\.isOnline).count))
            }
            if hasHA {
                let haStatus = sourceStatuses[.homeAssistant] ?? connectionStatus
                let state: String
                if !isHAConnectionEnabled {
                    state = L10n.tr("已停用", "disabled")
                } else if haStatus == .connected, hasConfiguredRemoteHAURL {
                    state = activeHAEndpointKind == .remote
                        ? L10n.tr("已连接（远程）", "connected (remote)")
                        : L10n.tr("已连接（本地）", "connected (local)")
                } else {
                    state = stateLabel(haStatus)
                }
                if let err = lastSyncErrorsBySource[.homeAssistant] { addError(err) }
                connections.append(.init(type: HomeBackend.homeAssistant.title, state: state))
                let list = devices.filter { (deviceBackends[$0.id] ?? preferredLiveBackend) == .homeAssistant }
                counts.append(.init(source: HomeBackend.homeAssistant.title, total: list.count, online: list.filter(\.isOnline).count))
            }
            if !hasMi && !hasHA, case .disconnected(let reason) = connectionStatus { addError(reason) }
        }
        return DiagnosticsSummary.plainText(.init(
            appVersion: appVersion, osVersion: osVersion,
            connections: connections, deviceCounts: counts, lastSyncErrors: syncErrors
        ))
    }
}
