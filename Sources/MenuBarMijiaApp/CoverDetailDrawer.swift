import MijiaCore
import SwiftUI

/// Position, open/stop/close, battery and fault for a cover (window opener, curtain or airer). An
/// airer reads as height with raise/stop/lower (#299). Its slider and buttons render through the
/// shared detail controls, the same ones 更多设置 uses (#5).
struct CoverDetailDrawer: View {
    let device: SmartDevice
    let spec: CoverSpec
    let store: HomeStore
    let accent: Color
    let statusColor: Color

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let motion = spec.motion.localizedLabel(for: spec.subtype) {
                Text(motion)
                    .font(.system(size: DesignTokens.TypeSize.caption, weight: .medium))
                    .foregroundStyle(statusColor)
            }
            if let fault = spec.faultText, !fault.isEmpty {
                Text(fault)
                    .font(.system(size: DesignTokens.TypeSize.caption, weight: .medium))
                    .foregroundStyle(.secondary)
            }
            if spec.positionWritable {
                CoverPositionPanelSlider(
                    device: device, store: store, positionPercent: spec.positionPercent, accent: accent,
                    statusColor: statusColor,
                    iconName: spec.subtype == .clothesAirer ? "hanger" : "window.vertical.open",
                    label: L10n.tr("开合位置", "Position")
                )
                .disabled(!device.isOnline)
            }
            if spec.canMove || spec.batteryPercent != nil {
                HStack(spacing: 8) {
                    if let open = spec.openDescription {
                        motorButton(open)
                    }
                    if let pause = spec.pauseDescription {
                        motorButton(pause)
                    }
                    if let close = spec.closeDescription {
                        motorButton(close)
                    }
                    if let battery = spec.batteryPercent {
                        Spacer(minLength: 0)
                        DetailValueText(
                            text: L10n.tr("电量 \(battery)%", "Battery \(battery)%"),
                            color: statusColor
                        )
                    }
                }
            }
        }
    }

    private func motorButton(_ description: String) -> some View {
        DetailPillButton(title: Self.actionTitle(description, subtype: spec.subtype)) {
            store.setCoverMotor(device.id, description: description)
        }
        .panelControlGesture(.coverMotor(description), for: device, store: store,
                             slideAlignment: .trailing, slideWidth: 64, reserveSlideSpace: true,
                             label: Self.actionTitle(description, subtype: spec.subtype))
        .disabled(!device.isOnline)
    }

    static func actionTitle(_ description: String, subtype: CoverSubtype) -> String {
        let airer = subtype == .clothesAirer
        switch description.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "open", "打开": return L10n.tr("打开", "Open")
        case "close", "关闭": return L10n.tr("关闭", "Close")
        case "up", "raise": return airer ? L10n.tr("升", "Raise") : L10n.tr("升起", "Up")
        case "down", "lower": return airer ? L10n.tr("降", "Lower") : L10n.tr("降下", "Down")
        case "pause", "stop", "暂停": return airer ? L10n.tr("停", "Stop") : L10n.tr("暂停", "Pause")
        default: return description
        }
    }

    static func allowsSliderRelativeStep(positionPercent: Int?, draft: Int?) -> Bool {
        draft != nil || positionPercent != nil
    }
}

private struct CoverPositionPanelSlider: View {
    let device: SmartDevice
    let store: HomeStore
    let positionPercent: Int?
    let accent: Color
    let statusColor: Color
    let iconName: String
    let label: String

    @State private var draft: Int?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            let shown = draft.map(Double.init) ?? Double(positionPercent ?? 0)
            DetailSliderControl(
                value: shown, range: 0...100, step: 1, iconName: iconName,
                iconColor: statusColor, trackColors: [accent.opacity(0.55), accent.opacity(0.92)],
                formattedValue: "\(Int(shown))%",
                allowsRelativeStep: CoverDetailDrawer.allowsSliderRelativeStep(
                    positionPercent: positionPercent,
                    draft: draft
                )
            ) { next in
                let target = Int(next.rounded())
                if store.panelConfirmationLevel(for: device, action: .coverPosition(target)) != nil {
                    draft = target
                } else {
                    draft = nil
                    store.setCoverPosition(device.id, percent: target)
                }
            }
            .accessibilityLabel(Text(label))

            if let draft {
                let title = L10n.format("移至 %@", "Move to %@", "\(draft)%")
                HStack(spacing: 6) {
                    DetailPillButton(title: title) {
                        self.draft = nil
                        store.setCoverPosition(device.id, percent: draft)
                    }
                    .panelControlGesture(.coverPosition(draft), for: device, store: store,
                                         slideAlignment: .trailing, slideWidth: 64, reserveSlideSpace: true,
                                         label: title, onSubmitted: { self.draft = nil })
                    Button {
                        self.draft = nil
                    } label: {
                        Image(systemName: "xmark")
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(Text(L10n.tr("取消", "Cancel")))
                }
            }
        }
        .onChange(of: device.kind) { _, _ in draft = nil }
        .onChange(of: store.isControlBlockedByScreenLock) { _, blocked in
            if blocked { draft = nil }
        }
    }
}
