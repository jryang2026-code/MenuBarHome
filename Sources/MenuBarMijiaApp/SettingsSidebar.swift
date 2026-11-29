import SwiftUI
import AppKit
import MijiaCore

// MARK: - Landing Highlight

/// Marks a settings row as a deep-link destination.
///
/// The row that owns the anchor draws a short accent wash, then fades. The pulse is skipped
/// entirely under Reduce Motion, and it never loops: `SettingsAnchorFocus` is the single owner
/// of when it starts and ends (§13).
private struct SettingsAnchorHighlight: ViewModifier {
    @Environment(\.settingsAnchorFocus) private var focus
    @Environment(\.effectiveReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme

    let anchor: SettingsAnchor

    private var isHighlighted: Bool { focus?.highlight == anchor }

    private var wash: Color {
        colorScheme == .dark
            ? Color.accentColor.opacity(0.26)
            : Color.accentColor.opacity(0.15)
    }

    func body(content: Content) -> some View {
        content
            .padding(.horizontal, 6)
            .padding(.vertical, 3)
            .background {
                RoundedRectangle(cornerRadius: DesignTokens.Radius.inset, style: .continuous)
                    .fill(isHighlighted ? wash : Color.clear)
            }
            // A ring as well as the wash: on a busy card the fill alone is easy to miss.
            .overlay {
                RoundedRectangle(cornerRadius: DesignTokens.Radius.inset, style: .continuous)
                    .strokeBorder(Color.accentColor.opacity(isHighlighted ? 0.55 : 0), lineWidth: 1)
            }
            .padding(.horizontal, -6)
            .padding(.vertical, -3)
            .animation(AppleMotion.resolve(.control, reduceMotion: reduceMotion), value: isHighlighted)
            .id(anchor)
    }
}

/// The scroll coordinate space every settings page shares.
enum SettingsScrollSpace {
    static let name = "settings-scroll"
}

extension View {
    /// Registers this row as the target of a deep link and draws its landing highlight.
    func settingsRow(anchor: SettingsAnchor) -> some View {
        modifier(SettingsAnchorHighlight(anchor: anchor))
    }
}

// MARK: - Sidebar

/// The vibrancy-backed category rail, System Settings' left column.
///
/// Uses a real `NSVisualEffectView` rather than a material fill: the blur has to sample the window's
/// desktop through the titlebar, and only the AppKit view does that on macOS 14 as well as 26.
struct SettingsSidebar: View {
    @Environment(\.effectiveReduceTransparency) private var reduceTransparency
    @Binding var selection: SettingsTab
    var hasUpdateBadge: Bool
    /// A click on a row. It carries the click itself rather than leaving the window to notice a
    /// changed `selection`, because clicking the category already selected changes nothing.
    var onSelectCategory: (SettingsTab) -> Void

    var body: some View {
        ScrollView(.vertical, showsIndicators: false) {
            VStack(spacing: 1) {
                ForEach(SettingsTab.allCases) { tab in
                    row(tab)
                }
            }
            .padding(.horizontal, DesignTokens.Settings.sidebarInset - 4)
            .padding(.vertical, 10)
        }
        .frame(width: DesignTokens.Settings.sidebarWidth)
        .frame(maxHeight: .infinity, alignment: .top)
        .background {
            if reduceTransparency {
                Color(nsColor: .windowBackgroundColor)
            } else {
                SidebarVibrancy()
            }
        }
    }

    private func row(_ tab: SettingsTab) -> some View {
        let selected = tab == selection
        return Button {
            selection = tab
            onSelectCategory(tab)
        } label: {
            HStack(spacing: 7) {
                SettingsCategoryTile(tab: tab)
                Text(tab.title)
                    .font(.system(size: DesignTokens.TypeSize.body, weight: selected ? .semibold : .regular))
                    .foregroundStyle(selected ? Color.white : Color.primary)
                    .lineLimit(1)
                Spacer(minLength: 2)
                if tab == .about && hasUpdateBadge {
                    Circle()
                        .fill(selected ? Color.white : Color.accentColor)
                        .frame(width: 6, height: 6)
                }
            }
            .padding(.horizontal, 6)
            .frame(height: DesignTokens.Settings.sidebarRowHeight)
            .background {
                if selected {
                    RoundedRectangle(cornerRadius: DesignTokens.Settings.sidebarRowRadius,
                                     style: .continuous)
                        .fill(Color.accentColor)
                }
            }
            .contentShape(RoundedRectangle(cornerRadius: DesignTokens.Settings.sidebarRowRadius,
                                           style: .continuous))
        }
        .buttonStyle(SidebarRowButtonStyle())
        .accessibilityLabel(tab.title)
        .accessibilityAddTraits(selected ? [.isSelected] : [])
        .help(tab.title)
    }
}

/// Rows highlight before the click lands, so the rail answers the pointer the way an `NSTableView`
/// sidebar does.
private struct SidebarRowButtonStyle: ButtonStyle {
    @Environment(\.effectiveReduceMotion) private var reduceMotion
    @State private var hovering = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .background {
                RoundedRectangle(cornerRadius: DesignTokens.Settings.sidebarRowRadius, style: .continuous)
                    .fill(Color.primary.opacity(hovering ? 0.07 : 0))
            }
            .opacity(configuration.isPressed ? 0.85 : 1)
            .animation(AppleMotion.resolve(.pressFeedback, reduceMotion: reduceMotion), value: hovering)
            .onHover { hovering = $0 }
    }
}

/// The sidebar's translucent backdrop. Blends behind the window, so the rail keeps a hint of the
/// desktop while the detail pane stays an opaque content surface, exactly as System Settings does.
private struct SidebarVibrancy: NSViewRepresentable {
    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = .sidebar
        view.blendingMode = .behindWindow
        view.state = .followsWindowActiveState
        return view
    }

    func updateNSView(_ view: NSVisualEffectView, context: Context) {
        view.material = .sidebar
        view.blendingMode = .behindWindow
    }
}

// MARK: - Pane Header

/// The large tile and title at the top of the detail pane, System Settings' pane heading.
struct SettingsPaneHeader: View {
    let tab: SettingsTab
    let subtitle: String?

    var body: some View {
        HStack(spacing: 10) {
            SettingsCategoryTile(tab: tab, size: DesignTokens.Settings.headerIconSize)
            VStack(alignment: .leading, spacing: 1) {
                Text(tab.title)
                    .font(.system(size: DesignTokens.TypeSize.headline, weight: .semibold))
                if let subtitle {
                    Text(subtitle)
                        .font(.system(size: DesignTokens.TypeSize.caption))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.bottom, 2)
    }
}

extension SettingsTab {
    /// One line under the pane title, the way System Settings explains what a pane governs.
    var paneSubtitle: String? {
        switch self {
        case .general:
            return L10n.tr("菜单栏外观、设备卡片、面板主题与快捷键。",
                           "Menu bar readout, device cards, panel theme and shortcuts.")
        case .connection:
            return L10n.tr("连接 Home Assistant、米家云端与局域网电视。",
                           "Connect Home Assistant, Xiaomi Cloud and LAN TVs.")
        case .assistant:
            return L10n.tr("配置 AI 服务与建议偏好",
                           "AI service and suggestion preferences")
        case .appearance:
            return L10n.tr("面板的明暗、主题与布局。",
                           "The panel's light or dark look, theme and layout.")
        case .privacy:
            return L10n.tr("锁屏保护、安全提醒与全关范围",
                           "Lock-screen protection, safety alerts and All Off scope")
        case .about:
            return L10n.tr("版本更新、隐私说明、排障信息、重置与退出。",
                           "Software updates, privacy notes, diagnostics, reset, and quitting.")
        }
    }
}
