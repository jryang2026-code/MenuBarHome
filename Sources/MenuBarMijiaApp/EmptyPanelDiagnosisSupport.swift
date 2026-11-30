import AppKit
import SwiftUI
import MijiaCore

/// Shared presentation & action dispatch for the "signed in to Xiaomi Cloud, 0 devices" empty panel
/// across both Liquid Glass and Classic themes (#67, #76).
@MainActor
enum EmptyPanelDiagnosisPresenter {
    struct Copy: Equatable {
        let iconName: String
        let isWarning: Bool
        let title: String
        let detail: String
        let actionTitle: String
        let showsResyncButton: Bool
        let action: EmptyPanelSuggestedAction
    }

    static func copy(
        for reason: EmptyPanelReason,
        region: MiCloudRegion,
        loginRefused426: Bool = false
    ) -> Copy {
        switch reason {
        case .sessionReauthRequired:
            if loginRefused426 {
                return Copy(
                    iconName: "qrcode",
                    isWarning: true,
                    title: L10n.tr(
                        "米家云拒绝了当前登录 (HTTP 426)",
                        "Xiaomi cloud refused the current sign-in (HTTP 426)"
                    ),
                    detail: L10n.tr(
                        "米家云拒绝了当前登录 (HTTP 426)，请重新扫码登录。如果只是临时网关异常，稍后同步成功会自动恢复。",
                        "Xiaomi cloud refused the current sign-in (HTTP 426); please scan again. If this was a temporary gateway issue, it will recover automatically on the next successful sync."
                    ),
                    actionTitle: L10n.tr("重新扫码登录", "Sign In Again"),
                    showsResyncButton: true,
                    action: reason.suggestedAction
                )
            }
            return Copy(
                iconName: "qrcode",
                isWarning: true,
                title: L10n.tr("米家登录状态已失效", "Xiaomi Home sign-in expired"),
                detail: L10n.tr(
                    "升级或改名迁移后旧会话可能已失效，重新扫码登录即可恢复设备列表。",
                    "Your session may have expired after an upgrade or migration. Scan to sign in again and restore your devices."
                ),
                actionTitle: L10n.tr("重新扫码登录", "Sign In Again"),
                showsResyncButton: false,
                action: reason.suggestedAction
            )
        case .syncFailed:
            return Copy(
                iconName: "exclamationmark.triangle",
                isWarning: true,
                title: L10n.tr("同步米家设备失败", "Failed to sync Xiaomi Home devices"),
                detail: L10n.tr(
                    "最近一次云端同步未能拉取设备，可复制脱敏诊断信息排查或重试同步。",
                    "The latest cloud sync could not load devices. Copy desensitized diagnostics to troubleshoot, or try syncing again."
                ),
                actionTitle: L10n.tr("复制诊断", "Copy Diagnostics"),
                showsResyncButton: true,
                action: reason.suggestedAction
            )
        case .possibleWrongRegion:
            return Copy(
                iconName: "globe",
                isWarning: false,
                title: L10n.tr("当前服务器区域未找到家庭", "No homes found in this server region"),
                detail: L10n.tr(
                    "当前地区（\(region.rawValue)）没有返回任何家庭，可能选错了米家服务器区域。",
                    "No homes were returned for region (\(region.rawValue)). You may have selected the wrong Xiaomi Cloud server region."
                ),
                actionTitle: L10n.tr("切换区域", "Switch Region"),
                showsResyncButton: true,
                action: reason.suggestedAction
            )
        case .noHomes:
            return Copy(
                iconName: "house",
                isWarning: false,
                title: L10n.tr("当前米家账号下没有家庭", "No homes in this Xiaomi account"),
                detail: L10n.tr(
                    "请先在手机「米家」App 中确认已创建或接受共享家庭，再回来重新同步。",
                    "Check the Mi Home app on your phone to confirm a home or shared home exists for this account, then sync again."
                ),
                actionTitle: L10n.tr("查看米家账号", "Open Xiaomi Account"),
                showsResyncButton: true,
                action: reason.suggestedAction
            )
        case .homesWithoutDevices:
            return Copy(
                iconName: "sparkles",
                isWarning: false,
                title: L10n.tr("已找到家庭，但没有可显示的设备", "Homes found, but no displayable devices"),
                detail: L10n.tr(
                    "请确认手机米家 App 里这些家庭下有设备（含被共享家庭）。若设备仍不显示，请复制诊断信息反馈。",
                    "Check that these homes have devices in the Mi Home app (shared homes included). If devices are still missing, copy diagnostics to report it."
                ),
                actionTitle: L10n.tr("复制诊断", "Copy Diagnostics"),
                showsResyncButton: true,
                action: reason.suggestedAction
            )
        }
    }

    /// What to check when a sync finished with nothing to show, for the source that is actually connected:
    /// a Home Assistant-only user is never sent to the Mi Home app.
    @MainActor
    static func syncedButEmptyDetail(store: HomeStore) -> String {
        if store.hasEnabledHASource && store.hasEnabledMiSource {
            return L10n.tr(
                "米家和 Home Assistant 都没有返回可显示的设备。请在手机米家 App 确认家庭里有设备，并检查 Home Assistant 实体是否已启用。仍然为空，请在设置里「复制诊断信息」反馈。",
                "Neither Xiaomi Home nor Home Assistant returned devices to show. Check that your homes have devices in the Mi Home app and that the Home Assistant entities are enabled. If it is still empty, use Copy Diagnostics in Settings and report it."
            )
        }
        if store.hasEnabledHASource {
            return L10n.tr(
                "Home Assistant 没有返回可控制的设备。请确认令牌所属用户能看到这些实体，且实体已启用。仍然为空，请在设置里「复制诊断信息」反馈。",
                "Home Assistant returned no controllable devices. Check that the token's user can see the entities and that they are enabled. If it is still empty, use Copy Diagnostics in Settings and report it."
            )
        }
        return L10n.tr(
            "请确认手机米家 App 里这个账号能看到设备（被共享的家庭也算）。仍然为空，请在设置里「复制诊断信息」反馈。",
            "Check that this account can see devices in the Mi Home app (shared homes included). If it is still empty, use Copy Diagnostics in Settings and report it."
        )
    }

    static func perform(_ action: EmptyPanelSuggestedAction, store: HomeStore) {
        switch action {
        case .reauth:
            if store.miSessionMaskedUserId != nil || !store.enabledMiAccounts.isEmpty {
                withAnimation(AppleMotion.resolve(.snappy)) {
                    store.presentMiReauth()
                }
            } else {
                SettingsWindowOpener.shared.show(tab: .connection, anchor: .miAccount)
            }
        case .switchRegion:
            SettingsWindowOpener.shared.show(tab: .connection, anchor: .miCloudRegion)
        case .confirmMiHome:
            SettingsWindowOpener.shared.show(tab: .connection, anchor: .miAccount)
        case .copyDiagnostics:
            copyDiagnosticsToClipboard(store: store)
        }
    }

    @discardableResult
    static func copyDiagnosticsToClipboard(store: HomeStore, showToast: Bool = true) -> String {
        let info = Bundle.main.infoDictionary
        let version = info?["CFBundleShortVersionString"] as? String ?? "dev"
        let build = info?["CFBundleVersion"] as? String ?? "-"
        let summary = store.diagnosticsSummaryText(
            appVersion: "\(version) (\(build))",
            osVersion: ProcessInfo.processInfo.operatingSystemVersionString
        )
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(summary, forType: .string)
        if showToast {
            store.showToast(L10n.tr("已复制脱敏诊断信息到剪贴板", "Copied redacted diagnostics to clipboard"))
        }
        return summary
    }
}
