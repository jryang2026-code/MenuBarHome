import AppKit
import SwiftUI
import MijiaCore

/// Window, frame and motion for the classic menu-bar panel.
///
/// The panel is a 376 pt card whose height follows `PanelHeight`, centred under the menu-bar item,
/// with the system window shadow and top-edge-anchored height animation.
///
/// Status-item gestures, context menus, mouse monitors and observer registration stay in
/// `MenuBarPanelController.swift`; this file handles presentation and placement. The controller's
/// content builders (`ensurePanelWindow`, `refreshPanelContent`, `dropPanelContent`) live beside
/// the stored state they mutate.
extension MenuBarPanelController {
    // MARK: - Presentation Metrics

    private static let topGap: CGFloat = 6
    private static let screenMargin: CGFloat = 8

    // MARK: - Showing & Hiding

    func showPanel() {
        guard let store else { return }
        cancelWarmUnload()
        let panel = ensurePanelWindow(theme: .classic)
        panel.appearance = Self.preferredAppearance(from: userDefaults)
        refreshPanelContent(theme: .classic)

        let wasVisible = panel.isVisible
        let target = columnFrame()
        clearImplicitDismissalStateOnShow()
        if !wasVisible {
            presentationGeneration &+= 1
        }
        panel.ignoresMouseEvents = false
        installMouseMonitors()

        if presentsActively {
            panel.setFrame(target, display: true)
            panel.alphaValue = 1
            panel.hasShadow = true
            // Non-activating panel: order in front and take key status for keyboard/Esc
            // navigation without activating the app or dimming the frontmost window.
            panel.orderFrontRegardless()
            panel.makeKey()
        } else {
            panel.setFrame(target, display: true)
            panel.alphaValue = 0
            panel.hasShadow = false
            panel.orderFront(nil)
        }
        setStatusItemHighlighted(true)
        updateLabelTimer()
        guard !wasVisible else { return }
        store.setPanelVisible(true)
        NotificationCenter.default.post(name: Self.didShowNotification, object: panel)
    }

    func hidePanel(animated: Bool = true) {
        guard let panel = panelWindow, panel.isVisible else { return }
        clearResignActiveSuppressionOnHide()
        // #146 §5.2：点面板外、⌘Tab、打开设置、Esc 阶梯都会走到这里，排序会话不能比面板活得久。
        // 必须在这里提交草稿，而不是依赖视图的 `onDisappear`——拖动中 `DragGesture.onEnded` 不保证执行。
        LayoutUIState.shared.commitRoomOrderIfNeeded()
        PanelTransientUIState.shared.resetOnPanelHide(store: store)
        store?.setPanelVisible(false)
        NotificationCenter.default.post(name: Self.didHideNotification, object: panel)
        panel.ignoresMouseEvents = false
        finishOrderingPanelOut(panel)
        restoreStatusItemHighlight()
        updateLabelTimer()
    }

    private func finishOrderingPanelOut(_ panel: NSPanel) {
        PanelConnectionDetailState.shared.dismiss(restoreFocus: false)
        PanelConnectionDetailState.shared.clearStatusControlFocus()
        PanelSearchState.shared.end()
        if panel.firstResponder !== panel.contentView {
            _ = panel.makeFirstResponder(panel.contentView)
        }
        removeMouseMonitors()
        panel.orderOut(nil)
        scheduleWarmUnload()
    }

    // MARK: - Frame

    /// Computes a top-edge-anchored frame when resizing `current` to `targetHeight`, keeping `maxY`
    /// fixed (`newOrigin.y = current.origin.y + (current.height - targetHeight)`), clamped to `minY`.
    static func topAnchoredFrame(
        from current: NSRect,
        targetWidth: CGFloat? = nil,
        targetHeight: CGFloat,
        minY: CGFloat? = nil
    ) -> NSRect {
        let width = (targetWidth ?? current.width).rounded()
        let height = targetHeight.rounded()
        var originY = current.origin.y + (current.height - height)
        if let minY {
            originY = max(originY, minY)
        }
        return NSRect(x: current.origin.x, y: originY.rounded(), width: width, height: height)
    }

    /// Returns `heightResizeDuration` (~200 ms) for visible height changes when motion is allowed,
    /// and `nil` when Reduce Motion is active or the window is hidden/closing.
    static func heightResizeAnimationDuration(
        presentsActively: Bool,
        isVisible: Bool,
        isClosing: Bool = false,
        reduceMotion: Bool,
        from current: NSRect,
        to target: NSRect
    ) -> TimeInterval? {
        guard presentsActively, isVisible, !isClosing, !reduceMotion else { return nil }
        guard abs(current.height - target.height) > 0.5 else { return nil }
        return Self.heightResizeDuration
    }

    /// Applies a new frame to the panel, animating height changes anchored to the top edge over
    /// ~200 ms unless Reduce Motion is enabled.
    func applyPanelFrame(_ target: NSRect, on panel: NSPanel, theme: PanelTheme = .classic, animated: Bool) {
        let duration = animated
            ? Self.heightResizeAnimationDuration(
                presentsActively: presentsActively,
                isVisible: panel.isVisible,
                reduceMotion: shouldReduceMotion(),
                from: panel.frame,
                to: target
            )
            : nil
        lastAppliedFrameAnimationDuration = duration
        if let duration {
            NSAnimationContext.runAnimationGroup { context in
                context.duration = duration
                context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                context.allowsImplicitAnimation = true
                panel.animator().setFrame(target, display: true)
            }
        } else {
            panel.setFrame(target, display: true)
        }
    }

    /// Sizing hook for `ClassicControlCenterPanel`: 376 pt wide, the requested height, top edge kept
    /// under the item and clamped to the item's screen.
    func updatePanelSize(width: CGFloat, height: CGFloat) {
        guard hostedPanelTheme == .classic, let panel = panelWindow else { return }
        let target = Self.frame(
            for: NSSize(width: Self.panelWidth, height: height),
            anchor: statusAnchor,
            screen: statusScreen,
            theme: .classic
        )
        if panel.frame != target {
            applyPanelFrame(target, on: panel, animated: true)
        }
    }

    func handleScreenParametersChanged() {
        guard let panel = panelWindow, isPanelVisible else { return }
        let target = Self.frame(for: panel.frame.size, anchor: statusAnchor, screen: statusScreen, theme: .classic)
        if panel.frame != target {
            panel.setFrame(target, display: true)
        }
    }

    func handlePreferencesChanged() {
        preferencesReloadCount &+= 1
        lastSeenPreferences = WatchedPreferences(from: userDefaults)
        syncStatusItem()
        panelWindow?.appearance = Self.preferredAppearance(from: userDefaults)
        guard isPanelVisible else { return }
        // Height or appearance changed in Settings while the panel is open: apply it right away.
        updatePanelSize(
            width: Self.panelWidth,
            height: Self.preferredContentSize(screen: statusScreen, theme: .classic, defaults: userDefaults).height
        )
    }

    private func columnFrame() -> NSRect {
        Self.frame(
            for: Self.preferredContentSize(
                screen: statusScreen,
                theme: .classic,
                defaults: userDefaults
            ),
            anchor: statusAnchor,
            screen: statusScreen,
            theme: .classic
        )
    }

    static func makePanel(
        theme: PanelTheme = .classic, sharingPrivacy: ScreenSharingPrivacy = .shared
    ) -> MenuBarPanel {
        let panel = MenuBarPanel(
            contentRect: NSRect(origin: .zero, size: preferredContentSize(screen: nil, theme: theme)),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.isFloatingPanel = true
        panel.level = .statusBar
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.becomesKeyOnlyIfNeeded = false
        panel.allowsToolTipsWhenApplicationIsInactive = true
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.animationBehavior = .none
        panel.acceptsMouseMovedEvents = true
        panel.isMovable = false
        panel.isMovableByWindowBackground = false
        panel.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        panel.appearance = preferredAppearance()
        panel.contentView = nil
        sharingPrivacy.register(panel)
        return panel
    }

    /// Mirrors `AppAppearance` onto the AppKit panel so materials, dynamic `NSColor`s, menus and
    /// tooltips match the SwiftUI scheme.
    static func preferredAppearance(from defaults: UserDefaults = .standard) -> NSAppearance? {
        let raw = defaults.string(forKey: AppAppearance.storageKey)
        return (raw.flatMap(AppAppearance.init(rawValue:)) ?? .system).nsAppearance
    }

    /// Width and height for the classic panel: 376 pt wide and `PanelHeight` tall, bounded by `visibleFrame`.
    static func preferredContentSize(
        screen: NSScreen?,
        theme: PanelTheme = .classic,
        defaults: UserDefaults = .standard
    ) -> NSSize {
        let available = (screen ?? NSScreen.screens.first)?.visibleFrame.height ?? 900
        let raw = defaults.string(forKey: PanelHeight.storageKey)
        let height = (raw.flatMap(PanelHeight.init(rawValue:)) ?? .standard).points
        return NSSize(width: panelWidth, height: min(height, available - 24))
    }

    private var statusAnchor: NSRect? {
        guard let button = statusItem?.button, let window = button.window else { return nil }
        return window.convertToScreen(button.convert(button.bounds, to: nil))
    }

    /// The display that owns the panel: the status item's own window first, then the screen under the
    /// pointer, and only then the first screen. `NSScreen.main` is the *keyboard-focus* display, which
    /// on a multi-display desk is routinely a different display from the menu-bar item.
    private var statusScreen: NSScreen? {
        Self.screen(hosting: statusItem?.button?.window)
    }

    /// Host window → pointer → first screen. Injectable so the order is testable without a live item.
    static func screen(
        hosting window: NSWindow?,
        mouseLocation: NSPoint = NSEvent.mouseLocation,
        screens: [NSScreen] = NSScreen.screens
    ) -> NSScreen? {
        if let screen = window?.screen { return screen }
        if let screen = screens.first(where: { $0.frame.contains(mouseLocation) }) { return screen }
        return screens.first
    }

    /// Raw geometry for the classic card hung centred under the status item.
    static func frame(for size: NSSize, anchor: NSRect?, screen: NSScreen?, theme: PanelTheme = .classic) -> NSRect {
        placement(
            theme: theme,
            input: PanelPlacementInput(screen: screen, anchor: anchor, size: size)
        ).frame
    }

    // MARK: - Placement

    /// One immutable placement pass: everything AppKit can say about the display, the status item and
    /// the menu bar, so the decision itself stays a pure function.
    struct PanelPlacementInput: Equatable {
        var screenFrame: NSRect
        var visibleFrame: NSRect
        /// `NSScreen.auxiliaryTopLeftArea` / `auxiliaryTopRightArea`: empty on displays without a notch.
        var auxiliaryTopLeftArea: NSRect
        var auxiliaryTopRightArea: NSRect
        var anchor: NSRect?
        var size: NSSize
        /// True when the menu bar is hidden or auto-hidden, so its band reserves no screen space.
        var menuBarHidden: Bool

        init(
            screenFrame: NSRect,
            visibleFrame: NSRect,
            auxiliaryTopLeftArea: NSRect = .zero,
            auxiliaryTopRightArea: NSRect = .zero,
            anchor: NSRect?,
            size: NSSize,
            menuBarHidden: Bool = false
        ) {
            self.screenFrame = screenFrame
            self.visibleFrame = visibleFrame
            self.auxiliaryTopLeftArea = auxiliaryTopLeftArea
            self.auxiliaryTopRightArea = auxiliaryTopRightArea
            self.anchor = anchor
            self.size = size
            self.menuBarHidden = menuBarHidden
        }

        /// Live AppKit inputs; the status item's screen must already be resolved by `screen(hosting:)`.
        @MainActor
        init(screen: NSScreen?, anchor: NSRect?, size: NSSize, menuBarHidden: Bool? = nil) {
            let resolved = screen ?? NSScreen.screens.first
            let fallback = NSRect(x: 0, y: 0, width: 1440, height: 900)
            self.init(
                screenFrame: resolved?.frame ?? fallback,
                visibleFrame: resolved?.visibleFrame ?? fallback,
                auxiliaryTopLeftArea: resolved?.auxiliaryTopLeftArea ?? .zero,
                auxiliaryTopRightArea: resolved?.auxiliaryTopRightArea ?? .zero,
                anchor: anchor,
                size: size,
                menuBarHidden: menuBarHidden ?? MenuBarPanelController.menuBarIsHidden(for: resolved)
            )
        }
    }

    /// Resolved placement: `origin` is the decision, `size` reflects the screen clamping.
    struct PanelPlacement: Equatable {
        var origin: NSPoint
        var size: NSSize

        var frame: NSRect { NSRect(origin: origin, size: size) }
    }

    /// Pure placement for the classic panel, shared by the live controller and the unit tests.
    static func placement(theme: PanelTheme = .classic, input: PanelPlacementInput) -> PanelPlacement {
        classicPlacement(input)
    }

    /// Whether the system currently retracts the menu bar, so the item's window has no on-screen band
    /// to hang the panel from and anchoring to it would float the panel above the usable area.
    static func menuBarIsHidden(for screen: NSScreen?) -> Bool {
        guard let screen else { return false }
        return menuBarIsHidden(
            systemOptions: NSApp.currentSystemPresentationOptions,
            menuBarVisible: NSMenu.menuBarVisible(),
            screenFrame: screen.frame,
            visibleFrame: screen.visibleFrame
        )
    }

    /// `.hideMenuBar` is unconditional. Auto-hide only counts while the bar is actually retracted: a
    /// temporarily revealed bar still gives the item a real anchor, so the panel must follow it.
    static func menuBarIsHidden(
        systemOptions: NSApplication.PresentationOptions,
        menuBarVisible: Bool,
        screenFrame: NSRect,
        visibleFrame: NSRect
    ) -> Bool {
        if systemOptions.contains(.hideMenuBar) { return true }
        guard !menuBarVisible else { return false }
        if systemOptions.contains(.autoHideMenuBar) { return true }
        return visibleFrame.maxY >= screenFrame.maxY - 0.5
    }

    /// Puts the card's top edge just under the status item, centred on it, clamped into the visible
    /// frame of whichever screen hosts the item (a menu bar on a secondary display included).
    private static func classicPlacement(_ input: PanelPlacementInput) -> PanelPlacement {
        let visible = input.visibleFrame
        let width = min(input.size.width, visible.width - screenMargin * 2)
        let height = min(input.size.height, visible.height - screenMargin * 2)
        var x = (input.anchor?.midX ?? visible.midX) - width / 2
        x = min(max(x, visible.minX + screenMargin), visible.maxX - width - screenMargin)
        x = clearOfNotch(x, width: width, input: input, trailingInset: screenMargin)
        // A retracted menu bar leaves the item window off-screen: pin the card to the usable top
        // instead of following a nonexistent band, which is what floated or clipped it.
        let top = input.menuBarHidden ? visible.maxY : (input.anchor?.minY ?? visible.maxY)
        let y = max(top - height - topGap, visible.minY + screenMargin)
        return PanelPlacement(
            origin: NSPoint(x: x.rounded(), y: y.rounded()),
            size: NSSize(width: width, height: height)
        )
    }

    /// The notch band between the two auxiliary areas, when this display has a camera housing.
    private static func notchSpan(_ input: PanelPlacementInput) -> ClosedRange<CGFloat>? {
        let left = input.auxiliaryTopLeftArea
        let right = input.auxiliaryTopRightArea
        guard !left.isEmpty, !right.isEmpty, right.minX > left.maxX else { return nil }
        return left.maxX ... right.minX
    }

    /// Keeps the panel out from under the notch when the item itself is hidden by the housing, or when
    /// there is no anchor and the centred fallback lands under it. A visible item keeps its centred
    /// card even when the card's width reaches into the notch's column: the card hangs below the
    /// menu-bar band, where nothing obscures it.
    private static func clearOfNotch(
        _ x: CGFloat,
        width: CGFloat,
        input: PanelPlacementInput,
        trailingInset: CGFloat
    ) -> CGFloat {
        guard let notch = notchSpan(input) else { return x }
        guard x < notch.upperBound, x + width > notch.lowerBound else { return x }
        if let anchor = input.anchor,
           anchor.maxX <= notch.lowerBound || anchor.minX >= notch.upperBound {
            return x
        }
        let visible = input.visibleFrame
        let minX = visible.minX + screenMargin
        let maxX = max(minX, visible.maxX - width - screenMargin)
        let trailing = min(max(visible.maxX - width - trailingInset, minX), maxX)
        if trailing >= notch.upperBound { return trailing }
        // Wider than the space right of the notch: start just beside it when that still fits.
        if notch.upperBound <= maxX { return notch.upperBound }
        return x
    }
}

/// Borderless non-activating panel that still accepts key focus for arrow keys, Esc, shortcuts,
/// and text fields. Mirrors `CameraFloatingPanel`'s first-click `makeKey()` guard and escalates
/// app activation only when a text input responder takes focus (for CJK IME / Emoji / ⌘C/⌘V).
final class MenuBarPanel: NSPanel {
    let input = PanelInputState()
    var onTextInputFocused: (() -> Void)?

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    /// A nonactivating panel can otherwise swallow the first click that makes it key before
    /// SwiftUI controls receive the action (same precedent as `CameraFloatingPanel`).
    override func sendEvent(_ event: NSEvent) {
        if event.type == .mouseMoved {
            input.mouseMoved()
        }
        if event.type == .leftMouseDown, !isKeyWindow {
            makeKey()
        }
        super.sendEvent(event)
    }

    override func makeFirstResponder(_ responder: NSResponder?) -> Bool {
        let accepted = super.makeFirstResponder(responder)
        if accepted, Self.isTextInputResponder(responder) {
            onTextInputFocused?()
        }
        return accepted
    }

    static func isTextInputResponder(_ responder: NSResponder?) -> Bool {
        responder is NSTextView || responder is NSTextField
    }
}

/// Hosting view that delivers the very first click even while the app is inactive.
final class PanelHostingView<Content: View>: NSHostingView<Content> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

/// Pure decision for whether losing key status on the control-center panel should dismiss it.
struct PanelResignKeyDecision: Equatable, Sendable {
    enum Exemption: Equatable, Sendable {
        case panelNotVisible
        case voiceOrPressActive
        case modalConfirmationActive
        case panelOwnedWindowOrMenu
        case cameraWindowActive
        case statusItemInteraction
    }

    enum Outcome: Equatable, Sendable {
        case hide
        case keepOpen(Exemption)
    }

    struct Context: Equatable, Sendable {
        var isPanelVisible: Bool
        var isVoiceOrPressActive: Bool = false
        var isModalConfirmationActive: Bool = false
        var newKeyWindowIsPanelOwned: Bool = false
        var hasVisiblePanelOwnedTransientWindow: Bool = false
        var isCameraWindowActive: Bool = false
        var isStatusItemInteraction: Bool = false
    }

    static func decide(_ context: Context) -> Outcome {
        guard context.isPanelVisible else { return .keepOpen(.panelNotVisible) }
        if context.isVoiceOrPressActive { return .keepOpen(.voiceOrPressActive) }
        if context.isModalConfirmationActive { return .keepOpen(.modalConfirmationActive) }
        if context.newKeyWindowIsPanelOwned || context.hasVisiblePanelOwnedTransientWindow {
            return .keepOpen(.panelOwnedWindowOrMenu)
        }
        if context.isCameraWindowActive { return .keepOpen(.cameraWindowActive) }
        if context.isStatusItemInteraction { return .keepOpen(.statusItemInteraction) }
        return .hide
    }
}
