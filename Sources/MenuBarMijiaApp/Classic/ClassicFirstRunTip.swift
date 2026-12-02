import MijiaCore
import SwiftUI

/// The one-line tip a new user sees on the first screen once real devices have arrived. Closing
/// it is stored per install and it never returns.
enum PanelFirstRunTipPolicy {
    static let dismissedKey = "panel_first_run_tip_dismissed"

    static func isShown(
        dismissed: Bool,
        hasDevices: Bool,
        backend: HomeBackend,
        isSearching: Bool,
        isEditing: Bool
    ) -> Bool {
        !dismissed && hasDevices && backend != .demo && !isSearching && !isEditing
    }

    /// `hotkey` is the shortcut actually registered, or nil when the global shortcut is off.
    static func text(hotkey: String?, commandExample: String) -> String {
        var parts: [String] = []
        if let hotkey, !hotkey.isEmpty {
            parts.append(L10n.tr("\(hotkey) 呼出", "\(hotkey) opens this panel"))
        }
        parts.append(L10n.tr("点图标开关、点名称展开", "Click an icon to toggle, a name to expand"))
        parts.append(L10n.tr(
            "搜索框可直接输入「\(commandExample)」",
            "Type “\(commandExample)” in the search field"
        ))
        return parts.joined(separator: " · ")
    }

    static func dismiss(in defaults: UserDefaults) {
        defaults.set(true, forKey: dismissedKey)
    }
}

/// Plain text with a close glyph: no fill and no border (DESIGN.md §1).
struct ClassicFirstRunTip: View {
    let text: String
    let onDismiss: () -> Void

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: ClassicDesign.Space.s) {
            Image(systemName: "lightbulb")
                .font(.system(size: DesignTokens.TypeSize.caption, weight: .semibold))
                .foregroundStyle(ClassicDesign.secondaryInk)
                .accessibilityHidden(true)
            Text(text)
                .font(.system(size: DesignTokens.TypeSize.caption))
                .foregroundStyle(ClassicDesign.secondaryInk)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button(action: onDismiss) {
                Image(systemName: "xmark")
                    .font(.system(size: DesignTokens.TypeSize.footnote, weight: .semibold))
                    .foregroundStyle(ClassicDesign.tertiaryInk)
                    .frame(width: 20, height: 20)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text(L10n.tr("关闭提示", "Dismiss tip")))
            .panelHelp(L10n.tr("关闭提示，不再显示", "Dismiss and don't show again"))
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("panel-first-run-tip")
    }
}
