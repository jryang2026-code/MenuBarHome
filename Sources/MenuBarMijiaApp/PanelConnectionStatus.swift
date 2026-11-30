import AppKit
import MijiaCore
import Observation
import SwiftUI

// MARK: - Footer Connection Status & Detail Popover (WP2a, §4.1 & §4.2)

@MainActor
@Observable
final class PanelConnectionDetailState {
    static let shared = PanelConnectionDetailState()
    var isPresented = false
    var isStatusControlFocused = false
    var restoreFocusTrigger = 0
    var clearFocusTrigger = 0

    func toggle() {
        isPresented.toggle()
        if !isPresented {
            isStatusControlFocused = true
            restoreFocusTrigger &+= 1
        }
    }

    func dismiss(restoreFocus: Bool = true) {
        guard isPresented else { return }
        isPresented = false
        if restoreFocus {
            isStatusControlFocused = true
            restoreFocusTrigger &+= 1
        }
    }

    func focusStatusControl() {
        isStatusControlFocused = true
        restoreFocusTrigger &+= 1
    }

    func clearStatusControlFocus() {
        guard isStatusControlFocused else { return }
        isStatusControlFocused = false
        clearFocusTrigger &+= 1
    }
}

struct PanelConnectionSourceItem: Equatable, Identifiable, Sendable {
    var id: String
    var name: String
    var statusText: String
    var isOnline: Bool
    var badge: PanelConnectionBadgeKind
}

enum PanelConnectionBadgeKind: Equatable, Sendable {
    case online, connecting, degraded, reauthRequired, disconnected, notConfigured, turnedOff, demo

    var iconName: String {
        switch self {
        case .online: "checkmark.circle.fill"
        case .connecting: "arrow.triangle.2.circlepath"
        case .degraded: "exclamationmark.triangle.fill"
        case .reauthRequired: "qrcode"
        case .disconnected: "wifi.slash"
        case .notConfigured: "link.badge.plus"
        case .turnedOff: "pause.circle.fill"
        case .demo: "sparkles"
        }
    }

    var color: Color {
        switch self {
        case .online: .green
        case .connecting, .degraded, .reauthRequired: .orange
        case .disconnected, .notConfigured: .red
        case .turnedOff, .demo: .secondary
        }
    }
}

enum PanelConnectionInlineAction: Equatable, Sendable {
    case leaveDemo, openConnectionSettings, presentMiReauth, openDetail, openLocalNetworkSettings, retryIdentityMigration
}

struct PanelConnectionStatusPresentation: Equatable, Sendable {
    var badge: PanelConnectionBadgeKind
    var text: String
    var inlineActionTitle: String? = nil
    var inlineAction: PanelConnectionInlineAction? = nil
    var sources: [PanelConnectionSourceItem] = []

    var iconName: String { badge.iconName }
    var color: Color { badge.color }

    @MainActor
    static func perform(_ action: PanelHealthAction, store: HomeStore) {
        switch action {
        case .presentMiReauth: withAnimation(AppleMotion.resolve(.snappy)) { store.presentMiReauth() }
        case .openConnectionSettings: SettingsWindowOpener.shared.show(tab: .connection)
        case .openLocalNetworkSettings: LocalNetworkSystemSettings.open()
        case .retryIdentityMigration: _ = store.retryIdentityMigration()
        }
    }

    @MainActor
    static func performInline(_ action: PanelConnectionInlineAction, store: HomeStore) {
        switch action {
        case .leaveDemo: withAnimation(AppleMotion.resolve(.snappy)) { _ = store.leaveDemo() }
        case .openConnectionSettings: SettingsWindowOpener.shared.show(tab: .connection)
        case .presentMiReauth: withAnimation(AppleMotion.resolve(.snappy)) { store.presentMiReauth() }
        case .openDetail: PanelConnectionDetailState.shared.toggle()
        case .openLocalNetworkSettings: LocalNetworkSystemSettings.open()
        case .retryIdentityMigration: _ = store.retryIdentityMigration()
        }
    }

    @MainActor
    static func resolve(store: HomeStore) -> PanelConnectionStatusPresentation {
        if store.identityMigrationDiagnostic != nil {
            return PanelConnectionStatusPresentation(
                badge: .degraded,
                text: L10n.tr("配置或凭据读取受阻", "Could not read settings or credentials"),
                inlineActionTitle: L10n.tr("重试读取", "Retry Reading"),
                inlineAction: .retryIdentityMigration
            )
        }
        if store.homeBackend == .demo {
            return PanelConnectionStatusPresentation(
                badge: .demo,
                text: L10n.tr("示例家庭，不会控制真实设备", "Demo home; won't control real devices"),
                inlineActionTitle: L10n.tr("连接真实家庭", "Connect a Real Home"),
                inlineAction: .leaveDemo,
                sources: [PanelConnectionSourceItem(
                    id: "demo",
                    name: L10n.tr("示例家庭", "Demo Home"),
                    statusText: L10n.tr("本地演示数据", "Local demo data"),
                    isOnline: true,
                    badge: .demo
                )]
            )
        }

        let hasMi = store.hasMiSource || !store.miAccounts.isEmpty
        let hasHA = store.hasHASource

        if !hasMi && !hasHA {
            return PanelConnectionStatusPresentation(
                badge: .notConfigured,
                text: L10n.tr("还没连接家居平台", "No smart home platform connected"),
                inlineActionTitle: L10n.tr("去连接", "Connect"),
                inlineAction: .openConnectionSettings
            )
        }

        let miItem = hasMi ? resolveMiSource(store: store) : nil
        let haItem = hasHA ? resolveHASource(store: store) : nil
        let sources = [miItem, haItem].compactMap { $0 }

        if store.allConfiguredSourcesTurnedOff {
            return PanelConnectionStatusPresentation(
                badge: .turnedOff,
                text: L10n.tr("连接已停用 · 点此重新启用", "Connections turned off · Turn one back on"),
                inlineActionTitle: L10n.tr("去启用", "Turn On"),
                inlineAction: .openConnectionSettings,
                sources: sources
            )
        }

        if store.miSessionBlocksControl {
            return PanelConnectionStatusPresentation(
                badge: .reauthRequired,
                text: L10n.tr("米家登录已过期", "Xiaomi Home session expired"),
                inlineActionTitle: L10n.tr("重新扫码", "Re-scan"),
                inlineAction: .presentMiReauth,
                sources: sources
            )
        }

        // #268: a blocked Local Network permission owns the footer, so the recovery action is the
        // one the user actually needs instead of a source-level retry.
        if case .blocked(_, .openLocalNetworkSettings) = store.panelHealth {
            return PanelConnectionStatusPresentation(
                badge: .disconnected,
                text: L10n.tr("本地网络权限受阻", "Local network access blocked"),
                inlineActionTitle: L10n.tr("打开系统设置", "Open System Settings"),
                inlineAction: .openLocalNetworkSettings,
                sources: sources
            )
        }

        let activeMiItem = store.hasEnabledMiSource ? miItem : nil
        let activeHAItem = store.hasEnabledHASource ? haItem : nil

        if let miItem = activeMiItem, let haItem = activeHAItem {
            if !miItem.isOnline && haItem.isOnline {
                if miItem.badge == .connecting {
                    return PanelConnectionStatusPresentation(
                        badge: .connecting,
                        text: L10n.tr("正在连接米家…", "Connecting to Xiaomi Home…"),
                        sources: sources
                    )
                }
                if store.miSessionShowsLoginRefused426 && !store.miSessionShowsExpired {
                    return PanelConnectionStatusPresentation(
                        badge: .degraded,
                        text: MiCloudError.http(426).localizedDescription,
                        inlineActionTitle: L10n.tr("重新扫码", "Re-scan"),
                        inlineAction: .presentMiReauth,
                        sources: sources
                    )
                }
                return PanelConnectionStatusPresentation(
                    badge: .degraded,
                    text: L10n.tr("米家暂不可用，部分设备暂无数据", "Xiaomi Home unavailable; some devices have no data"),
                    inlineActionTitle: store.miSessionShowsExpired ? L10n.tr("重新扫码", "Re-scan") : nil,
                    inlineAction: store.miSessionShowsExpired ? .presentMiReauth : nil,
                    sources: sources
                )
            }
            if miItem.isOnline && !haItem.isOnline {
                if haItem.badge == .connecting {
                    return PanelConnectionStatusPresentation(
                        badge: .connecting,
                        text: L10n.tr("正在连接 Home Assistant…", "Connecting to Home Assistant…"),
                        sources: sources
                    )
                }
                if case .declined = store.haPlaintextPrompt {
                    return PanelConnectionStatusPresentation(
                        badge: .reauthRequired,
                        text: L10n.tr("未连接 Home Assistant（已拒绝明文 http）", "Home Assistant not connected (plaintext http declined)"),
                        inlineActionTitle: L10n.tr("改用 https…", "Use https…"),
                        inlineAction: .openConnectionSettings,
                        sources: sources
                    )
                }
                if haItem.badge == .reauthRequired {
                    return PanelConnectionStatusPresentation(
                        badge: .reauthRequired,
                        text: L10n.tr("Home Assistant 凭据或地址需更新", "Home Assistant credentials or address need attention"),
                        inlineActionTitle: L10n.tr("查看连接", "Check Connection"),
                        inlineAction: .openDetail,
                        sources: sources
                    )
                }
                return PanelConnectionStatusPresentation(
                    badge: .degraded,
                    text: L10n.tr("Home Assistant 暂不可用，部分设备暂无数据", "Home Assistant unavailable; some devices have no data"),
                    sources: sources
                )
            }
            if !miItem.isOnline && !haItem.isOnline {
                if miItem.badge == .connecting || haItem.badge == .connecting {
                    return PanelConnectionStatusPresentation(
                        badge: .connecting,
                        text: L10n.tr("正在连接家居平台…", "Connecting to smart home platforms…"),
                        sources: sources
                    )
                }
                return PanelConnectionStatusPresentation(
                    badge: .disconnected,
                    text: L10n.tr("米家与 Home Assistant 均不可用", "Xiaomi Home and Home Assistant are both unavailable"),
                    inlineActionTitle: L10n.tr("查看连接", "Check Connection"),
                    inlineAction: .openDetail,
                    sources: sources
                )
            }
        }

        if let miItem = activeMiItem, activeHAItem == nil, !miItem.isOnline {
            if miItem.badge == .connecting {
                return PanelConnectionStatusPresentation(
                    badge: .connecting,
                    text: L10n.tr("正在连接米家…", "Connecting to Xiaomi Home…"),
                    sources: sources
                )
            }
            if store.miSessionShowsLoginRefused426 && !store.miSessionShowsExpired {
                return PanelConnectionStatusPresentation(
                    badge: .reauthRequired,
                    text: MiCloudError.http(426).localizedDescription,
                    inlineActionTitle: L10n.tr("重新扫码", "Re-scan"),
                    inlineAction: .presentMiReauth,
                    sources: sources
                )
            }
            return PanelConnectionStatusPresentation(
                badge: .disconnected,
                text: L10n.tr("米家暂不可用，部分设备暂无数据", "Xiaomi Home unavailable; some devices have no data"),
                inlineActionTitle: L10n.tr("查看连接", "Check Connection"),
                inlineAction: .openDetail,
                sources: sources
            )
        }

        if let haItem = activeHAItem, activeMiItem == nil, !haItem.isOnline {
            if haItem.badge == .connecting {
                return PanelConnectionStatusPresentation(
                    badge: .connecting,
                    text: L10n.tr("正在连接 Home Assistant…", "Connecting to Home Assistant…"),
                    sources: sources
                )
            }
            if case .declined = store.haPlaintextPrompt {
                return PanelConnectionStatusPresentation(
                    badge: .reauthRequired,
                    text: L10n.tr("未连接 Home Assistant（已拒绝明文 http）", "Home Assistant not connected (plaintext http declined)"),
                    inlineActionTitle: L10n.tr("改用 https…", "Use https…"),
                    inlineAction: .openConnectionSettings,
                    sources: sources
                )
            }
            let text = haItem.badge == .reauthRequired
                ? L10n.tr("Home Assistant 凭据或地址需更新", "Home Assistant credentials or address need attention")
                : L10n.tr("Home Assistant 暂不可用，部分设备暂无数据", "Home Assistant unavailable; some devices have no data")
            return PanelConnectionStatusPresentation(
                badge: haItem.badge == .reauthRequired ? .reauthRequired : .disconnected,
                text: text,
                inlineActionTitle: L10n.tr("查看连接", "Check Connection"),
                inlineAction: .openDetail,
                sources: sources
            )
        }

        if case .degraded(let reason) = store.panelHealth {
            let needsMiReauth = store.miSessionShowsLoginRefused426
            return PanelConnectionStatusPresentation(
                badge: .degraded,
                text: reason,
                inlineActionTitle: needsMiReauth ? L10n.tr("重新扫码", "Re-scan") : nil,
                inlineAction: needsMiReauth ? .presentMiReauth : nil,
                sources: sources
            )
        }

        return PanelConnectionStatusPresentation(
            badge: .online,
            text: L10n.tr("设备同步正常", "Devices synced"),
            sources: sources
        )
    }

    @MainActor
    private static func resolveMiSource(store: HomeStore) -> PanelConnectionSourceItem {
        let name = L10n.tr("米家", "Xiaomi Home")
        if !store.hasEnabledMiSource {
            return PanelConnectionSourceItem(
                id: "mi", name: name,
                statusText: L10n.tr("连接已停用", "Connection turned off"),
                isOnline: false, badge: .turnedOff
            )
        }
        if store.miSessionBlocksControl || (store.miSessionShowsExpired && !store.enabledMiAccounts.contains { $0.session.expiryState(at: Date()) != .expired }) {
            return PanelConnectionSourceItem(
                id: "mi", name: name,
                statusText: L10n.tr("登录已过期 · 需要重新扫码", "Session expired · Re-scan required"),
                isOnline: false, badge: .reauthRequired
            )
        }
        let status = store.sourceStatuses[.xiaomiCloud]
            ?? (store.connectedBackends.contains(.xiaomiCloud) || !store.hasEnabledHASource ? store.connectionStatus : .connecting)
        switch status {
        case .connected:
            if store.miSessionShowsLoginRefused426 {
                return PanelConnectionSourceItem(
                    id: "mi", name: name,
                    statusText: L10n.tr("部分账号被拒绝登录 (HTTP 426)", "Account sign-in refused (HTTP 426)"),
                    isOnline: true, badge: .degraded
                )
            }
            if store.effectiveLocalNetworkBlocks.contains(.xiaomiLAN) {
                return PanelConnectionSourceItem(
                    id: "mi", name: name,
                    statusText: L10n.tr("云端在线（局域网权限受阻）", "Cloud online (LAN blocked)"),
                    isOnline: true, badge: .degraded
                )
            }
            return PanelConnectionSourceItem(id: "mi", name: name, statusText: L10n.tr("在线", "Online"), isOnline: true, badge: .online)
        case .connecting:
            return PanelConnectionSourceItem(id: "mi", name: name, statusText: L10n.tr("正在连接…", "Connecting…"), isOnline: false, badge: .connecting)
        case .disconnected(let reason):
            let trimmed = reason.trimmingCharacters(in: .whitespacesAndNewlines)
            let isLoginRefused426 = MiCloudError.isLoginRefused426Reason(trimmed)
            let detail = trimmed.isEmpty ? L10n.tr("暂不可用", "Unavailable") : trimmed
            return PanelConnectionSourceItem(
                id: "mi",
                name: name,
                statusText: detail,
                isOnline: false,
                badge: isLoginRefused426 ? .reauthRequired : .disconnected
            )
        }
    }

    @MainActor
    private static func resolveHASource(store: HomeStore) -> PanelConnectionSourceItem {
        let name = "Home Assistant"
        if !store.isHAConnectionEnabled {
            return PanelConnectionSourceItem(
                id: "ha", name: name,
                statusText: L10n.tr("连接已停用", "Connection turned off"),
                isOnline: false, badge: .turnedOff
            )
        }
        if case .declined = store.haPlaintextPrompt {
            return PanelConnectionSourceItem(
                id: "ha", name: name,
                statusText: L10n.tr("未连接（已拒绝明文 http）", "Not connected (plaintext http declined)"),
                isOnline: false, badge: .reauthRequired
            )
        }
        if store.effectiveLocalNetworkBlocks.contains(.homeAssistant) {
            return PanelConnectionSourceItem(
                id: "ha", name: name,
                statusText: L10n.tr("本地网络权限受阻", "Local network access blocked"),
                isOnline: false, badge: .disconnected
            )
        }
        let status = store.sourceStatuses[.homeAssistant]
            ?? (store.connectedBackends.contains(.homeAssistant) || !store.hasEnabledMiSource ? store.connectionStatus : .connecting)
        switch status {
        case .connected:
            return PanelConnectionSourceItem(id: "ha", name: name, statusText: L10n.tr("在线", "Online"), isOnline: true, badge: .online)
        case .connecting:
            return PanelConnectionSourceItem(id: "ha", name: name, statusText: L10n.tr("正在连接…", "Connecting…"), isOnline: false, badge: .connecting)
        case .disconnected(let reason):
            let trimmed = reason.trimmingCharacters(in: .whitespacesAndNewlines)
            let isAuth = trimmed.contains("401") || trimmed.contains("403") || trimmed.localizedCaseInsensitiveContains("token") || trimmed.contains("令牌")
            let detail = trimmed.isEmpty ? L10n.tr("暂不可用", "Unavailable") : trimmed
            return PanelConnectionSourceItem(
                id: "ha", name: name, statusText: detail, isOnline: false,
                badge: isAuth ? .reauthRequired : .disconnected
            )
        }
    }
}

struct PanelConnectionStatusControl: View {
    let store: HomeStore
    @Bindable private var detailState = PanelConnectionDetailState.shared
    @FocusState private var isStatusButtonFocused: Bool

    var body: some View {
        let status = PanelConnectionStatusPresentation.resolve(store: store)
        let isMuted = status.badge == .online || status.badge == .demo || status.badge == .turnedOff
        HStack(spacing: 6) {
            Button {
                detailState.toggle()
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: status.iconName)
                        .font(.system(size: DesignTokens.TypeSize.caption, weight: .semibold))
                        .foregroundStyle(status.color)
                    Text(status.text)
                        .font(.system(size: DesignTokens.TypeSize.caption, weight: isMuted ? .medium : .semibold))
                        .foregroundStyle(isMuted ? Color.secondary : status.color)
                        .lineLimit(1)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .focusable()
            .focused($isStatusButtonFocused)
            .onKeyPress(.return) { detailState.toggle(); return .handled }
            .onKeyPress(.space) { detailState.toggle(); return .handled }
            .accessibilityIdentifier("panel-connection-status-button")
            .accessibilityLabel(Text(status.text))
            .accessibilityHint(Text(L10n.tr("点击或按回车查看各平台连接状态", "Click or press Return to view platform connection details")))
            .popover(
                isPresented: Binding(
                    get: { detailState.isPresented },
                    set: { newValue in newValue ? (detailState.isPresented = true) : detailState.dismiss(restoreFocus: true) }
                ),
                arrowEdge: .top
            ) {
                PanelConnectionDetailPopover(store: store, status: status) {
                    detailState.dismiss(restoreFocus: true)
                }
            }
            .onChange(of: isStatusButtonFocused) { _, focused in
                detailState.isStatusControlFocused = focused
            }
            .onChange(of: detailState.restoreFocusTrigger) { _, _ in isStatusButtonFocused = true }
            .onChange(of: detailState.clearFocusTrigger) { _, _ in isStatusButtonFocused = false }

            if let actionTitle = status.inlineActionTitle, let inlineAction = status.inlineAction {
                Button(actionTitle) {
                    PanelConnectionStatusPresentation.performInline(inlineAction, store: store)
                }
                .font(.system(size: DesignTokens.TypeSize.caption, weight: .semibold))
                .lineLimit(1)
                .buttonStyle(.plain)
                .foregroundStyle(Color.accentColor)
            }
        }
    }
}

struct PanelConnectionDetailPopover: View {
    @Environment(\.effectiveReduceMotion) private var reduceMotion
    let store: HomeStore
    let status: PanelConnectionStatusPresentation
    let onClose: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                Image(systemName: status.iconName)
                    .font(.system(size: DesignTokens.TypeSize.body, weight: .semibold))
                    .foregroundStyle(status.color)
                Text(status.text)
                    .font(.system(size: DesignTokens.TypeSize.body, weight: .semibold))
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 4)
                Button(action: onClose) {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: DesignTokens.TypeSize.body))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text(L10n.tr("关闭连接详情", "Close connection details")))
            }

            if !status.sources.isEmpty {
                Divider()
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(status.sources) { item in
                        HStack(spacing: 8) {
                            Image(systemName: item.badge.iconName)
                                .font(.system(size: DesignTokens.TypeSize.caption, weight: .semibold))
                                .foregroundStyle(item.badge.color)
                            Text(item.name)
                                .font(.system(size: DesignTokens.TypeSize.caption, weight: .semibold))
                            Spacer(minLength: 8)
                            Text(item.statusText)
                                .font(.system(size: DesignTokens.TypeSize.caption))
                                .foregroundStyle((item.isOnline || item.badge == .turnedOff) ? Color.secondary : item.badge.color)
                                .lineLimit(1)
                        }
                    }
                }
            }

            Divider()

            HStack(spacing: 8) {
                if store.identityMigrationDiagnostic != nil {
                    Button(L10n.tr("重试读取", "Retry Reading")) {
                        if store.retryIdentityMigration() { onClose() }
                    }
                    .buttonStyle(ClassicPillActionButtonStyle(isSelected: true, tintColor: .orange))
                } else if store.homeBackend != .demo, (store.hasEnabledMiSource || store.hasEnabledHASource) {
                    Button(L10n.tr("重试连接", "Retry Connection")) { store.refreshNow() }
                        .buttonStyle(ClassicPillActionButtonStyle())
                }
                if store.miSessionShowsExpired || store.miSessionShowsLoginRefused426 {
                    Button(L10n.tr("重新扫码", "Re-scan")) {
                        onClose()
                        withAnimation(AppleMotion.resolve(.snappy, reduceMotion: reduceMotion)) { store.presentMiReauth() }
                    }
                    .buttonStyle(ClassicPillActionButtonStyle(isSelected: true, tintColor: .orange))
                }
                Spacer(minLength: 4)
                Button(L10n.tr("连接设置…", "Connection Settings…")) {
                    onClose()
                    SettingsWindowOpener.shared.show(tab: .connection)
                }
                .buttonStyle(ClassicPillActionButtonStyle(isSelected: true, tintColor: .accentColor))
            }
        }
        .padding(12)
        .frame(width: 288)
        .onExitCommand(perform: onClose)
    }
}

struct PanelConnectionFooterBar: View {
    @Environment(\.effectiveReduceMotion) private var reduceMotion
    let store: HomeStore
    let updateBadgeTitle: (AppRelease) -> String
    let presentSettingsWindow: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            PanelConnectionStatusControl(store: store)
            Spacer(minLength: 4)

            if let release = store.updateState.badgeRelease {
                Button {
                    if store.updateState.isReadyToRelaunch {
                        withAnimation(AppleMotion.resolve(.snappy, reduceMotion: reduceMotion)) { store.confirmRelaunchForUpdate() }
                    } else {
                        SettingsWindowOpener.shared.show(tab: .about)
                    }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: store.updateState.isReadyToRelaunch ? "arrow.triangle.2.circlepath.circle.fill" : "arrow.down.circle.fill")
                            .font(.system(size: DesignTokens.TypeSize.caption, weight: .semibold))
                        Text(updateBadgeTitle(release))
                            .font(.system(size: DesignTokens.TypeSize.caption, weight: .semibold))
                            .monospacedDigit()
                    }
                }
                .buttonStyle(ClassicPillActionButtonStyle(isSelected: true, tintColor: store.updateState.isReadyToRelaunch ? .green : .accentColor))
                .panelHelp(store.updateState.isReadyToRelaunch
                    ? L10n.tr("点击立即重启并完成 v\(release.version) 更新", "Click to relaunch and finish updating to v\(release.version)")
                    : L10n.tr("发现新版本 v\(release.version)，点击直接打开更新", "New version v\(release.version) available"))
            }

            HStack(spacing: 2) {
                footerIconButton("arrow.clockwise", label: L10n.tr("立即同步", "Refresh now"), help: L10n.tr("立即同步最新状态", "Refresh device states now")) {
                    store.refreshNow()
                }
                footerIconButton("slider.horizontal.3", size: DesignTokens.TypeSize.body, label: L10n.tr("打开设置", "Open Settings"), help: L10n.tr("设置与连接配置（⌘,）", "Settings & connections (⌘,)") ) {
                    presentSettingsWindow()
                }
                // Quit lives in the ⋯ menu and ⌘Q: a one-click quit beside Settings stopped timers and alerts by accident.
            }
        }
    }

    private func footerIconButton(_ symbol: String, size: CGFloat = DesignTokens.TypeSize.caption, label: String, help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: size, weight: .semibold))
                .foregroundStyle(.primary.opacity(0.72))
                .frame(minWidth: DesignTokens.minHitTarget, minHeight: DesignTokens.minHitTarget)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(label))
        .panelHelp(help)
    }
}
