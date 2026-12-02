import SwiftUI
import AppKit
import MijiaCore

// MARK: - Classic Tile Sizes

/// The classic six-column grid supports two concrete tile sizes: half-row (2×1 capsule) and full
/// row. Legacy sizes saved by older versions (`.small`, `.hero`, `.panel`) fall back cleanly to
/// their nearest shape so stored preferences never break layout.
func classicTileSize(_ size: TileSize) -> TileSize {
    switch size {
    case .small: return .half
    case .hero, .panel: return .full
    default: return size
    }
}

/// The sizes the classic card right-click menu offers: Auto, Half Row, and Full Row.
let classicTileSizes: [TileSize] = [.auto, .half, .full]

// MARK: - Edit Mode (long-press → jiggle, drag to reorder, right-click to resize)

/// Wraps one device card. Long-press then keep dragging picks the card up straight away (no
/// second click); while editing a plain drag moves any card. The card follows the pointer via
/// `dragOffset`, jiggles, and shows a pencil badge for quick renaming.
struct ClassicLayoutEditable: ViewModifier {
    @Environment(\.isEditingLayout) private var editing
    @Environment(\.effectiveReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme
    let deviceId: String
    let isDragging: Bool
    let dragOffset: CGSize
    var isLocalLightGroup: Bool = false
    /// #145: edit mode shows a pencil badge that opens the shared device rename prompt (or light group editor).
    var onRename: (() -> Void)? = nil

    // Per-card phase so neighbouring cards do not swing in sync.
    private var phase: Double { Double(abs(deviceId.hashValue % 97)) / 97 * .pi * 2 }

    func body(content: Content) -> some View {
        jiggling(content.allowsHitTesting(!editing))
            .scaleEffect(isDragging ? 1.05 : 1)
            .shadowIf(isDragging, color: .black.opacity(0.3), radius: 12, y: 6)
            .overlay(alignment: .topTrailing) {
                if editing, !isDragging, let onRename {
                    Button(action: onRename) {
                        Image(systemName: "pencil")
                            .font(.system(size: DesignTokens.TypeSize.micro, weight: .semibold))
                            .foregroundStyle(colorScheme == .dark ? Color.white.opacity(0.88) : Color.primary.opacity(0.72))
                            .frame(width: 22, height: 22)
                            .classicAdaptiveGlass(in: Circle(), interactive: true)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(Text(isLocalLightGroup
                        ? L10n.tr("编辑灯组", "Edit Light Group")
                        : L10n.tr("重命名设备", "Rename Device")))
                    .accessibilityHint(Text(isLocalLightGroup
                        ? L10n.tr("打开灯组编辑弹窗", "Opens the light group editor")
                        : L10n.tr("打开重命名输入框", "Opens the rename prompt")))
                    .panelHelp(isLocalLightGroup
                        ? L10n.tr("编辑灯组（仅在编辑状态显示）", "Edit light group (shown while editing)")
                        : L10n.tr("重命名设备（仅在编辑状态显示）", "Rename device (shown while editing)"))
                    .padding(6)
                    .transition(.scale(scale: 0.86).combined(with: .opacity))
                }
            }
            .offset(dragOffset)
            .zIndex(isDragging ? 10 : 0)
    }

    private var isJiggling: Bool {
        editing && !reduceMotion && !isDragging
    }

    private func jiggling<V: View>(_ view: V) -> some View {
        view
            .background {
                if isJiggling {
                    ClassicJiggleLayerHost(phase: phase)
                }
            }
            .compositingGroup()
    }
}

private struct ClassicJiggleLayerHost: NSViewRepresentable {
    let phase: Double

    func makeNSView(context: Context) -> ClassicJiggleNSView {
        let view = ClassicJiggleNSView()
        view.update(phase: phase)
        return view
    }

    func updateNSView(_ nsView: ClassicJiggleNSView, context: Context) {
        nsView.update(phase: phase)
    }

    static func dismantleNSView(_ nsView: ClassicJiggleNSView, coordinator: ()) {
        nsView.stopJiggle()
    }
}

private final class ClassicJiggleNSView: NSView {
    private static let animationKey = "classic.layout.jiggle"
    private var isJiggling = true
    private var phase: Double = 0
    private var animatedBoundsSize: CGSize = .zero
    private weak var animatedLayer: CALayer?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func viewDidMoveToSuperview() {
        super.viewDidMoveToSuperview()
        syncAnimation()
    }

    override func layout() {
        super.layout()
        syncAnimation()
    }

    func update(phase: Double) {
        let changed = !self.isJiggling || self.phase != phase
        self.isJiggling = true
        self.phase = phase
        if changed {
            if let animatedLayer {
                animatedLayer.removeAnimation(forKey: Self.animationKey)
            }
            syncAnimation()
        }
    }

    func stopJiggle() {
        isJiggling = false
        animatedBoundsSize = .zero
        if let animatedLayer {
            animatedLayer.removeAnimation(forKey: Self.animationKey)
            self.animatedLayer = nil
        }
    }

    private func targetLayer() -> CALayer? {
        superview?.superview?.layer ?? superview?.layer
    }

    private static func rotationTransform(angle: CGFloat, center: CGPoint) -> CATransform3D {
        var transform = CATransform3DMakeTranslation(center.x, center.y, 0)
        transform = CATransform3DRotate(transform, angle, 0, 0, 1)
        transform = CATransform3DTranslate(transform, -center.x, -center.y, 0)
        return transform
    }

    private func syncAnimation() {
        guard isJiggling, let target = targetLayer() else {
            if let animatedLayer {
                animatedLayer.removeAnimation(forKey: Self.animationKey)
                self.animatedLayer = nil
            }
            animatedBoundsSize = .zero
            return
        }
        let targetBounds = target.bounds
        guard targetBounds.width > 0, targetBounds.height > 0 else { return }
        if animatedLayer !== target {
            animatedLayer?.removeAnimation(forKey: Self.animationKey)
            animatedLayer = target
            animatedBoundsSize = .zero
        }
        if animatedBoundsSize != targetBounds.size {
            target.removeAnimation(forKey: Self.animationKey)
            animatedBoundsSize = targetBounds.size
        }
        guard target.animation(forKey: Self.animationKey) == nil else { return }
        let angle = CGFloat(1.1 * .pi / 180.0)
        let center = CGPoint(x: targetBounds.midX, y: targetBounds.midY)
        let neg = NSValue(caTransform3D: Self.rotationTransform(angle: -angle, center: center))
        let pos = NSValue(caTransform3D: Self.rotationTransform(angle: angle, center: center))
        let animation = CAKeyframeAnimation(keyPath: "transform")
        animation.values = [neg, pos, neg]
        animation.keyTimes = [0, 0.5, 1]
        animation.timingFunctions = [
            CAMediaTimingFunction(name: .easeInEaseOut),
            CAMediaTimingFunction(name: .easeInEaseOut)
        ]
        animation.duration = 1.0 / 3.6
        animation.repeatCount = .infinity
        animation.timeOffset = (phase / (2 * .pi)) * animation.duration
        animation.isRemovedOnCompletion = false
        target.add(animation, forKey: Self.animationKey)
    }
}

// MARK: - Flow Layout

struct ClassicTileSpanKey: LayoutValueKey {
    static let defaultValue = 6
}

/// Packs children left to right into rows of 6 columns using each child's `ClassicTileSpanKey`.
/// Cards in a row share the tallest card's height.
struct ClassicTileFlowLayout: Layout {
    var spacing: CGFloat = 7

    private struct Row {
        var indices: [Int] = []
        var height: CGFloat = 0
    }

    private func width(for span: Int, total: CGFloat) -> CGFloat {
        let unit = (total - spacing * 5) / 6
        return unit * CGFloat(span) + spacing * CGFloat(span - 1)
    }

    private func rows(_ subviews: Subviews, total: CGFloat) -> [Row] {
        var rows: [Row] = []
        var current = Row()
        var used = 0
        for (i, sub) in subviews.enumerated() {
            let span = min(max(sub[ClassicTileSpanKey.self], 1), 6)
            if used + span > 6, !current.indices.isEmpty {
                rows.append(current)
                current = Row()
                used = 0
            }
            let h = sub.sizeThatFits(ProposedViewSize(width: width(for: span, total: total), height: nil)).height
            current.indices.append(i)
            current.height = max(current.height, h)
            used += span
        }
        if !current.indices.isEmpty { rows.append(current) }
        return rows
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let total = proposal.width ?? 330
        let rs = rows(subviews, total: total)
        let height = rs.reduce(0) { $0 + $1.height } + spacing * CGFloat(max(rs.count - 1, 0))
        return CGSize(width: total, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var y = bounds.minY
        for row in rows(subviews, total: bounds.width) {
            var x = bounds.minX
            for i in row.indices {
                let span = min(max(subviews[i][ClassicTileSpanKey.self], 1), 6)
                let w = width(for: span, total: bounds.width)
                subviews[i].place(at: CGPoint(x: x, y: y), anchor: .topLeading, proposal: ProposedViewSize(width: w, height: row.height))
                x += w + spacing
            }
            y += row.height + spacing
        }
    }
}
