import SwiftUI
import MijiaCore

// MARK: - Presentation & Validation Helpers

public enum LocalLightGroupPresentation {
    public struct RoomSection: Identifiable, Equatable, Sendable {
        public let id: String
        public let title: String
        public let devices: [SmartDevice]
        public init(id: String, title: String, devices: [SmartDevice]) {
            self.id = id; self.title = title; self.devices = devices
        }
    }

    public static func cardAccessibilitySummary(
        for device: SmartDevice,
        state: LocalLightGroupState?,
        readout: DeviceReadout
    ) -> String {
        switch readout {
        case .waiting: return L10n.format("%@，灯组，等待中", "%@, light group, waiting", device.name)
        case .possiblyStale: return L10n.format("%@，灯组，可能过期", "%@, light group, possibly stale", device.name)
        case .live: break
        }
        guard device.isOnline, state?.isAvailable != false else {
            return L10n.format("%@，灯组，全部离线，不可用", "%@, light group, all offline, unavailable", device.name)
        }
        return L10n.format("%@，灯组，%@", "%@, light group, %@", device.name, state?.subtitle ?? device.statusSubtitle)
    }

    public static func unavailableAccessibilityHint() -> String {
        L10n.tr("全部成员离线，当前不可用", "All members offline, currently unavailable")
    }

    public static func brightnessSliderAccessibilityLabel(groupName: String) -> String {
        L10n.format("%@亮度", "%@ brightness", groupName)
    }

    public static func colorTempSliderAccessibilityLabel(groupName: String) -> String {
        L10n.format("%@色温", "%@ color temperature", groupName)
    }

    public static func memberToggleAccessibilityLabel(name: String, isOnline: Bool, isOn: Bool) -> String {
        guard isOnline else { return L10n.format("%@，离线", "%@, offline", name) }
        return isOn ? L10n.format("%@，已开启", "%@, on", name) : L10n.format("%@，已关闭", "%@, off", name)
    }

    public static func membershipNote(missingCount: Int, ineligibleCount: Int) -> String? {
        var parts: [String] = []
        if missingCount == 1 {
            parts.append(L10n.tr("1 盏成员暂未同步", "1 member not currently synced"))
        } else if missingCount > 1 {
            parts.append(L10n.format("%@ 盏成员暂未同步", "%@ members not currently synced", "\(missingCount)"))
        }
        if ineligibleCount == 1 {
            parts.append(L10n.tr("1 个成员当前不可控（可能已撤销标灯）", "1 member currently ineligible (light mark may be revoked)"))
        } else if ineligibleCount > 1 {
            parts.append(L10n.format("%@ 个成员当前不可控（可能已撤销标灯）", "%@ members currently ineligible (light marks may be revoked)", "\(ineligibleCount)"))
        }
        return parts.isEmpty ? nil : parts.joined(separator: L10n.tr("；", "; "))
    }

    public static func validationMessage(for error: LocalLightGroupValidationError) -> String {
        switch error {
        case .emptyName: return L10n.tr("请输入灯组名称", "Enter a name for this light group")
        case .tooFewMembers(let min): return L10n.format("请至少选择 %@ 盏灯", "Select at least %@ lights", "\(min)")
        case .tooManyMembers(let max): return L10n.format("最多选择 %@ 盏灯", "Select at most %@ lights", "\(max)")
        case .ineligibleMember: return L10n.tr("包含不支持加入灯组的设备", "Includes a device that cannot join a light group")
        case .unknownMember: return L10n.tr("所选设备已不存在，请重新选择", "A selected device is no longer available; please reselect")
        case .groupNotFound: return L10n.tr("该灯组已被删除", "This light group no longer exists")
        }
    }

    /// Groups eligible lights by room while keeping the incoming panel room order.
    public static func groupedEligibleMembers(
        _ members: [SmartDevice],
        roomAliases: [String: String] = [:]
    ) -> [RoomSection] {
        var order: [String] = []
        var titles: [String: String] = [:]
        var buckets: [String: [SmartDevice]] = [:]
        for device in members {
            let key = device.roomId.isEmpty ? "__unassigned__" : device.roomId
            if buckets[key] == nil {
                order.append(key)
                let fallback = device.roomName.trimmingCharacters(in: .whitespacesAndNewlines)
                titles[key] = (!device.roomId.isEmpty ? RoomPrefs.alias(for: device.roomId, in: roomAliases) : nil)
                    ?? (fallback.isEmpty ? L10n.tr("未分配房间", "Unassigned") : L10n.displayRoomName(fallback))
            }
            buckets[key, default: []].append(device)
        }
        return order.compactMap { key in
            guard let list = buckets[key], !list.isEmpty else { return nil }
            return RoomSection(id: key, title: titles[key] ?? "", devices: list)
        }
    }

    public static func mergeVisibleDevices(groupCards: [SmartDevice], devices: [SmartDevice]) -> [SmartDevice] {
        guard !groupCards.isEmpty else { return devices }
        var seen = Set<String>()
        return (groupCards + devices).filter { seen.insert($0.id).inserted }
    }
}

// MARK: - Local Light Group Drawer

struct ClassicLocalLightGroupDrawer: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.effectiveReduceMotion) private var reduceMotion
    @AppStorage(DeviceAliasPrefs.aliasesKey) private var aliasesRaw: String = "{}"

    let group: LocalLightGroup
    let state: LocalLightGroupState
    let store: HomeStore
    let accent: Color
    let statusColor: Color

    private let memberColumns = [
        GridItem(.flexible(), spacing: ClassicDesign.Space.s),
        GridItem(.flexible(), spacing: ClassicDesign.Space.s),
    ]

    var body: some View {
        let aliases = DeviceAliasPrefs.map(aliasesRaw)
        VStack(alignment: .leading, spacing: ClassicDesign.Space.m) {
            if state.supportsBrightness {
                let brightnessVal = Double(state.brightnessPercent ?? (state.isOn ? 80 : 0))
                ClassicLiquidGlassSlider(
                    value: Binding(
                        get: { brightnessVal },
                        set: { _ = store.setLocalLightGroupBrightness(group.id, percent: Int($0.rounded())) }
                    ),
                    in: 0...100, step: 1, iconName: "sun.max.fill", iconColor: statusColor,
                    trackFill: DesignTokens.active.opacity(0.85), formattedValue: "\(Int(brightnessVal))%",
                    accessibilityLabel: LocalLightGroupPresentation.brightnessSliderAccessibilityLabel(groupName: group.name)
                )
                .disabled(!state.isAvailable)
            }

            if let range = state.colorTempRange {
                let fallbackKelvin = range.lowerBound + (range.upperBound / 2 - range.lowerBound / 2)
                let clampedKelvin = min(max(Double(state.colorTempKelvin ?? fallbackKelvin), Double(range.lowerBound)), Double(range.upperBound))
                ClassicLiquidGlassSlider(
                    value: Binding(
                        get: { clampedKelvin },
                        set: { _ = store.setLocalLightGroupColorTemp(group.id, kelvin: Int($0.rounded())) }
                    ),
                    in: Double(range.lowerBound)...Double(range.upperBound), step: 100,
                    iconName: "thermometer.sun.fill", iconColor: Color.orange,
                    trackFill: LinearGradient(
                        colors: [DesignTokens.Spectrum.warm.opacity(0.85), DesignTokens.Spectrum.neutral.opacity(0.80), DesignTokens.Spectrum.cool.opacity(0.88)],
                        startPoint: .leading, endPoint: .trailing
                    ),
                    isSpectrumTrack: true, formattedValue: "\(Int(clampedKelvin))K",
                    accessibilityLabel: LocalLightGroupPresentation.colorTempSliderAccessibilityLabel(groupName: group.name)
                )
                .disabled(!state.isAvailable || !state.isOn)
                .panelHelp(state.isOn
                    ? L10n.tr("调节组内已开启灯光的色温", "Adjust color temperature of lights currently on")
                    : L10n.tr("需先开启至少一盏灯才能调节色温", "Turn on at least one light to adjust color temperature"))
            }

            if !state.members.isEmpty {
                LazyVGrid(columns: memberColumns, spacing: ClassicDesign.Space.xs) {
                    ForEach(state.members) { member in
                        memberToggleChip(member, displayName: aliases[member.id] ?? member.name)
                    }
                }
            }

            if let note = LocalLightGroupPresentation.membershipNote(
                missingCount: state.missingMemberCount,
                ineligibleCount: state.ineligibleMemberIds.count
            ) {
                Text(note)
                    .font(.system(size: DesignTokens.TypeSize.footnote))
                    .foregroundStyle(ClassicDesign.secondaryInk)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack(spacing: ClassicDesign.Space.s) {
                Text(L10n.tr("隐藏成员", "Hide members"))
                    .font(.system(size: DesignTokens.TypeSize.caption, weight: .medium))
                    .foregroundStyle(ClassicDesign.secondaryInk)

                Toggle(
                    L10n.format("隐藏「%@」的成员灯", "Hide member lights of %@", group.name),
                    isOn: Binding(
                        get: { group.hideMembers },
                        set: { store.setLocalLightGroupHideMembers(group.id, hideMembers: $0) }
                    )
                )
                .toggleStyle(.glass)
                .glassLabelHidden()
                .panelHelp(L10n.tr(
                    "开启后，列表里只显示这张灯组卡；搜索、场景与全关仍覆盖全部成员",
                    "When on, member lights fold into this group card; search, scenes, and All Off still include them"
                ))

                Spacer(minLength: ClassicDesign.Space.s)

                Button {
                    LayoutUIState.shared.editingLocalLightGroup = .edit(group.id)
                } label: {
                    Label(L10n.tr("编辑", "Edit"), systemImage: "pencil")
                }
                .buttonStyle(ClassicPillActionButtonStyle())
                .accessibilityLabel(Text(L10n.format("编辑灯组「%@」", "Edit light group %@", group.name)))
                .panelHelp(L10n.tr("编辑灯组名称与成员", "Edit light group name and members"))
            }
        }
    }

    private func memberToggleChip(_ member: SmartDevice, displayName: String) -> some View {
        let isOn = member.isOnline && store.presentsAsActive(member)
        let capsule = Capsule(style: .continuous)
        return Button {
            withAnimation(AppleMotion.resolve(.snappy, reduceMotion: reduceMotion)) {
                _ = DeviceTileActionLayout.performPrimary(for: member, store: store)
            }
        } label: {
            HStack(spacing: ClassicDesign.Space.xs) {
                Image(systemName: member.isOnline ? member.sfSymbolName : "wifi.slash")
                    .font(.system(size: DesignTokens.TypeSize.footnote, weight: .semibold))
                    .foregroundStyle(isOn ? accent : ClassicDesign.secondaryInk)
                    .frame(width: 14, alignment: .center)
                Text(displayName)
                    .font(.system(size: DesignTokens.TypeSize.caption, weight: isOn ? .semibold : .regular))
                    .foregroundStyle(member.isOnline ? Color.primary : ClassicDesign.secondaryInk)
                    .lineLimit(1)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, ClassicDesign.Space.s)
            .padding(.vertical, ClassicDesign.Space.xs)
            .frame(maxWidth: .infinity, minHeight: ClassicDesign.iconButton, alignment: .leading)
            .background(capsule.fill(isOn ? accent.opacity(colorScheme == .dark ? 0.24 : 0.14) : ClassicDesign.controlFill(colorScheme)))
            .contentShape(capsule)
        }
        .buttonStyle(PressableCardButtonStyle())
        .disabled(!member.isOnline)
        .opacity(member.isOnline ? 1.0 : 0.58)
        .accessibilityLabel(Text(LocalLightGroupPresentation.memberToggleAccessibilityLabel(name: displayName, isOnline: member.isOnline, isOn: isOn)))
        .accessibilityAddTraits(isOn ? .isSelected : [])
        .accessibilityHint(Text(member.isOnline ? L10n.tr("切换成员灯开关", "Toggle member light power") : L10n.tr("成员当前离线", "Member is offline")))
        .panelHelp(member.isOnline ? L10n.format("点击单独开关「%@」", "Click to toggle %@", displayName) : L10n.format("「%@」当前离线", "%@ is offline", displayName))
    }
}

// MARK: - Local Light Group Editor Sheet

struct ClassicLocalLightGroupEditorSheet: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.effectiveReduceMotion) private var reduceMotion
    @AppStorage(DeviceAliasPrefs.aliasesKey) private var aliasesRaw: String = "{}"
    @AppStorage(RoomPrefs.aliasesKey) private var roomAliasesRaw: String = "{}"

    let store: HomeStore
    let target: LocalLightGroupEditorTarget
    let inPanel: Bool
    let onDismiss: () -> Void

    @State private var name: String
    @State private var selectedIds: [String]
    @State private var preservedMissingIds: [String]
    @State private var initialIneligibleCount: Int
    @State private var hideMembers: Bool
    @State private var validationError: LocalLightGroupValidationError?
    @State private var confirmingDelete = false
    @FocusState private var isNameFocused: Bool

    init(store: HomeStore, target: LocalLightGroupEditorTarget, inPanel: Bool, onDismiss: @escaping () -> Void) {
        self.store = store
        self.target = target
        self.inPanel = inPanel
        self.onDismiss = onDismiss
        if case .edit(let groupId) = target, let group = store.localLightGroup(id: groupId) {
            let state = store.localLightGroupState(for: group)
            _name = State(initialValue: group.name)
            _selectedIds = State(initialValue: state.members.map(\.id))
            _preservedMissingIds = State(initialValue: state.missingMemberIds)
            _initialIneligibleCount = State(initialValue: state.ineligibleMemberIds.count)
            _hideMembers = State(initialValue: group.hideMembers)
        } else {
            let preselected: [String] = if case .create(let id?) = target { [id] } else { [] }
            _name = State(initialValue: "")
            _selectedIds = State(initialValue: preselected)
            _preservedMissingIds = State(initialValue: [])
            _initialIneligibleCount = State(initialValue: 0)
            _hideMembers = State(initialValue: true)
        }
    }

    private var isEditingExisting: Bool {
        if case .edit = target { return true }
        return false
    }

    private var effectiveMemberIds: [String] { selectedIds + preservedMissingIds }

    var body: some View {
        let sections = LocalLightGroupPresentation.groupedEligibleMembers(
            store.eligibleLocalLightGroupMembers(),
            roomAliases: RoomPrefs.decodeAliases(roomAliasesRaw)
        )
        let aliases = DeviceAliasPrefs.map(aliasesRaw)

        VStack(alignment: .leading, spacing: ClassicDesign.Space.m) {
            HStack(spacing: ClassicDesign.Space.s) {
                Text(isEditingExisting ? L10n.tr("编辑灯组", "Edit Light Group") : L10n.tr("新建灯组", "New Light Group"))
                    .font(.system(size: DesignTokens.TypeSize.title, weight: .bold))
                Spacer()
                Text(L10n.format("已选 %@/%@", "%@/%@ selected", "\(effectiveMemberIds.count)", "\(LocalLightGroup.maxMembers)"))
                    .font(.system(size: DesignTokens.TypeSize.caption, weight: .medium))
                    .monospacedDigit()
                    .foregroundStyle(ClassicDesign.secondaryInk)
            }

            VStack(alignment: .leading, spacing: ClassicDesign.Space.xs) {
                Text(L10n.tr("灯组名称", "Group Name"))
                    .font(.system(size: DesignTokens.TypeSize.caption, weight: .semibold))
                    .foregroundStyle(ClassicDesign.secondaryInk)
                TextField(L10n.tr("例如：客厅射灯", "e.g. Living Room Lights"), text: $name)
                    .textFieldStyle(.plain)
                    .font(.system(size: DesignTokens.TypeSize.body))
                    .padding(.horizontal, ClassicDesign.Space.m)
                    .padding(.vertical, ClassicDesign.Space.s)
                    .background(RoundedRectangle(cornerRadius: ClassicDesign.Radius.small, style: .continuous).fill(ClassicDesign.controlFill(colorScheme)))
                    .focused($isNameFocused)
                    .onSubmit(save)
                    .accessibilityLabel(Text(L10n.tr("灯组名称", "Group Name")))
            }

            VStack(alignment: .leading, spacing: ClassicDesign.Space.s) {
                Text(L10n.format("选择成员灯（%@–%@ 盏）", "Select lights (%@–%@)", "\(LocalLightGroup.minMembers)", "\(LocalLightGroup.maxMembers)"))
                    .font(.system(size: DesignTokens.TypeSize.caption, weight: .semibold))
                    .foregroundStyle(ClassicDesign.secondaryInk)

                if sections.isEmpty {
                    Text(L10n.tr("暂无可加入灯组的灯光设备", "No eligible lights available"))
                        .font(.system(size: DesignTokens.TypeSize.caption))
                        .foregroundStyle(ClassicDesign.secondaryInk)
                        .padding(.vertical, ClassicDesign.Space.m)
                } else {
                    let memberList = VStack(alignment: .leading, spacing: ClassicDesign.Space.m) {
                        ForEach(sections) { section in
                            VStack(alignment: .leading, spacing: ClassicDesign.Space.xs) {
                                Text(section.title)
                                    .font(.system(size: DesignTokens.TypeSize.caption, weight: .semibold))
                                    .foregroundStyle(ClassicDesign.secondaryInk)
                                    .padding(.horizontal, ClassicDesign.Space.xs)
                                ForEach(section.devices) { device in
                                    memberCheckboxRow(device, displayName: aliases[device.id] ?? device.name)
                                }
                            }
                        }
                    }
                    ViewThatFits(in: .vertical) {
                        memberList
                        ScrollView(.vertical, showsIndicators: true) {
                            memberList
                        }
                        .frame(height: inPanel ? 200 : 280)
                    }
                }
            }

            if let note = LocalLightGroupPresentation.membershipNote(
                missingCount: preservedMissingIds.count,
                ineligibleCount: initialIneligibleCount
            ) {
                Text(note)
                    .font(.system(size: DesignTokens.TypeSize.footnote))
                    .foregroundStyle(ClassicDesign.secondaryInk)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack(spacing: ClassicDesign.Space.s) {
                Text(L10n.tr("在列表中隐藏成员灯", "Hide member lights in panel"))
                    .font(.system(size: DesignTokens.TypeSize.caption, weight: .medium))
                    .foregroundStyle(ClassicDesign.secondaryInk)
                Spacer(minLength: ClassicDesign.Space.s)
                Toggle(L10n.tr("在列表中隐藏成员灯", "Hide member lights in panel"), isOn: $hideMembers)
                    .toggleStyle(.glass)
                    .glassLabelHidden()
            }

            if let validationError {
                Text(LocalLightGroupPresentation.validationMessage(for: validationError))
                    .font(.system(size: DesignTokens.TypeSize.caption, weight: .medium))
                    .foregroundStyle(Color.red)
                    .fixedSize(horizontal: false, vertical: true)
            }

            footerActions
        }
        .padding(ClassicDesign.Space.l)
        .frame(width: inPanel ? 344 : 420)
        .background {
            if inPanel {
                RoundedRectangle(cornerRadius: ClassicDesign.Radius.card, style: .continuous)
                    .fill(.regularMaterial)
                    .shadow(color: .black.opacity(0.3), radius: 20, y: 8)
            }
        }
        .overlay {
            if inPanel {
                RoundedRectangle(cornerRadius: ClassicDesign.Radius.card, style: .continuous)
                    .stroke(ClassicDesign.hairline(colorScheme), lineWidth: 1)
            }
        }
        .onAppear {
            if inPanel { MenuBarPanelController.shared.activateForTextInputIfNeeded() }
            isNameFocused = true
        }
        .onChange(of: name) { _, _ in
            if validationError == .emptyName { validationError = nil }
        }
    }

    @ViewBuilder
    private var footerActions: some View {
        if confirmingDelete, case .edit(let groupId) = target {
            HStack(spacing: ClassicDesign.Space.s) {
                Text(L10n.tr("确定删除此灯组？", "Delete this light group?"))
                    .font(.system(size: DesignTokens.TypeSize.caption, weight: .semibold))
                    .foregroundStyle(Color.red)
                    .lineLimit(1)
                Spacer(minLength: ClassicDesign.Space.s)
                Button(L10n.tr("取消", "Cancel")) {
                    withAnimation(AppleMotion.resolve(.snappy, reduceMotion: reduceMotion)) { confirmingDelete = false }
                }
                .buttonStyle(ClassicPillActionButtonStyle())
                Button(L10n.tr("确认删除", "Delete")) {
                    store.deleteLocalLightGroup(groupId)
                    onDismiss()
                }
                .buttonStyle(ClassicPillActionButtonStyle(isSelected: true, tintColor: .red))
            }
        } else {
            HStack(spacing: ClassicDesign.Space.s) {
                if isEditingExisting {
                    Button(role: .destructive) {
                        withAnimation(AppleMotion.resolve(.snappy, reduceMotion: reduceMotion)) { confirmingDelete = true }
                    } label: {
                        Text(L10n.tr("删除灯组", "Delete Group"))
                            .font(.system(size: DesignTokens.TypeSize.caption, weight: .medium))
                            .foregroundStyle(Color.red)
                            .padding(.horizontal, ClassicDesign.Space.m)
                            .padding(.vertical, ClassicDesign.Space.xs)
                            .background(Capsule(style: .continuous).fill(ClassicDesign.controlFill(colorScheme)))
                            .contentShape(Capsule(style: .continuous))
                    }
                    .buttonStyle(.plain)
                }
                Spacer(minLength: ClassicDesign.Space.s)
                Button(L10n.tr("取消", "Cancel"), action: onDismiss)
                    .buttonStyle(ClassicPillActionButtonStyle())
                    .keyboardShortcut(.cancelAction)
                Button(L10n.tr("保存", "Save"), action: save)
                    .buttonStyle(ClassicPillActionButtonStyle(isSelected: true))
            }
        }
    }

    private func memberCheckboxRow(_ device: SmartDevice, displayName: String) -> some View {
        let isSelected = selectedIds.contains(device.id)
        let rowShape = RoundedRectangle(cornerRadius: ClassicDesign.Radius.small, style: .continuous)
        return Button { toggleMember(device.id) } label: {
            HStack(spacing: ClassicDesign.Space.s) {
                Image(systemName: isSelected ? "checkmark.square.fill" : "square")
                    .font(.system(size: DesignTokens.TypeSize.body, weight: .semibold))
                    .foregroundStyle(isSelected ? Color.accentColor : ClassicDesign.secondaryInk)
                Image(systemName: device.sfSymbolName)
                    .font(.system(size: DesignTokens.TypeSize.caption, weight: .semibold))
                    .foregroundStyle(isSelected ? DesignTokens.Orb.light : ClassicDesign.secondaryInk)
                    .frame(width: 16, alignment: .center)
                Text(displayName)
                    .font(.system(size: DesignTokens.TypeSize.body, weight: isSelected ? .semibold : .regular))
                    .foregroundStyle(Color.primary)
                    .lineLimit(1)
                Spacer(minLength: ClassicDesign.Space.xs)
                if !device.isOnline {
                    Text(L10n.tr("离线", "Offline"))
                        .font(.system(size: DesignTokens.TypeSize.footnote))
                        .foregroundStyle(ClassicDesign.secondaryInk)
                }
            }
            .padding(.horizontal, ClassicDesign.Space.s)
            .padding(.vertical, ClassicDesign.Space.xs)
            .frame(maxWidth: .infinity, minHeight: DesignTokens.minHitTarget, alignment: .leading)
            .background { if isSelected { rowShape.fill(Color.accentColor.opacity(colorScheme == .dark ? 0.16 : 0.10)) } }
            .contentShape(rowShape)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(isSelected
            ? L10n.format("%@，已选中", "%@, selected", displayName)
            : L10n.format("%@，未选中", "%@, not selected", displayName)))
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private func toggleMember(_ id: String) {
        if let idx = selectedIds.firstIndex(of: id) {
            selectedIds.remove(at: idx)
            validationError = nil
            return
        }
        if effectiveMemberIds.count >= LocalLightGroup.maxMembers {
            validationError = .tooManyMembers(max: LocalLightGroup.maxMembers)
            return
        }
        selectedIds.append(id)
        validationError = nil
    }

    private func save() {
        let result: Result<LocalLightGroup, LocalLightGroupValidationError> = switch target {
        case .create:
            store.createLocalLightGroup(name: name, memberIds: effectiveMemberIds, hideMembers: hideMembers)
        case .edit(let groupId):
            store.updateLocalLightGroup(id: groupId, name: name, memberIds: effectiveMemberIds, hideMembers: hideMembers)
        }
        switch result {
        case .success:
            validationError = nil
            onDismiss()
        case .failure(let error):
            validationError = error
        }
    }
}
