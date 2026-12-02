import SwiftUI
import MijiaCore

public struct ClassicDeviceCardView: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.effectiveReduceMotion) private var reduceMotion
    @Environment(\.isEditingLayout) private var isEditingLayout
    @AppStorage(PanelPrefs.climatePanelKey) private var climatePanelModule: Bool = true
    /// Observed so a temperature-unit change in Settings re-renders open cards (#52).
    @AppStorage(TemperatureUnitPreference.storageKey) private var temperatureUnitRaw = TemperatureUnitPreference.system.rawValue

    public let device: SmartDevice
    public let store: HomeStore
    public let showRoomBadge: Bool
    public let isCompactTile: Bool
    public let quickIndex: Int?

    @State private var isHovered: Bool = false
    @State private var speakerInputText: String = ""

    public init(
        device: SmartDevice,
        store: HomeStore,
        showRoomBadge: Bool = false,
        isCompactTile: Bool = false,
        quickIndex: Int? = nil
    ) {
        self.device = device
        self.store = store
        self.showRoomBadge = showRoomBadge
        self.isCompactTile = isCompactTile
        self.quickIndex = quickIndex
    }

    private var layoutScope: String { store.selectedRoomId ?? "all" }

    private var isCameraDevice: Bool {
        if case .camera(let spec) = device.kind { return spec.supportsLiveView }
        return false
    }

    public static func showsAllOffMenuOption(for device: SmartDevice) -> Bool {
        !device.isLocalLightGroup && !device.kind.isGenericDevice && !device.kind.isCover && !device.kind.isCamera
    }

    private var panelLayout: PanelLayoutStore { PanelLayoutStore.shared(for: store.userDefaults) }

    /// A size saved by the liquid-glass theme can be `.small` or `.hero`; the classic grid has no
    /// such shape, so it displays and behaves as the nearest classic size (the stored value stays).
    private var chosenSize: TileSize { classicTileSize(panelLayout.size(of: device.id, scope: layoutScope)) }

    private var resolvedSize: TileSize {
        classicTileSize(DeviceLayoutPrefs.resolved(chosenSize, device: device, compactGrid: store.isCompactGridMode, climatePanel: climatePanelModule))
    }

    private var isExpanded: Bool {
        guard device.isOnline else { return false }
        if isEditingLayout { return false }
        return store.expandedDeviceId == device.id
    }

    private var isFavorite: Bool {
        store.favoriteDeviceIds.contains(device.id)
    }

    private var isKeyboardFocused: Bool {
        store.focusedDeviceId == device.id
    }

    private var shouldShowQuickBadge: Bool {
        quickIndex != nil && (store.isOptionKeyPressed || store.focusedDeviceId != nil)
    }

    var accent: Color { DevicePalette.accentColor(for: device) }

    /// Climate tiles wear their family colour when on; every other kind keeps the plain well.
    private var tileTint: Color? {
        if case .climate = device.kind { return DesignTokens.Orb.climate }
        return nil
    }

    /// The device is running: a lit well, never an opaque slab.
    private var isLit: Bool { store.presentsAsActive(device) }

    private var shownStatus: String { store.presentedStatus(for: device) }

    /// One presentation state drives the fill; the ink stays the window's `primary` / `secondary`.
    private var surface: ClassicTileSurface {
        ClassicTileSurface(isActive: isLit, tint: tileTint, scheme: colorScheme)
    }

    private var statusColor: Color { surface.secondaryInk }

    private var nameColor: Color { surface.ink }

    /// One spoken sentence for the whole card: name, power state and the detail subtitle (#41).
    private var accessibilitySummary: String {
        if device.isLocalLightGroup {
            let groupState = store.localLightGroup(id: device.id).map { store.localLightGroupState(for: $0) }
            return LocalLightGroupPresentation.cardAccessibilitySummary(
                for: device,
                state: groupState,
                readout: store.readout(for: device.id)
            )
        }
        switch store.readout(for: device.id) {
        case .waiting:
            return L10n.tr("\(device.name)，等待中", "\(device.name), waiting")
        case .possiblyStale:
            return L10n.tr("\(device.name)，可能过期", "\(device.name), possibly stale")
        case .live:
            break
        }
        guard device.isOnline else {
            return L10n.tr("\(device.name)，离线", "\(device.name), offline")
        }
        if case .generic(let spec) = device.kind, spec.isReadOnly {
            let subtitle = shownStatus.replacingOccurrences(of: " · ", with: L10n.tr("，", ", "))
            return L10n.format("%@，只读，%@", "%@, read only, %@", device.name, subtitle)
        }
        let state = device.isActiveOn ? L10n.tr("已开启", "on") : L10n.tr("已关闭", "off")
        let subtitle = shownStatus.replacingOccurrences(of: " · ", with: L10n.tr("，", ", "))
        let off = L10n.tr("已关闭", "Off")
        let on = L10n.tr("已开启", "On")
        if subtitle == off || subtitle == on || subtitle.isEmpty {
            return L10n.tr("\(device.name)，\(state)", "\(device.name), \(state)")
        }
        return L10n.tr("\(device.name)，\(state)，\(subtitle)", "\(device.name), \(state), \(subtitle)")
    }

    private var favoriteStarColor: Color { statusColor }

    public var body: some View {
        let _ = store.effectiveLanguage
        if !isCompactTile, resolvedSize != .half, case .climate(let spec) = device.kind,
           climatePanelModule || chosenSize != .auto {
            ClassicClimatePanelModule(device: device, spec: spec, store: store, showRoomBadge: showRoomBadge)
                .contextMenu { contextMenuItems }
        } else if case .sensor(let spec) = device.kind, (spec.temperature != nil || spec.humidity != nil) {
            ClassicSensorCardView(
                device: device,
                spec: spec,
                store: store,
                isCompact: isCompactTile,
                showRoomBadge: showRoomBadge
            )
            .contextMenu { contextMenuItems }
        } else {
            cardBody
        }
    }

    private var cardBody: some View {
        VStack(alignment: .leading, spacing: 0) {
            if isCompactTile {
                compactHeaderRow
                    .frame(minHeight: 56, maxHeight: isExpanded ? nil : .infinity)
            } else {
                headerRow
                    .frame(maxHeight: isExpanded ? nil : .infinity)
            }

            if isExpanded && store.hasDetailDrawer(for: device) {
                detailDrawer
                    .padding(.horizontal, ClassicDesign.Space.m)
                    .padding(.top, ClassicDesign.Space.xs)
                    .padding(.bottom, ClassicDesign.Space.m)
                    .transition(AppleMotion.drawerTransition(reduceMotion: reduceMotion))
            }
        }
        .classicTile(isActive: isLit, cornerRadius: ClassicDesign.Radius.card, tint: tileTint)
        .overlay(
            RoundedRectangle(cornerRadius: ClassicDesign.Radius.card, style: .continuous)
                .strokeBorder(isKeyboardFocused ? accent.opacity(0.85) : Color.clear, lineWidth: 1.6)
        )
        .opacity(device.isOnline ? 1.0 : 0.58)
        .onHover { hovering in
            isHovered = hovering
        }
        .contextMenu { contextMenuItems }
    }

    @ViewBuilder
    private var contextMenuItems: some View {
        DeviceCardContextMenuItems(
            device: device,
            store: store,
            isExpanded: isExpanded
        )
    }

    // MARK: - Compact 2-Column Header (Left Icon Toggles, Right Area Expands)

    private var compactHeaderRow: some View {
        SplitDeviceTileHeader(
            device: device,
            store: store,
            statusText: shownStatus.replacingOccurrences(of: " · ", with: L10n.tr("，", ", ")),
            nameColor: nameColor,
            statusColor: statusColor,
            accessibilitySummary: accessibilitySummary,
            isExpanded: isExpanded,
            isHeroTile: false,
            leadingPadding: ClassicDesign.Space.m,
            trailingPadding: ClassicDesign.Space.m,
            verticalPadding: ClassicDesign.Space.s,
            chevronOnHoverOnly: true,
            orb: { iconBadge },
            readOnlyBadge: { genericReadOnlyBadge },
            quickBadge: {
                if let quickIndex, shouldShowQuickBadge {
                    quickIndexPill(quickIndex)
                }
            }
        )
    }

    // MARK: - Generic Read-Only Badge (#6)

    /// A status-only device never claims a control it cannot offer.
    @ViewBuilder
    private var genericReadOnlyBadge: some View {
        if case .generic(let spec) = device.kind, spec.isReadOnly {
            Text(L10n.tr("只读", "Read only"))
                .font(.system(size: DesignTokens.TypeSize.footnote))
                .foregroundStyle(ClassicDesign.secondaryInk)
                .fixedSize()
        }
    }

    // MARK: - Standard Single-Column Row (Icon Toggles, Name Expands)

    /// The same rule as the half-width tile (`SplitDeviceTileHeader`): with both a switch and a
    /// drawer, the icon switches and the name and status open the controls. Anything else keeps
    /// the whole row as its one action.
    private var headerSplitPrimary: DeviceTilePrimaryKind? {
        if case .split(let primary) = DeviceTileActionLayout.resolve(for: device, store: store) { return primary }
        return nil
    }

    private var headerTitleBlock: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: ClassicDesign.Space.xs) {
                Text(device.name)
                    .font(.system(size: DesignTokens.TypeSize.body, weight: .semibold))
                    .foregroundStyle(nameColor)
                    .lineLimit(1)

                if let roomLabel = DeviceRoomBadge.label(roomName: device.roomName, title: device.name, showRoomBadge: showRoomBadge) {
                    Text(roomLabel)
                        .font(.system(size: DesignTokens.TypeSize.caption))
                        .foregroundStyle(ClassicDesign.secondaryInk)
                        .lineLimit(1)
                }

                genericReadOnlyBadge
            }

            Text(shownStatus.replacingOccurrences(of: " · ", with: L10n.tr("，", ", ")))
                .font(.system(size: DesignTokens.TypeSize.caption, weight: device.isActiveOn ? .medium : .regular))
                .monospacedDigit()
                .foregroundStyle(statusColor)
                .lineLimit(1)
        }
    }

    @ViewBuilder
    private var headerActionArea: some View {
        if let primary = headerSplitPrimary {
            HStack(spacing: ClassicDesign.Space.m) {
                Button {
                    guard !isEditingLayout else { return }
                    withAnimation(AppleMotion.resolve(.snappy, reduceMotion: reduceMotion)) {
                        _ = DeviceTileActionLayout.performPrimary(for: device, store: store)
                    }
                } label: {
                    iconBadge
                        .frame(minHeight: DesignTokens.minHitTarget)
                        .contentShape(Rectangle())
                }
                .buttonStyle(PressableCardButtonStyle())
                .accessibilityLabel(Text(accessibilitySummary))
                .accessibilityHint(Text(DeviceTileActionLayout.primaryHint(for: device, kind: primary)))
                .panelHelp(DeviceTileActionLayout.primaryTooltip(for: device, kind: primary))
                .panelControlGesture(for: device, store: store, ringAlignment: .center, ringDiameter: 38,
                                     opensCameraLive: primary == .cameraLive, label: device.name)

                Button {
                    guard !isEditingLayout else { return }
                    withAnimation(AppleMotion.resolve(.snappy, reduceMotion: reduceMotion)) {
                        DeviceTileActionLayout.performAdjust(for: device, store: store)
                    }
                } label: {
                    HStack(spacing: 0) {
                        headerTitleBlock
                        Spacer(minLength: ClassicDesign.Space.xs)
                    }
                    .frame(minHeight: DesignTokens.minHitTarget)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text(DeviceTileActionLayout.adjustAccessibilityLabel(deviceName: device.name, isExpanded: isExpanded)))
                .panelHelp(DeviceTileActionLayout.adjustTooltip(isExpanded: isExpanded))
            }
        } else {
            wholeRowButton
        }
    }

    private var wholeRowButton: some View {
        let canAdjust = device.isOnline && store.hasDetailDrawer(for: device)
        return Button {
            guard !isEditingLayout else { return }
            withAnimation(AppleMotion.resolve(.snappy, reduceMotion: reduceMotion)) {
                if device.isPrimaryToggleable || (isCameraDevice && device.isOnline) {
                    _ = DeviceTileActionLayout.performPrimary(for: device, store: store)
                } else if canAdjust {
                    DeviceTileActionLayout.performAdjust(for: device, store: store)
                }
            }
        } label: {
            HStack(spacing: ClassicDesign.Space.m) {
                iconBadge
                headerTitleBlock
                Spacer(minLength: ClassicDesign.Space.xs)
            }
            .frame(minHeight: DesignTokens.minHitTarget)
            .contentShape(Rectangle())
        }
        .buttonStyle(PressableCardButtonStyle())
        .accessibilityLabel(Text(accessibilitySummary))
        .accessibilityHint(Text(isCameraDevice && device.isOnline
            ? L10n.tr("打开实时画面", "Open live view")
            : device.isPrimaryToggleable
                ? L10n.tr("切换开关", "Toggle power")
                : canAdjust
                    ? L10n.tr("展开详细控制", "Expand controls")
                    : (device.isLocalLightGroup && !device.isOnline
                        ? LocalLightGroupPresentation.unavailableAccessibilityHint()
                        : L10n.tr("只读状态", "Read only"))))
        .panelHelp(isCameraDevice && device.isOnline
            ? L10n.tr("点击打开摄像头实时小窗", "Click to open live camera window")
            : device.isPrimaryToggleable
                ? L10n.tr("点击直接切换开关", "Click to toggle power")
                : canAdjust
                    ? DeviceTileActionLayout.adjustTooltip(isExpanded: isExpanded)
                    : (device.isLocalLightGroup && !device.isOnline
                        ? LocalLightGroupPresentation.unavailableAccessibilityHint()
                        : device.name))
        .panelControlGesture(for: device, store: store, ringAlignment: .leading,
                             ringDiameter: 38, slideAlignment: .trailing, slideWidth: 72, reserveSlideSpace: true,
                             opensCameraLive: isCameraDevice, label: device.name)
    }

    private var headerRow: some View {
        let canAdjust = device.isOnline && store.hasDetailDrawer(for: device)
        let isSplit = headerSplitPrimary != nil
        return HStack(spacing: ClassicDesign.Space.xs) {
            headerActionArea

            // Quick Index Pill + Favorite Star + Drawer Chevron
            HStack(spacing: 0) {
                if let quickIndex, shouldShowQuickBadge {
                    quickIndexPill(quickIndex)
                }
                if isCameraDevice, device.isOnline {
                    Button {
                        guard !isEditingLayout else { return }
                        store.openCameraLiveView(device.id)
                    } label: {
                        Image(systemName: "pip.enter")
                            .font(.system(size: DesignTokens.TypeSize.caption, weight: .semibold))
                            .foregroundStyle(ClassicDesign.secondaryInk)
                            .frame(width: ClassicDesign.iconButton, height: ClassicDesign.iconButton)
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(Text(L10n.tr("打开 \(device.name) 实时画面小窗", "Open \(device.name) floating live view")))
                    .panelHelp(L10n.tr("打开实时画面小窗", "Open floating live view"))
                }

                if isHovered || isExpanded || isFavorite {
                    Button {
                        guard !isEditingLayout else { return }
                        withAnimation(AppleMotion.resolve(.snappy, reduceMotion: reduceMotion)) {
                            store.toggleFavorite(device.id)
                        }
                    } label: {
                        Image(systemName: isFavorite ? "star.fill" : "star")
                            .font(.system(size: DesignTokens.TypeSize.caption, weight: .semibold))
                            .foregroundStyle(isFavorite ? favoriteStarColor : ClassicDesign.tertiaryInk)
                            .frame(width: DesignTokens.minHitTarget, height: DesignTokens.minHitTarget)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(Text(isFavorite
                        ? L10n.tr("取消常用星标 \(device.name)", "Remove \(device.name) from favorites")
                        : L10n.tr("设为常用星标 \(device.name)", "Add \(device.name) to favorites")))
                    .panelHelp(isFavorite ? L10n.tr("从常用中移除", "Remove from Favorites") : L10n.tr("加入常用", "Add to Favorites"))
                }

                if canAdjust {
                    Button {
                        guard !isEditingLayout else { return }
                        withAnimation(AppleMotion.resolve(.snappy, reduceMotion: reduceMotion)) {
                            DeviceTileActionLayout.performAdjust(for: device, store: store)
                        }
                    } label: {
                        Image(systemName: "chevron.right")
                            .font(.system(size: DesignTokens.TypeSize.footnote, weight: .semibold))
                            .foregroundStyle(isExpanded ? ClassicDesign.secondaryInk : ClassicDesign.tertiaryInk)
                            .rotationEffect(.degrees(isExpanded ? 90 : 0))
                            .frame(width: ClassicDesign.iconButton, height: ClassicDesign.iconButton)
                            // Always drawn, in low-contrast ink, so a row that opens says so before hover.
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    // The name area is already the expand button in a split row; one spoken entry is enough.
                    .accessibilityHidden(isSplit)
                    .accessibilityLabel(Text(DeviceTileActionLayout.adjustAccessibilityLabel(deviceName: device.name, isExpanded: isExpanded)))
                    .panelHelp(DeviceTileActionLayout.adjustTooltip(isExpanded: isExpanded))
                }
            }
        }
        .padding(.horizontal, ClassicDesign.Space.m)
        .padding(.vertical, ClassicDesign.Space.m)
    }

    private func quickIndexPill(_ index: Int) -> some View {
        Text("\(index)")
            .font(.system(size: DesignTokens.TypeSize.caption, weight: .semibold, design: .rounded))
            .monospacedDigit()
            .foregroundStyle(statusColor)
            .padding(.horizontal, ClassicDesign.Space.xs)
            .background(
                RoundedRectangle(cornerRadius: DesignTokens.Radius.label, style: .continuous)
                    .fill(ClassicDesign.controlFill(colorScheme))
            )
    }

    private var iconBadge: some View {
        // 90:10 — a running device spends the family colour; an idle one stays neutral.
        let on = device.isActiveOn && device.isOnline
        return ZStack {
            Circle()
                .fill(on ? accent.opacity(colorScheme == .dark ? 0.24 : 0.16) : ClassicDesign.controlFill(colorScheme))
                .frame(width: ClassicDesign.orbSize, height: ClassicDesign.orbSize)
            Image(systemName: resolvedSymbolName)
                .font(.system(size: DesignTokens.TypeSize.body, weight: .semibold))
                .foregroundStyle(on ? accent : ClassicDesign.secondaryInk)
                .symbolEffect(.bounce, value: reduceMotion ? false : on)
        }
        .animation(AppleMotion.resolve(.stack, reduceMotion: reduceMotion), value: on)
    }

    private var resolvedSymbolName: String {
        if device.isLocalLightGroup {
            return (device.isActiveOn && device.isOnline) ? "lightbulb.2.fill" : "lightbulb.2"
        }
        if case .vacuum = device.kind {
            return "circle.dotted.circle.fill"
        }
        return device.sfSymbolName
    }

    // MARK: - Expandable Detail Drawer

    @ViewBuilder
    private var detailDrawer: some View {
        if device.isLocalLightGroup, let group = store.localLightGroup(id: device.id) {
            ClassicLocalLightGroupDrawer(
                group: group,
                state: store.localLightGroupState(for: group),
                store: store,
                accent: accent,
                statusColor: statusColor
            )
        } else {
            VStack(alignment: .leading, spacing: 10) {
                if device.hasDetailDrawer {
                    detailControls
                } else if case .generic(let spec) = device.kind, !spec.alerts.isEmpty {
                    GenericDetailDrawer(
                        device: device,
                        store: store,
                        spec: spec,
                        statusColor: statusColor
                    )
                }
                DeviceFacetSection(
                    device: device,
                    store: store,
                    accent: accent,
                    statusColor: statusColor
                )
            }
        }
    }

    @ViewBuilder
    private var detailControls: some View {
        switch device.kind {
        case .light(let spec):
            lightDrawer(spec)
        case .climate(let spec):
            climateDrawer(spec)
        case .fan(let spec):
            fanDrawer(spec)
        case .plug(let spec):
            plugDrawer(spec)
        case .fridge(let spec):
            fridgeDrawer(spec)
        case .vacuum(let spec):
            vacuumDrawer(spec)
        case .speaker(let spec):
            speakerDrawer(spec)
        case .tv(let spec):
            tvDrawer(spec)
        case .camera(let spec):
            cameraDrawer(spec)
        case .sensor:
            EmptyView()
        case .cover(let spec):
            CoverDetailDrawer(
                device: device,
                spec: spec,
                store: store,
                accent: accent,
                statusColor: statusColor
            )
        case .appliance(let spec):
            ApplianceDetailDrawer(
                device: device,
                spec: spec,
                store: store,
                accent: accent,
                statusColor: statusColor
            )
        case .generic(let spec):
            GenericDetailDrawer(
                device: device,
                store: store,
                spec: spec,
                statusColor: statusColor
            )
        case .humidifier(let spec):
            humidifierDrawer(spec)
        case .valve:
            EmptyView()
        }
    }

    private func humidifierDrawer(_ spec: HumidifierSpec) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            if spec.humidityWritable, let target = spec.targetHumidity {
                ClassicLiquidGlassSlider(
                    value: Binding(
                        get: { Double(target) },
                        set: { store.setHumidifierHumidity(device.id, percent: Int($0.rounded())) }
                    ),
                    in: Double(spec.minHumidity)...Double(max(spec.minHumidity + 1, spec.maxHumidity)),
                    step: Double(spec.step),
                    iconName: "humidity.fill",
                    iconColor: statusColor,
                    trackFill: accent.opacity(0.85),
                    formattedValue: "\(target)%"
                )
                .disabled(!device.isOnline)
                .accessibilityLabel(Text(L10n.tr("目标湿度", "Target humidity")))
            }

            if !spec.availableModes.isEmpty, spec.modeWritable {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(spec.availableModes, id: \.self) { mode in
                            Button(SmartDevice.localizeApplianceMode(mode)) {
                                store.setHumidifierMode(device.id, mode: mode)
                            }
                            .buttonStyle(ClassicPillActionButtonStyle(
                                isSelected: spec.currentMode == mode,
                                tintColor: accent
                            ))
                            .disabled(!device.isOnline)
                        }
                    }
                    .padding(6)
                }
                .padding(-6)
            }

            if let current = spec.currentHumidity.flatMap(DeviceSynthesizer.roundedInt) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(L10n.tr("当前湿度", "Current humidity"))
                        .font(.system(size: DesignTokens.TypeSize.caption, weight: .medium))
                        .foregroundStyle(.secondary)
                    Spacer(minLength: 8)
                    DetailValueText(text: "\(current)%", color: statusColor)
                }
                .padding(.horizontal, 8)
            }
        }
    }


    // MARK: - 1. Light Detail Controls

    private func lightDrawer(_ spec: LightSpec) -> some View {
        let brightnessVal = Double(spec.brightnessPercent ?? (spec.isOn ? 80 : 0))
        let kelvinVal = Double(spec.colorTempKelvin ?? 4000)

        return VStack(alignment: .leading, spacing: 10) {
            if spec.brightnessWritable {
            // Liquid Glass Brightness Slider
            ClassicLiquidGlassSlider(
                value: Binding(
                    get: { brightnessVal },
                    set: { store.setLightBrightness(device.id, percent: Int($0.rounded())) }
                ),
                in: 1...100,
                step: 1,
                iconName: "sun.max.fill",
                iconColor: statusColor,
                trackFill: DesignTokens.active.opacity(0.85),
                formattedValue: "\(Int(brightnessVal))%"
            )
            .disabled(!device.isOnline)
            }

            if spec.colorWritable, spec.minKelvin < spec.maxKelvin {
            let clampedKelvin = min(max(kelvinVal, Double(spec.minKelvin)), Double(spec.maxKelvin))
            // Liquid Glass Color Temperature Slider (Physical Kelvin Spectrum)
            ClassicLiquidGlassSlider(
                value: Binding(
                    get: { clampedKelvin },
                    set: { store.setLightColorTemp(device.id, kelvin: Int($0.rounded())) }
                ),
                in: Double(spec.minKelvin)...Double(spec.maxKelvin),
                step: 100,
                iconName: "thermometer.sun.fill",
                iconColor: Color.orange,
                trackFill: LinearGradient(
                    colors: [
                        DesignTokens.Spectrum.warm.opacity(0.85),
                        DesignTokens.Spectrum.neutral.opacity(0.80),
                        DesignTokens.Spectrum.cool.opacity(0.88)
                    ],
                    startPoint: .leading,
                    endPoint: .trailing
                ),
                isSpectrumTrack: true,
                formattedValue: "\(Int(clampedKelvin))K"
            )
            .disabled(!device.isOnline)
            }

            // Scene Effect Presets (Day / Night / TV / Hospitality)
            if !spec.availableEffects.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(spec.availableEffects, id: \.self) { effect in
                            let selected = (spec.currentEffect == effect)
                            Button(SmartDevice.localizeEffect(effect)) {
                                store.setLightEffect(device.id, effect: effect)
                            }
                            .buttonStyle(ClassicPillActionButtonStyle(isSelected: selected, tintColor: accent))
                            .disabled(!device.isOnline)
                        }
                    }
                    .padding(6)
                }
                .padding(-6)
            }
        }
    }

    // MARK: - 2. Climate (AC / Heater) Detail Controls

    private func climateDrawer(_ spec: ClimateSpec) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            if spec.temperatureWritable {
            HStack {
                Button {
                    store.stepClimateTemperature(device.id, delta: -L10n.celsiusStep(spec.step))
                } label: {
                    Image(systemName: "minus")
                        .font(.system(size: DesignTokens.TypeSize.body, weight: .bold))
                        .frame(width: 32, height: 28)
                        .classicAdaptiveGlass(in: Capsule(style: .continuous), interactive: true)
                }
                .buttonStyle(PressableCardButtonStyle())
                .accessibilityLabel(Text(L10n.tr("降低目标温度", "Lower target temperature")))
                .panelControlGesture(.temperatureStep(-L10n.celsiusStep(spec.step)), for: device, store: store)
                .disabled(!device.isOnline)

                Spacer()

                VStack(spacing: 1) {
                    Text(L10n.temperature(spec.targetTemperature))
                        .font(.system(size: DesignTokens.TypeSize.reading, weight: .bold, design: .rounded))
                        .monospacedDigit()
                    if let cur = spec.currentTemperature {
                        Text(L10n.format("当前室温 %@", "Room %@", L10n.temperature(cur, fractionDigits: 1)))
                            .font(.system(size: DesignTokens.TypeSize.caption, weight: .medium))
                            .foregroundStyle(.secondary)
                    } else {
                        Text(L10n.tr("设定温度", "Target Temp"))
                            .font(.system(size: DesignTokens.TypeSize.caption, weight: .medium))
                            .foregroundStyle(.secondary)
                    }
                }

                Spacer()

                Button {
                    store.stepClimateTemperature(device.id, delta: L10n.celsiusStep(spec.step))
                } label: {
                    Image(systemName: "plus")
                        .font(.system(size: DesignTokens.TypeSize.body, weight: .bold))
                        .frame(width: 32, height: 28)
                        .classicAdaptiveGlass(in: Capsule(style: .continuous), interactive: true)
                }
                .buttonStyle(PressableCardButtonStyle())
                .accessibilityLabel(Text(L10n.tr("升高目标温度", "Raise target temperature")))
                .panelControlGesture(.temperatureStep(L10n.celsiusStep(spec.step)), for: device, store: store)
                .disabled(!device.isOnline)
            }
            .padding(.horizontal, 8)
            }

            // HVAC Modes
            if !spec.availableModes.isEmpty {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(spec.availableModes, id: \.self) { mode in
                        let selected = (spec.hvacMode == mode)
                        Button(SmartDevice.localizeHVACMode(mode)) {
                            store.setClimateMode(device.id, mode: mode)
                        }
                        .buttonStyle(ClassicPillActionButtonStyle(isSelected: selected, tintColor: accent))
                        .panelControlGesture(.mode(mode), for: device, store: store)
                        .disabled(!device.isOnline)
                    }
                }
                .padding(6)
            }
            .padding(-6)
            }
        }
    }

    // MARK: - 3. Fan Detail Controls

    private func fanDrawer(_ spec: FanSpec) -> some View {
        let hasTelemetry = spec.pm25Density != nil || spec.airQuality != nil
            || spec.temperature != nil || spec.humidity != nil || spec.filterLifePercent != nil
        return VStack(alignment: .leading, spacing: 8) {
            if hasTelemetry {
                HStack(spacing: 12) {
                    if spec.pm25Density != nil || spec.airQuality != nil {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(L10n.tr("空气质量 (PM2.5)", "Air Quality (PM2.5)"))
                                .font(.system(size: DesignTokens.TypeSize.micro, weight: .medium))
                                .foregroundStyle(.secondary)
                            HStack(alignment: .firstTextBaseline, spacing: 4) {
                                if let pm25 = spec.pm25Density {
                                    Text("\(pm25)")
                                        .font(.system(size: DesignTokens.TypeSize.body, weight: .semibold, design: .rounded))
                                        .monospacedDigit()
                                }
                                if let aq = SmartDevice.localizeAirQuality(spec.airQuality, pm25: spec.pm25Density) {
                                    Text(aq)
                                        .font(.system(size: DesignTokens.TypeSize.control, weight: .semibold))
                                        .foregroundStyle(airQualityColor(pm25: spec.pm25Density, raw: spec.airQuality))
                                }
                            }
                        }
                    }

                    if spec.temperature != nil || spec.humidity != nil {
                        if spec.pm25Density != nil || spec.airQuality != nil {
                            Divider().frame(height: 22)
                        }
                        VStack(alignment: .leading, spacing: 2) {
                            Text(L10n.tr("温湿度", "Temp & Hum"))
                                .font(.system(size: DesignTokens.TypeSize.micro, weight: .medium))
                                .foregroundStyle(.secondary)
                            Text(fanEnvironmentReadout(spec))
                                .font(.system(size: DesignTokens.TypeSize.body, weight: .semibold, design: .rounded))
                                .monospacedDigit()
                        }
                    }

                    if let filterLife = spec.filterLifePercent {
                        if spec.pm25Density != nil || spec.airQuality != nil || spec.temperature != nil || spec.humidity != nil {
                            Divider().frame(height: 22)
                        }
                        VStack(alignment: .leading, spacing: 2) {
                            Text(L10n.tr("滤芯余量", "Filter Life"))
                                .font(.system(size: DesignTokens.TypeSize.micro, weight: .medium))
                                .foregroundStyle(.secondary)
                            Text("\(filterLife)%")
                                .font(.system(size: DesignTokens.TypeSize.body, weight: .semibold, design: .rounded))
                                .monospacedDigit()
                        }
                    }

                    Spacer(minLength: 0)
                }
            }

            if spec.speedWritable, let pct = spec.percentage {
                let speedVal = Double(max(1, min(100, pct)))
                ClassicLiquidGlassSlider(
                    value: Binding(
                        get: { speedVal },
                        set: { store.setFanPercentage(device.id, percent: Int($0.rounded())) }
                    ),
                    in: 1...100,
                    step: 1,
                    iconName: "wind",
                    iconColor: statusColor,
                    trackFill: DesignTokens.Purifier.speedTrackBottom.opacity(0.85),
                    formattedValue: "\(Int(speedVal))%"
                )
                .disabled(!device.isOnline)
            }

            if !spec.availablePresetModes.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(spec.availablePresetModes, id: \.self) { mode in
                            let selected = (spec.presetMode == mode)
                            Button(SmartDevice.localizeFanPreset(mode)) {
                                store.setFanPresetMode(device.id, preset: mode)
                            }
                            .buttonStyle(ClassicPillActionButtonStyle(isSelected: selected, tintColor: accent))
                            .disabled(!device.isOnline)
                        }
                    }
                    .padding(6)
                }
                .padding(-6)
            }
        }
    }

    private func fanEnvironmentReadout(_ spec: FanSpec) -> String {
        let validTemp = spec.temperature.flatMap { $0.isFinite ? $0 : nil }
        let roundedHumidity = spec.humidity.flatMap(DeviceSynthesizer.roundedInt)
        if let t = validTemp, let h = roundedHumidity {
            return "\(L10n.temperature(t, fractionDigits: 1)) · \(h)%"
        }
        if let t = validTemp {
            return L10n.temperature(t, fractionDigits: 1)
        }
        if let h = roundedHumidity {
            return "\(h)%"
        }
        return "—"
    }

    /// Colour for the grade core derives; an unrecognised raw grade stays neutral.
    private func airQualityColor(pm25: Int?, raw: String?) -> Color {
        switch AirQualityLevel(raw: raw, pm25: pm25)?.tone {
        case .good: return DesignTokens.Purifier.good
        case .moderate: return DesignTokens.Purifier.moderate
        case .poor: return DesignTokens.Purifier.poor
        case nil: return .secondary
        }
    }

    // MARK: - 4. Smart Plug (Coffee Machine) Controls

    private func plugDrawer(_ spec: PlugSpec) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(L10n.tr("实时功率", "Live Power"))
                        .font(.system(size: DesignTokens.TypeSize.caption, weight: .medium))
                        .foregroundStyle(.secondary)
                    Text(spec.powerWatts.map { String(format: "%.0f W", $0) } ?? "—")  // No meter is not 0 W.
                        .font(.system(size: DesignTokens.TypeSize.body, weight: .semibold, design: .rounded))
                        .monospacedDigit()
                }

                if let totalKwh = spec.energyKwh, totalKwh.isFinite, totalKwh >= 0 {
                    Divider().frame(height: 22)

                    VStack(alignment: .leading, spacing: 2) {
                        Text(L10n.tr("累计电量", "Cumulative"))
                            .font(.system(size: DesignTokens.TypeSize.caption, weight: .medium))
                            .foregroundStyle(.secondary)
                        Text(String(format: "%.2f kWh", totalKwh))
                            .font(.system(size: DesignTokens.TypeSize.body, weight: .semibold, design: .rounded))
                            .monospacedDigit()
                    }
                }

                Spacer()

                if spec.childLockEntityId != nil {
                    Toggle(
                        L10n.tr("按键锁", "Child Lock"),
                        isOn: Binding(
                            get: { spec.isChildLocked },
                            set: { store.setPlugChildLock(device.id, locked: $0) }
                        )
                    )
                    .toggleStyle(.glass)
                    .controlSize(.mini)
                    .font(.system(size: DesignTokens.TypeSize.caption, weight: .medium))
                    .disabled(!device.isOnline)
                }
            }
        }
    }

    // MARK: - 5. Smart Refrigerator Controls

    private func fridgeDrawer(_ spec: FridgeSpec) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            // Fridge & Freezer Target Steppers
            HStack(spacing: 10) {
                fridgeZoneBox(
                    title: L10n.tr("冷藏室", "Fridge"),
                    actual: spec.fridgeCurrentTemp,
                    target: spec.fridgeTargetTemp,
                    canAdjustTarget: spec.fridgeTargetEntityId != nil && spec.fridgeTargetPresent,
                    onStep: { store.stepFridgeTargetTemp(device.id, isFreezer: false, delta: $0) }
                )

                fridgeZoneBox(
                    title: L10n.tr("冷冻室", "Freezer"),
                    actual: spec.freezerCurrentTemp,
                    target: spec.freezerTargetTemp,
                    canAdjustTarget: spec.freezerTargetEntityId != nil && spec.freezerTargetPresent,
                    onStep: { store.stepFridgeTargetTemp(device.id, isFreezer: true, delta: $0) }
                )
            }

            if !spec.availableModes.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(spec.availableModes, id: \.self) { mode in
                            Button(SmartDevice.localizeFridgeMode(mode)) {
                                store.setFridgeMode(device.id, mode: mode)
                            }
                            .buttonStyle(ClassicPillActionButtonStyle(isSelected: spec.currentMode == mode, tintColor: accent))
                        }
                    }
                    .padding(6)
                }
                .padding(-6)
            }
        }
        .disabled(!device.isOnline)
    }

    private func fridgeZoneBox(
        title: String,
        actual: Double?,
        target: Double,
        canAdjustTarget: Bool,
        onStep: @escaping (Double) -> Void
    ) -> some View {
        let shape = RoundedRectangle(cornerRadius: DesignTokens.Radius.inset, style: .continuous)
        return VStack(alignment: .leading, spacing: 5) {
            HStack {
                Text(title)
                    .font(.system(size: DesignTokens.TypeSize.caption, weight: .semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                if let actual {
                    Text(L10n.format("实测 %@", "Actual %@", L10n.temperature(actual)))
                        .font(.system(size: DesignTokens.TypeSize.caption, weight: .medium))
                        .foregroundStyle(.secondary)
                }
            }

            HStack {
                if canAdjustTarget {
                Button {
                    onStep(-1)
                } label: {
                    Image(systemName: "minus.circle.fill")
                        .font(.system(size: DesignTokens.TypeSize.title))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text(L10n.tr("降低\(title)温度", "Lower \(title) temperature")))
                }

                Spacer()

                Text(L10n.temperature(target))
                    .font(.system(size: DesignTokens.TypeSize.body, weight: .bold, design: .rounded))
                    .monospacedDigit()

                Spacer()

                if canAdjustTarget {
                Button {
                    onStep(1)
                } label: {
                    Image(systemName: "plus.circle.fill")
                        .font(.system(size: DesignTokens.TypeSize.title))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text(L10n.tr("升高\(title)温度", "Raise \(title) temperature")))
                }
            }
        }
        .padding(8)
        .classicAdaptiveGlass(in: shape)
    }

    // MARK: - 6. Vacuum Controls

    private func vacuumDrawer(_ spec: VacuumSpec) -> some View {
        HStack(spacing: 8) {
            Button {
                store.performVacuumAction(device.id, action: .start)
            } label: {
                Label(L10n.tr("开始清扫", "Clean"), systemImage: "play.fill")
            }
            .buttonStyle(ClassicPillActionButtonStyle(isSelected: spec.status == "cleaning", tintColor: accent))

            Button {
                store.performVacuumAction(device.id, action: .pause)
            } label: {
                Label(L10n.tr("暂停", "Pause"), systemImage: "pause.fill")
            }
            .buttonStyle(ClassicPillActionButtonStyle(isSelected: spec.status == "paused", tintColor: accent))

            Button {
                store.performVacuumAction(device.id, action: .returnToBase)
            } label: {
                Label(L10n.tr("回充", "Dock"), systemImage: "bolt.house.fill")
            }
            .buttonStyle(ClassicPillActionButtonStyle(isSelected: spec.status == "returning", tintColor: accent))
        }
        .disabled(!device.isOnline)
    }

    // MARK: - 7. Xiaomi Smart Speaker Controls + XiaoAi Command Bar

    private func speakerDrawer(_ spec: SpeakerSpec) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            if let playback = spec.playback, playback.hasContent {
                MediaNowPlayingView(device: device, mediaEntityId: spec.mediaEntityId, playback: playback, placeholderSymbol: "hifispeaker.fill", store: store, accent: accent)
            }
            HStack(spacing: 6) {
                if spec.muteSwitchEntityId != nil {
                Button {
                    store.toggleSpeakerMute(device.id)
                } label: {
                    Image(systemName: spec.isMuted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                        .font(.system(size: DesignTokens.TypeSize.caption, weight: .semibold))
                        .foregroundStyle(spec.isMuted ? .red : statusColor)
                        .frame(width: 24, height: 22)
                        .classicAdaptiveGlass(in: Circle(), interactive: true)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text(spec.isMuted
                    ? L10n.tr("取消静音 \(device.name)", "Unmute \(device.name)")
                    : L10n.tr("静音 \(device.name)", "Mute \(device.name)")))
                .panelHelp(L10n.tr("切换麦克风/扬声器静音", "Toggle speaker mute"))
                }

                ClassicLiquidGlassSlider(
                    value: Binding(
                        get: { Double(spec.volumePercent) },
                        set: { store.setSpeakerVolume(device.id, percent: Int($0.rounded())) }
                    ),
                    in: 0...100,
                    step: 1,
                    iconName: "waveform",
                    iconColor: statusColor,
                    trackFill: accent.opacity(0.85),
                    formattedValue: "\(spec.volumePercent)%"
                )
            }

            if spec.playMusicButtonId != nil || spec.stopAlarmButtonId != nil {
                HStack(spacing: 6) {
                    if let musicBtn = spec.playMusicButtonId {
                        Button {
                            store.pressDeviceButton(musicBtn, label: L10n.tr("播放音乐", "Play Music"))
                        } label: {
                            Label(L10n.tr("放歌", "Music"), systemImage: "music.note")
                        }
                        .buttonStyle(ClassicPillActionButtonStyle(tintColor: accent))
                    }

                    if let stopAlarmBtn = spec.stopAlarmButtonId {
                        Button {
                            store.pressDeviceButton(stopAlarmBtn, label: L10n.tr("停止闹钟", "Stop Alarm"))
                        } label: {
                            Label(L10n.tr("停闹钟", "Stop Alarm"), systemImage: "bell.slash.fill")
                        }
                        .buttonStyle(ClassicPillActionButtonStyle(tintColor: accent))
                    }
                }
            }

            if spec.directiveNotifyEntityId != nil || spec.ttsNotifyEntityId != nil {
                HStack(spacing: 6) {
                    TextField(L10n.tr("输入小爱指令或播报文字…", "Enter XiaoAi command or TTS text…"), text: $speakerInputText)
                        .textFieldStyle(.plain)
                        .font(.system(size: DesignTokens.TypeSize.caption))
                        .padding(.horizontal, 9)
                        .padding(.vertical, 5.5)
                        .classicAdaptiveGlass(in: RoundedRectangle(cornerRadius: DesignTokens.Radius.inset, style: .continuous))
                        .onSubmit {
                            submitSpeakerInput(spec, asDirective: spec.directiveNotifyEntityId != nil)
                        }

                    if spec.ttsNotifyEntityId != nil {
                        Button(L10n.tr("播报", "Speak")) {
                            submitSpeakerInput(spec, asDirective: false)
                        }
                        .buttonStyle(ClassicPillActionButtonStyle(tintColor: accent))
                        .disabled(speakerInputText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }

                    if spec.directiveNotifyEntityId != nil {
                        Button(L10n.tr("执行", "Run")) {
                            submitSpeakerInput(spec, asDirective: true)
                        }
                        .buttonStyle(ClassicPillActionButtonStyle(isSelected: true, tintColor: accent))
                        .disabled(speakerInputText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                }
            }
        }
        .disabled(!device.isOnline)
    }

    private func submitSpeakerInput(_ spec: SpeakerSpec, asDirective: Bool) {
        if store.sendSpeakerText(device.id, text: speakerInputText, asDirective: asDirective) {
            speakerInputText = ""
        }
    }

    // MARK: - 8. TV / Monitor Controls

    private func tvDrawer(_ spec: TVSpec) -> some View {
        let showMute = spec.muteSwitchEntityId != nil
        let showVolume = spec.volumeWritable && spec.volumePresent
        return VStack(alignment: .leading, spacing: 8) {
            if TVDetailDrawer.hasContent(spec) {
                TVDetailDrawer(device: device, spec: spec, store: store, accent: accent)
            }

            if showMute || showVolume {
                HStack(spacing: 8) {
                    if showMute {
                        Button {
                            store.toggleTVMute(device.id)
                        } label: {
                            Image(systemName: spec.isMuted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                                .font(.system(size: DesignTokens.TypeSize.caption, weight: .semibold))
                        }
                        .buttonStyle(ClassicPillActionButtonStyle(isSelected: spec.isMuted, tintColor: accent))
                        .accessibilityLabel(Text(spec.isMuted
                            ? L10n.tr("取消静音 \(device.name)", "Unmute \(device.name)")
                            : L10n.tr("静音 \(device.name)", "Mute \(device.name)")))
                        .panelHelp(spec.isMuted ? L10n.tr("取消静音", "Unmute") : L10n.tr("静音", "Mute"))
                    }

                    if showVolume {
                        ClassicLiquidGlassSlider(
                            value: Binding(
                                get: { Double(spec.volumePercent) },
                                set: { store.setSpeakerVolume(device.id, percent: Int($0.rounded())) }
                            ),
                            in: 0...100,
                            step: 1,
                            iconName: "waveform",
                            iconColor: statusColor,
                            trackFill: accent.opacity(0.85),
                            formattedValue: "\(spec.volumePercent)%"
                        )
                    }
                }
            }

            if spec.powerWritable || !spec.availableSources.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        if spec.powerWritable {
                            Button {
                                _ = store.togglePrimary(device)
                                if device.isOnline { SoundFeedback.playSuccess() }
                            } label: {
                                Label(device.isActiveOn ? L10n.tr("关机待机", "Standby") : L10n.tr("唤醒开机", "Wake"), systemImage: "power")
                            }
                            .buttonStyle(ClassicPillActionButtonStyle(isSelected: device.isActiveOn, tintColor: accent))
                        }

                        ForEach(spec.availableSources, id: \.self) { src in
                            Button(src) {
                                store.selectTVSource(device.id, source: src)
                            }
                            .buttonStyle(ClassicPillActionButtonStyle(isSelected: spec.currentSource == src, tintColor: accent))
                        }
                    }
                    .padding(6)
                }
                .padding(-6)
            }
        }
    }
}
