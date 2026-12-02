import SwiftUI
import AppKit
import MijiaCore

extension ClassicControlCenterPanel {
    // MARK: - Mi Session Expiry (#181)

    var miSessionExpiryBanner: some View {
        let expired = store.miSessionShowsExpired
        let dateText = store.miSessionExpiringSoonDate?
            .formatted(date: .abbreviated, time: .omitted) ?? ""
        return HStack(spacing: 8) {
            Image(systemName: expired ? "exclamationmark.triangle.fill" : "clock")
                .font(.system(size: DesignTokens.TypeSize.caption, weight: .semibold))
                .foregroundStyle(expired ? Color.orange : Color.secondary)

            VStack(alignment: .leading, spacing: 1) {
                Text(expired
                    ? L10n.tr("米家登录已过期", "Xiaomi Home session expired")
                    : L10n.tr("米家登录将在 \(dateText) 到期", "Xiaomi Home sign-in expires \(dateText)"))
                    .font(.system(size: DesignTokens.TypeSize.body, weight: .semibold))
                Text(expired
                    ? L10n.tr("设备控制已暂停，扫码后恢复", "Device controls are paused; scan to restore them")
                    : L10n.tr("提前扫码可以避免控制中断", "Scan now to avoid an interruption"))
                    .font(.system(size: DesignTokens.TypeSize.caption))
                    .foregroundStyle(.secondary)
            }

            Spacer(minLength: 4)

            Button(expired
                ? L10n.tr("扫码重新登录", "Scan to sign in")
                : L10n.tr("现在重新扫码", "Re-scan now")) {
                withAnimation(AppleMotion.resolve(.snappy, reduceMotion: reduceMotion)) { store.presentMiReauth() }
            }
            .buttonStyle(ClassicPillActionButtonStyle(isSelected: true, tintColor: .accentColor))
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    var miReauthOverlay: some View {
        promptBackdrop(onDismiss: {
            withAnimation(AppleMotion.resolve(.snappy, reduceMotion: reduceMotion)) { store.dismissMiReauth() }
        }) {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    Image(systemName: "qrcode")
                        .font(.system(size: DesignTokens.TypeSize.body, weight: .semibold))
                        .foregroundStyle(.orange)
                    Text(store.miSessionShowsExpired
                        ? L10n.tr("米家登录已过期", "Xiaomi Home session expired")
                        : L10n.tr("扫码登录米家账号", "Sign in to Xiaomi Home"))
                        .font(.system(size: DesignTokens.TypeSize.body, weight: .semibold))
                    Spacer()
                    Button {
                        withAnimation(AppleMotion.resolve(.snappy, reduceMotion: reduceMotion)) { store.dismissMiReauth() }
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: DesignTokens.TypeSize.caption, weight: .semibold))
                            .foregroundStyle(.secondary)
                            .frame(width: DesignTokens.minHitTarget, height: DesignTokens.minHitTarget)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(Text(L10n.tr("关闭", "Close")))
                    .panelHelp(L10n.tr("关闭", "Close"))
                }

                MiAccountSection(store: store, autoStartsQRLogin: true, showsRegionPicker: false)
            }
            .padding(14)
            .frame(maxWidth: 332)
            .classicAdaptiveGlass(in: RoundedRectangle(cornerRadius: DesignTokens.Radius.card, style: .continuous))
            .shadow(color: .black.opacity(0.20), radius: 14, y: 5)
            .padding(16)
        }
    }

    // MARK: - 1. Hero Header & Live Environment Chips

    var topHeroHeader: some View {
        VStack(alignment: .leading, spacing: ClassicDesign.Space.s) {
            HStack(alignment: .center, spacing: ClassicDesign.Space.s) {
                VStack(alignment: .leading, spacing: 0) {
                    HStack(spacing: ClassicDesign.Space.s) {
                        homeTitle

                        if store.homeBackend == .demo {
                            Button {
                                withAnimation(AppleMotion.resolve(.snappy, reduceMotion: reduceMotion)) {
                                    _ = store.leaveDemo()
                                }
                            } label: {
                                HStack(spacing: 2) {
                                    Text(L10n.tr("演示预览", "Demo"))
                                    Image(systemName: "chevron.right")
                                        .font(.system(size: 9, weight: .semibold))
                                }
                                .font(.system(size: DesignTokens.TypeSize.footnote, weight: .semibold))
                                .foregroundStyle(ClassicDesign.secondaryInk)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(Text(L10n.tr("演示预览，点击连接真实家庭", "Demo mode, click to connect a real home")))
                            .panelHelp(L10n.tr(
                                "正在使用内置虚拟设备，完全离线，不联网。点击可打开连接向导，切换为真实家庭。",
                                "Using built-in virtual devices, fully offline. Click to open the setup guide and connect a real home."
                            ))
                        }
                    }

                    statusSubtitle
                }

                Spacer(minLength: ClassicDesign.Space.s)

                if isEditing {
                    if isRoomOrdering {
                        cancelRoomOrderButton
                            .transition(.scale(scale: 0.8).combined(with: .opacity))
                    }
                    doneEditingButton
                        .transition(.scale(scale: 0.8).combined(with: .opacity))
                } else {
                    editLayoutButton
                }
                if !isEditing, !store.allOffTargets.isEmpty {
                    // The label says what will be switched off (#23); a hold confirms.
                    let copy = store.allOffHeaderCopy(scopeName: allOffScopeDisplayName)
                    VStack(alignment: .trailing, spacing: 2) {
                        ClassicHoldToConfirmButton(
                            title: copy.title,
                            count: store.allOffTargets.count,
                            helpText: copy.tooltip,
                            onConfirm: {
                                withAnimation(AppleMotion.resolve(.snappy, reduceMotion: reduceMotion)) { _ = store.turnAllOff() }
                                SoundFeedback.playSuccess()
                            },
                            onTap: {
                                store.showToast(L10n.tr(
                                    "按住确认全关",
                                    "Hold to confirm All Off"
                                ))
                            }
                        )
                        if let helper = copy.helper {
                            Text(helper)
                                .font(.system(size: DesignTokens.TypeSize.footnote))
                                .foregroundStyle(ClassicDesign.secondaryInk)
                                .lineLimit(1)
                        }
                    }
                    .transition(.scale(scale: 0.8).combined(with: .opacity))
                }
            }
        }
    }

    /// The visible way into layout editing (drag to reorder, rename, new light group). The card
    /// context menu and the long press reach the same mode.
    @ViewBuilder
    var editLayoutButton: some View {
        if !store.devices.isEmpty, !search.isSearching {
            Button {
                withAnimation(AppleMotion.resolve(.snappy, reduceMotion: reduceMotion)) {
                    store.expandedDeviceId = nil
                    layoutUI.beginDeviceLayoutEditing()
                }
            } label: {
                classicToolbarGlyph("rectangle.3.group", isOn: false)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text(L10n.tr("编辑布局", "Edit Layout")))
            .accessibilityHint(Text(L10n.tr("拖动排序、改名或新建灯组", "Reorder, rename, or create a light group")))
            .panelHelp(L10n.tr("编辑布局：拖动排序、改名、新建灯组", "Edit layout: reorder, rename, create a light group"))
            .transition(.opacity)
        }
    }

    /// Dashboard title; with several Mi Homes it becomes a menu that switches between them. Several
    /// signed-in accounts list their homes under the account that owns them.
    @ViewBuilder
    var homeTitle: some View {
        if store.homes.count > 1 {
            Menu {
                Button {
                    store.selectMiHome(nil)
                } label: {
                    Label(L10n.tr("全部家庭", "All Homes"), systemImage: store.selectedMiHomeId == nil ? "checkmark" : "")
                }
                Divider()
                if store.miAccounts.count > 1 {
                    ForEach(store.miAccounts) { account in
                        let accountHomes = store.homes.filter { $0.accountId == account.id }
                        if !accountHomes.isEmpty {
                            Section {
                                ForEach(accountHomes) { home in
                                    homeMenuButton(home)
                                }
                            } header: {
                                Text(account.displayName)
                            }
                        }
                    }
                } else {
                    ForEach(store.homes) { home in
                        homeMenuButton(home)
                    }
                }
            } label: {
                HStack(spacing: 4) {
                    Text(selectedHomeTitle)
                        .font(.system(size: DesignTokens.TypeSize.title, weight: .bold))
                        .tracking(-0.2)
                    Image(systemName: "chevron.down")
                        .font(.system(size: DesignTokens.TypeSize.caption, weight: .bold))
                        .foregroundStyle(.secondary)
                }
                .contentShape(Rectangle())
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .panelHelp(L10n.tr("切换家庭", "Switch home"))
        } else {
            Text(store.homeName)
                .font(.system(size: DesignTokens.TypeSize.title, weight: .bold))
                .tracking(-0.2)
        }
    }

    func homeMenuButton(_ home: HomeOption) -> some View {
        Button {
            store.selectMiHome(home.id)
        } label: {
            Label(
                "\(home.name)  \(home.deviceCount)",
                systemImage: store.selectedMiHomeId == home.id ? "checkmark" : ""
            )
        }
    }

    var selectedHomeTitle: String {
        if let id = store.selectedMiHomeId, let home = store.homes.first(where: { $0.id == id }) {
            return home.name
        }
        return store.homeName
    }

    func handleEnvironmentChipTap(_ env: EnvironmentReading) {
        withAnimation(AppleMotion.resolve(.snappy, reduceMotion: reduceMotion)) {
            if search.isSearching {
                search.clear()
            }
            if store.hiddenDeviceIds.contains(env.id) {
                store.unhideDevice(env.id)
            }
            if !store.filteredDevices.contains(where: { $0.id == env.id }) {
                store.selectRoom(nil)
            }
            for section in pageSections where section.devices.contains(where: { $0.id == env.id }) {
                let key = collapseKey(section)
                var set = collapsedGroups
                if set.contains(key) {
                    set.remove(key)
                    collapsedRaw = DeviceAliasPrefs.encode(set)
                }
            }
            revealClassicDeviceIfNeeded(env.id)
            store.toggleExpanded(env.id)
            if store.expandedDeviceId == env.id || store.visibleDevices.contains(where: { $0.id == env.id }) {
                pendingScrollToDeviceId = env.id
            }
        }
    }

    /// Edit hints replace the live status while a drag mode is open.
    private var editingHint: String? {
        if isRoomOrdering {
            // Short on purpose: the long explanation lives under the list title, and a sentence
            // this wide used to be clipped inside the 166 pt status column (§5.9).
            return layoutUI.orderTarget == .kinds
                ? L10n.tr("调整类型顺序", "Reorder kinds")
                : L10n.tr("调整房间顺序", "Reorder rooms")
        }
        if isEditingLayout {
            return L10n.tr("拖动卡片调整顺序，右键卡片可改大小", "Drag to reorder, right-click a card to resize")
        }
        return nil
    }

    /// One line under the home title. The reading is the menu-bar title's primary sensor; tapping it
    /// locates that sensor's card, which is the only way back to the chart the old strip opened.
    /// The header row is narrow, so the reading sheds detail, then drops out, before the count truncates.
    var statusSubtitle: some View {
        Group {
            if let hint = editingHint {
                Text(hint)
            } else {
                let line = PanelStatusLine.make(
                    activeDeviceCount: store.activeDeviceCount,
                    reading: store.preferredEnvironmentReading,
                    valuesAreStale: store.deviceValuesAreStale
                )
                ViewThatFits(in: .horizontal) {
                    ForEach(0..<line.candidateCount, id: \.self) { index in
                        statusLineContent(line, candidate: index)
                    }
                    activeSummaryFilterButton(line.summary)
                }
            }
        }
        .font(.system(size: DesignTokens.TypeSize.caption))
        .foregroundStyle(ClassicDesign.secondaryInk)
        .monospacedDigit()
        .lineLimit(1)
    }

    @ViewBuilder
    private func statusLineContent(_ line: PanelStatusLine, candidate: Int) -> some View {
        HStack(spacing: 0) {
            activeSummaryFilterButton(line.summary)
            switch line.trailing {
            case .stale:
                Text(" · " + L10n.tr("可能过期", "Possibly stale"))
            case .sensor(let candidates):
                Text(" · ")
                Button {
                    if let reading = store.preferredEnvironmentReading {
                        handleEnvironmentChipTap(reading)
                    }
                } label: {
                    Text(candidates[candidate]).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .panelHelp(L10n.tr("点击定位并展开温湿度折线", "Click to locate and expand sensor chart"))
            case nil:
                EmptyView()
            }
        }
    }

    private func activeSummaryFilterButton(_ summary: String) -> some View {
        ClassicActiveSummaryFilterButton(
            summary: summary,
            isSelected: store.listCut == .active
        ) {
            withAnimation(AppleMotion.resolve(.snappy, reduceMotion: reduceMotion)) {
                if search.isSearching {
                    search.clear()
                }
                store.toggleActiveFilter()
            }
        }
    }

    // MARK: - 1B. Quick Actions & HA Scenes Strip

    /// Scene strip: equal-width glass pills, four across when there are four or fewer.
    var quickActionsAndScenesBar: some View {
        let itemCount = QuickAction.allCases.count + store.scenes.count
        return Group {
            if itemCount <= 4 {
                scenePillRow(expand: true)
            } else {
                ScrollView(.horizontal, showsIndicators: false) {
                    scenePillRow(expand: false)
                        .horizontalWheelScroll()
                }
            }
        }
    }

    func scenePillRow(expand: Bool) -> some View {
        HStack(spacing: 6) {
            ForEach(QuickAction.allCases) { action in
                Button {
                    withAnimation(AppleMotion.resolve(.snappy, reduceMotion: reduceMotion)) {
                        _ = store.executeQuickAction(action)
                    }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: action.sfSymbolName)
                            .font(.system(size: DesignTokens.TypeSize.caption, weight: .semibold))
                            .foregroundStyle(ScenePalette.tint(for: action.visualCategory))
                        Text(action.title)
                            .font(.system(size: DesignTokens.TypeSize.caption, weight: .medium))
                            .lineLimit(1)
                    }
                    .frame(maxWidth: .infinity)
                }
                .buttonStyle(ClassicPillActionButtonStyle())
                .frame(maxWidth: expand ? .infinity : nil)
            }

            ForEach(store.scenes) { scene in
                Button {
                    withAnimation(AppleMotion.resolve(.snappy, reduceMotion: reduceMotion)) {
                        _ = store.triggerScene(scene)
                    }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: scene.iconName)
                            .font(.system(size: DesignTokens.TypeSize.caption, weight: .semibold))
                            .foregroundStyle(ScenePalette.tint(for: scene.visualCategory))
                        Text(scene.name)
                            .font(.system(size: DesignTokens.TypeSize.caption, weight: .medium))
                            .lineLimit(1)
                    }
                    .frame(maxWidth: .infinity)
                }
                .buttonStyle(ClassicPillActionButtonStyle())
                .frame(maxWidth: expand ? .infinity : nil)
            }
        }
    }

    // MARK: - 2. Room Filter Strip & Grid Toggle

    /// Only real rooms live in the scrolling part; `全部` is pinned by `roomFilterBar` (§5.1).
    var roomPillsRow: some View {
        HStack(spacing: 0) {
            Color.clear.frame(width: 0, height: 1).id("roomsStart")
            ForEach(displayRooms) { room in
                roomPill(title: roomDisplayTitle(room), roomId: room.id)
                    .id(room.id)
            }
        }
        .animation(AppleMotion.resolve(.snappy, reduceMotion: reduceMotion), value: displayRooms.map(\.id))
    }

    func scrollRoomStrip(using proxy: ScrollViewProxy, roomId: String?, animated: Bool) {
        let target = roomId ?? "roomsStart"
        let anchor: UnitPoint = roomId == nil ? .leading : .center
        if animated && !reduceMotion {
            withAnimation(AppleMotion.resolve(.surface, reduceMotion: reduceMotion)) {
                proxy.scrollTo(target, anchor: anchor)
            }
        } else {
            proxy.scrollTo(target, anchor: anchor)
        }
    }

    func scrollKindStrip(using proxy: ScrollViewProxy, tag: DeviceKindTag) {
        if reduceMotion {
            proxy.scrollTo(tag, anchor: .center)
        } else {
            withAnimation(AppleMotion.resolve(.surface, reduceMotion: reduceMotion)) {
                proxy.scrollTo(tag, anchor: .center)
            }
        }
    }

    var kindFilterBar: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 0) {
                    ForEach(displayKinds, id: \.self) { tag in
                        kindPill(tag)
                            .id(tag)
                    }
                }
                .horizontalWheelScroll()
            }
            .defaultScrollAnchor(.leading)
            .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
            .onChange(of: store.listCut) { _, cut in
                guard case .kind(let tag) = cut else { return }
                scrollKindStrip(using: proxy, tag: tag)
            }
            .onChange(of: kindScrollTrigger) { _, _ in
                guard case .kind(let tag) = store.listCut else { return }
                scrollKindStrip(using: proxy, tag: tag)
            }
            .mask(
                LinearGradient(
                    stops: [
                        .init(color: .black.opacity(0.0), location: 0.0),
                        .init(color: .black, location: 0.035),
                        .init(color: .black, location: 0.86),
                        .init(color: .black.opacity(0.0), location: 1.0)
                    ],
                    startPoint: .leading, endPoint: .trailing
                )
            )
        }
    }

    @ViewBuilder
    func kindPill(_ tag: DeviceKindTag) -> some View {
        if let hint = tag.chipHint {
            kindPillButton(tag).panelHelp(hint)
        } else {
            kindPillButton(tag)
        }
    }

    @ViewBuilder
    func kindPillButton(_ tag: DeviceKindTag) -> some View {
        let isSelected = store.listCut == .kind(tag)
        // While the order list is open the chip row is a live preview, like the room strip.
        if isRoomOrdering {
            kindPillLabel(tag, isSelected: isSelected)
                .accessibilityLabel(Text(tag.chipTitle))
                .accessibilityHint(Text(L10n.tr("排序预览，不可点选", "Order preview; not selectable")))
        } else {
            Button {
                withAnimation(AppleMotion.resolve(.snappy, reduceMotion: reduceMotion)) {
                    if store.listCut == .kind(tag) {
                        kindScrollTrigger &+= 1
                    } else {
                        store.selectKind(tag)
                    }
                }
            } label: {
                kindPillLabel(tag, isSelected: isSelected)
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(isSelected ? .isSelected : [])
            .contextMenu {
                Button {
                    moveKind(tag, by: -1)
                } label: {
                    Label(L10n.tr("左移", "Move Left"), systemImage: "arrow.left")
                }
                .disabled(displayKinds.first == tag)
                Button {
                    moveKind(tag, by: 1)
                } label: {
                    Label(L10n.tr("右移", "Move Right"), systemImage: "arrow.right")
                }
                .disabled(displayKinds.last == tag)
                Divider()
                Button {
                    beginRoomOrder(target: .kinds)
                } label: {
                    Label(L10n.tr("排序类型…", "Reorder Kinds…"), systemImage: "arrow.up.arrow.down")
                }
            }
            .accessibilityActions {
                Button(L10n.tr("左移", "Move Left")) { moveKind(tag, by: -1) }
                    .disabled(displayKinds.first == tag)
                Button(L10n.tr("右移", "Move Right")) { moveKind(tag, by: 1) }
                    .disabled(displayKinds.last == tag)
                Button(L10n.tr("排序类型", "Reorder Kinds…")) { beginRoomOrder(target: .kinds) }
            }
        }
    }

    func kindPillLabel(_ tag: DeviceKindTag, isSelected: Bool) -> some View {
        Text(tag.chipTitle)
            .font(.system(size: DesignTokens.TypeSize.caption, weight: isSelected ? .semibold : .regular))
            .foregroundStyle(isSelected ? Color.primary : ClassicDesign.secondaryInk)
            .padding(.horizontal, ClassicDesign.Space.m)
            .padding(.vertical, ClassicDesign.Space.xs)
            .frame(minHeight: ClassicDesign.iconButton)
            .background {
                if isSelected {
                    Capsule(style: .continuous)
                        .fill(ClassicDesign.selectedFill(effectiveScheme))
                        .matchedGeometryEffect(id: "kindLens", in: filterLens)
                }
            }
            .contentShape(Capsule(style: .continuous))
            .animation(AppleMotion.resolve(.snappy, reduceMotion: reduceMotion), value: isSelected)
    }

    /// `[全部] [rooms…scroll…]` inside one capsule track, with the sort and view controls beside it.
    /// 全部 sits outside the scroll view so the most-used filter can never be scrolled out of view
    /// while a room is selected (§2.2 audit item 5).
    var roomFilterBar: some View {
        HStack(spacing: ClassicDesign.Space.xs) {
            ScrollViewReader { proxy in
                HStack(spacing: 0) {
                    roomPill(title: L10n.tr("全部", "All"), roomId: nil)

                    ScrollView(.horizontal, showsIndicators: false) {
                        roomPillsRow
                            .horizontalWheelScroll()
                    }
                    .defaultScrollAnchor(.leading)
                    .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
                    // The menu-bar window restores a stale horizontal offset on reopen; snap back to
                    // the start (or the selected room) so the first pill is not half scrolled out.
                    .onChange(of: isPresented) { _, shown in
                        guard shown else { return }
                        scrollRoomStrip(using: proxy, roomId: store.selectedRoomId, animated: false)
                    }
                    .onAppear {
                        scrollRoomStrip(using: proxy, roomId: store.selectedRoomId, animated: false)
                    }
                    .onChange(of: store.selectedRoomId) { _, id in
                        scrollRoomStrip(using: proxy, roomId: id, animated: true)
                    }
                    .onChange(of: roomScrollTrigger) { _, _ in
                        scrollRoomStrip(using: proxy, roomId: store.selectedRoomId, animated: true)
                    }
                    // Fade only the trailing edge: 全部 is pinned right beside this edge, so a fade
                    // there would read as a seam between the fixed pill and the scrolling rooms.
                    .mask(
                        LinearGradient(
                            stops: [
                                .init(color: .black, location: 0.0),
                                .init(color: .black, location: 0.88),
                                .init(color: .black.opacity(0.0), location: 1.0)
                            ],
                            startPoint: .leading, endPoint: .trailing
                        )
                    )
                }
            }

            sortRoomsButton
            kindFilterMenu
            gridToggleButtons
        }
    }

    /// The visible way to filter by device kind. Re-tapping the selected 全部 pill still reveals
    /// the chip row; this menu offers the same kinds without knowing that gesture.
    @ViewBuilder
    var kindFilterMenu: some View {
        if displayKinds.count >= 2, !isEditingLayout, !isRoomOrdering {
            let selectedKind: DeviceKindTag? = {
                if case .kind(let tag) = store.listCut { return tag }
                return nil
            }()
            Menu {
                Button {
                    withAnimation(AppleMotion.resolve(.snappy, reduceMotion: reduceMotion)) {
                        _ = store.selectRoom(nil)
                        kindChipsRevealed = false
                    }
                } label: {
                    Label(L10n.tr("全部类型", "All Kinds"), systemImage: selectedKind == nil ? "checkmark" : "")
                }
                Divider()
                ForEach(displayKinds, id: \.self) { tag in
                    Button {
                        withAnimation(AppleMotion.resolve(.snappy, reduceMotion: reduceMotion)) {
                            if selectedKind != tag { store.selectKind(tag) }
                        }
                    } label: {
                        Label(tag.chipTitle, systemImage: selectedKind == tag ? "checkmark" : "")
                    }
                }
            } label: {
                classicToolbarGlyph("line.3.horizontal.decrease.circle", isOn: selectedKind != nil)
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .accessibilityLabel(Text(L10n.tr("按类型筛选", "Filter by kind")))
            .accessibilityAddTraits(selectedKind != nil ? .isSelected : [])
            .panelHelp(selectedKind.map { L10n.tr("按类型筛选：\($0.chipTitle)", "Filter by kind: \($0.chipTitle)") }
                ?? L10n.tr("按类型筛选", "Filter by kind"))
        }
    }

    /// The one discoverable entry to reordering (#146): a permanent 26×24 pt button instead of the
    /// 450 ms long press, which no pointer-less path could reach. Hidden with 0 or 1 rooms, where
    /// there is nothing to order.
    @ViewBuilder
    var sortRoomsButton: some View {
        // Device-layout editing has its own Done; entering a second mode from inside it is not part
        // of the state machine (§5.2), so the entry is closed there.
        if canReorderRooms || canReorderKinds, !isEditingLayout {
            Button {
                if isRoomOrdering {
                    finishRoomOrder(.commit)
                } else {
                    beginRoomOrder()
                }
            } label: {
                classicToolbarGlyph("arrow.up.arrow.down", isOn: isRoomOrdering)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text(L10n.tr("排序", "Reorder")))
            .accessibilityAddTraits(isRoomOrdering ? .isSelected : [])
            .accessibilityHint(Text(L10n.tr("调整房间和设备类型的显示顺序", "Set the order of rooms and device kinds")))
            .panelHelp(isRoomOrdering
                ? L10n.tr("完成排序并返回设备", "Finish reordering and go back")
                : L10n.tr("排序：调整房间和设备类型的显示顺序", "Reorder: set the order of rooms and device kinds"))
        }
    }

    var gridToggleButtons: some View {
        HStack(spacing: 0) {
            toggleChip(
                isOn: store.isCompactGridMode,
                onSymbol: "rectangle.grid.2x2.fill",
                offSymbol: "rectangle.grid.1x2.fill",
                onLabel: L10n.tr("双列分体磁贴", "Two-column split tiles"),
                help: store.isCompactGridMode
                    ? L10n.tr("当前：双列分体磁贴（点击切换单列）", "2-column split tiles (click for single column)")
                    : L10n.tr("点击切换双列分体磁贴视图", "Switch to 2-column split tiles")
            ) {
                store.isCompactGridMode.toggle()
            }

            toggleChip(
                isOn: store.hideOfflineDevices,
                // A neutral filter glyph: a struck-out Wi-Fi at rest read as "the network is down".
                onSymbol: "eye.slash",
                offSymbol: "eye",
                onLabel: L10n.tr("隐藏离线设备", "Hide offline devices"),
                help: store.hideOfflineDevices
                    ? L10n.tr("已隐藏离线设备（点击显示全部）", "Offline devices hidden (click to show all)")
                    : L10n.tr("隐藏离线设备：只显示在线设备", "Hide offline devices: show online devices only")
            ) {
                store.hideOfflineDevices.toggle()
            }
        }
    }

    func toggleChip(
        isOn: Bool,
        onSymbol: String,
        offSymbol: String,
        onLabel: String,
        help: String,
        action: @escaping () -> Void
    ) -> some View {
        Button {
            withAnimation(AppleMotion.resolve(.snappy, reduceMotion: reduceMotion)) { action() }
        } label: {
            classicToolbarGlyph(isOn ? onSymbol : offSymbol, isOn: isOn)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(onLabel))
        .accessibilityAddTraits(isOn ? AccessibilityTraits.isSelected : [])
        .panelHelp(help)
    }

    /// A borderless 28 pt toolbar glyph (DESIGN.md §4): neutral at rest, accent ink on a 12 % accent
    /// well while its mode is on.
    func classicToolbarGlyph(_ symbol: String, isOn: Bool) -> some View {
        Image(systemName: symbol)
            .font(.system(size: DesignTokens.TypeSize.caption, weight: .semibold))
            .foregroundStyle(isOn ? Color.accentColor : ClassicDesign.secondaryInk)
            .frame(width: ClassicDesign.iconButton, height: ClassicDesign.iconButton)
            .background {
                if isOn {
                    Circle().fill(Color.accentColor.opacity(0.12))
                }
            }
            .contentShape(Circle())
    }

    func selectRoom(_ roomId: String?, animation: Animation?) {
        withAnimation(animation) {
            if !store.selectRoom(roomId) { roomScrollTrigger &+= 1 }
        }
    }

    @ViewBuilder
    func roomPill(title: String, roomId: String?) -> some View {
        let isSelected = roomId == nil
            ? store.listCut == .all
            : store.selectedRoomId == roomId
        // While the order list is open the strip is a live preview: pills neither select nor drag.
        let isPreview = isRoomOrdering
        let content = Text(title)
            .font(.system(size: DesignTokens.TypeSize.caption, weight: isSelected ? .semibold : .regular))
            .foregroundStyle(isSelected ? Color.primary : ClassicDesign.secondaryInk)
            .lineLimit(1)
            .padding(.horizontal, ClassicDesign.Space.m)
            .padding(.vertical, ClassicDesign.Space.xs)
            .frame(minHeight: ClassicDesign.iconButton)
            .background {
                if isSelected {
                    Capsule(style: .continuous)
                        .fill(ClassicDesign.selectedFill(effectiveScheme))
                }
            }
            .contentShape(Capsule(style: .continuous))

        Group {
            // 只有预览态下胶囊不可点；浏览态连「全部」也必须能点，否则选中房间后无法点回全屋视图。
            if isPreview {
                content
            } else {
                Button {
                    selectRoom(roomId, animation: AppleMotion.resolve(.snappy, reduceMotion: reduceMotion))
                } label: {
                    content
                }
                .buttonStyle(.plain)
            }
        }
        .animation(AppleMotion.resolve(.snappy, reduceMotion: reduceMotion), value: isSelected)
        .contextMenu {
            if let roomId, !isPreview {
                Button {
                    layoutUI.renamingRoomId = roomId
                } label: {
                    Label(L10n.tr("重命名房间…", "Rename Room…"), systemImage: "pencil")
                }
                Button {
                    moveRoom(roomId, by: -1)
                } label: {
                    Label(L10n.tr("左移", "Move Left"), systemImage: "arrow.left")
                }
                .disabled(displayRooms.first?.id == roomId)
                Button {
                    moveRoom(roomId, by: 1)
                } label: {
                    Label(L10n.tr("右移", "Move Right"), systemImage: "arrow.right")
                }
                .disabled(displayRooms.last?.id == roomId)
                Divider()
                // One-step nudge stays on the strip; whole-list ordering opens the list view.
                Button {
                    beginRoomOrder()
                } label: {
                    Label(L10n.tr("排序房间…", "Reorder Rooms…"), systemImage: "arrow.up.arrow.down")
                }
            }
        }
        .accessibilityLabel(Text(title))
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .accessibilityHint(Text(isPreview
            ? L10n.tr("排序预览，不可点选", "Order preview; not selectable")
            : L10n.tr("切换到该房间", "Show this room")))
        // Pointer-free single-step reordering, so VoiceOver users never need the list view (#146).
        .accessibilityActions {
            if let roomId, !isPreview {
                Button(L10n.tr("左移", "Move Left")) { moveRoom(roomId, by: -1) }
                    .disabled(displayRooms.first?.id == roomId)
                Button(L10n.tr("右移", "Move Right")) { moveRoom(roomId, by: 1) }
                    .disabled(displayRooms.last?.id == roomId)
                Button(L10n.tr("移到最前", "Move to Front")) { moveRoom(roomId, toFront: true) }
                Button(L10n.tr("移到最后", "Move to End")) { moveRoom(roomId, toFront: false) }
                Button(L10n.tr("排序房间", "Reorder Rooms…")) { beginRoomOrder() }
            }
        }
    }

    var disconnectedEmptyBackend: HomeBackend {
        if store.hasMiSource && !store.hasHASource { return .xiaomiCloud }
        if store.hasHASource && !store.hasMiSource { return .homeAssistant }
        return store.homeBackend
    }

    var emptyStateView: some View {
        let diagnosisCopy = store.emptyPanelDiagnosis.map {
            EmptyPanelDiagnosisPresenter.copy(
                for: $0,
                region: store.miCloudRegion,
                loginRefused426: store.miSessionShowsLoginRefused426 && !store.miSessionShowsExpired
            )
        }
        return VStack(spacing: 8) {
            if !store.isSwitchingMiHome {
                Image(systemName: store.identityMigrationDiagnostic != nil
                    ? "exclamationmark.triangle"
                    : (store.allConfiguredSourcesTurnedOff
                        ? "pause.circle"
                        : (diagnosisCopy?.iconName ?? "sparkles")))
                    .font(.system(size: DesignTokens.TypeSize.reading))
                    .foregroundStyle((store.identityMigrationDiagnostic != nil || diagnosisCopy?.isWarning == true) ? .orange : .secondary)
            }
            if store.identityMigrationDiagnostic != nil {
                Text(L10n.tr("配置或凭据读取受阻", "Could not read settings or credentials"))
                    .font(.system(size: DesignTokens.TypeSize.body, weight: .semibold))
                    .foregroundStyle(.primary)
                Text(store.isCorruptDisabledConnectionsDiagnostic
                    ? L10n.tr("连接停用记录损坏，已暂停所有连接以防误连；请到「连接设置」手动启用所需连接恢复。", "The disabled-connections record is damaged, so all connections stay off. Open Connection Settings to turn on the connection you want.")
                    : L10n.tr("暂时无法确认历史连接与凭据，已保持现有配置不变，不会清空或覆盖原设置。", "Existing connections or credentials could not be read. Your settings were left untouched."))
                    .font(.system(size: DesignTokens.TypeSize.caption))
                    .foregroundStyle(.primary.opacity(0.85))
                    .multilineTextAlignment(.center)
                Button(L10n.tr("重试读取", "Retry Reading")) {
                    _ = store.retryIdentityMigration()
                }
                .buttonStyle(ClassicPillActionButtonStyle(isSelected: true, tintColor: .orange))
                .padding(.top, 2)
            } else if store.allConfiguredSourcesTurnedOff {
                Text(L10n.tr("已停用当前连接", "Connections turned off"))
                    .font(.system(size: DesignTokens.TypeSize.body, weight: .semibold))
                    .foregroundStyle(.primary)
                Text(L10n.tr(
                    "需要时可在连接设置中重新启用，收藏、别名与历史数据均已保留",
                    "Turn a connection back on anytime in Settings. Favorites, aliases, and history are kept."
                ))
                    .font(.system(size: DesignTokens.TypeSize.caption))
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                HStack(spacing: 8) {
                    Button(L10n.tr("连接设置", "Connection Settings")) {
                        SettingsWindowOpener.shared.show(tab: .connection)
                    }
                    .buttonStyle(ClassicPillActionButtonStyle(isSelected: true, tintColor: .accentColor))
                }
                .padding(.top, 2)
            } else if store.isSwitchingMiHome {
                ProgressView()
                    .controlSize(.small)
                Text(L10n.tr("正在切换家庭…", "Switching home…"))
                    .font(.system(size: DesignTokens.TypeSize.body, weight: .medium))
                    .foregroundStyle(.secondary)
            } else if let diagnosisCopy {
                Text(diagnosisCopy.title)
                    .font(.system(size: DesignTokens.TypeSize.body, weight: .semibold))
                    .foregroundStyle(.primary)
                Text(diagnosisCopy.detail)
                    .font(.system(size: DesignTokens.TypeSize.caption))
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                HStack(spacing: 8) {
                    Button(diagnosisCopy.actionTitle) {
                        EmptyPanelDiagnosisPresenter.perform(diagnosisCopy.action, store: store)
                    }
                    .buttonStyle(ClassicPillActionButtonStyle(
                        isSelected: true,
                        tintColor: diagnosisCopy.isWarning ? .orange : .accentColor
                    ))

                    if diagnosisCopy.showsResyncButton {
                        Button(L10n.tr("重新同步", "Sync Again")) {
                            store.refreshNow()
                        }
                        .buttonStyle(ClassicPillActionButtonStyle())
                    }
                }
                .padding(.top, 2)
            } else if !store.devices.isEmpty, case .active = store.listCut {
                Text(L10n.tr("当前没有开启中的设备", "No active devices"))
                    .font(.system(size: DesignTokens.TypeSize.body, weight: .medium))
                    .foregroundStyle(.secondary)
                Text(L10n.tr("再点一下顶部状态或切换「全部」查看所有设备", "Click the top status again or switch to All to see all devices"))
                    .font(.system(size: DesignTokens.TypeSize.caption))
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                Button(L10n.tr("显示全部设备", "Show All Devices")) {
                    withAnimation(AppleMotion.resolve(.snappy, reduceMotion: reduceMotion)) {
                        _ = store.selectRoom(nil)
                    }
                }
                .buttonStyle(ClassicPillActionButtonStyle())
            } else if case .disconnected = store.connectionStatus {
                if !store.hasConfiguredHomeSource {
                    Text(L10n.tr("尚未连接智能家居平台", "No Smart Home Connected"))
                        .font(.system(size: DesignTokens.TypeSize.body, weight: .semibold))
                        .foregroundStyle(.primary)
                    Text(L10n.tr(
                        "用手机「米家」扫码即可直接同步，也可以连接 Home Assistant，或先体验离线演示",
                        "Scan with the Mi Home app to sync right away, connect Home Assistant, or explore the offline demo first"
                    ))
                        .font(.system(size: DesignTokens.TypeSize.caption))
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                    VStack(spacing: ClassicDesign.Space.s) {
                        HStack(spacing: ClassicDesign.Space.s) {
                            Button(L10n.tr("米家扫码", "Mi Home QR")) {
                                withAnimation(AppleMotion.resolve(.snappy, reduceMotion: reduceMotion)) {
                                    store.reopenOnboarding(at: .connectMi)
                                }
                            }
                            .buttonStyle(ClassicPillActionButtonStyle(isSelected: true, tintColor: .accentColor))

                            Button(L10n.tr("连接 Home Assistant", "Connect HA")) {
                                withAnimation(AppleMotion.resolve(.snappy, reduceMotion: reduceMotion)) {
                                    store.reopenOnboarding(at: .connectHA)
                                }
                            }
                            .buttonStyle(ClassicPillActionButtonStyle())
                        }

                        Button(L10n.tr("先体验演示", "Try Demo")) {
                            withAnimation(AppleMotion.resolve(.snappy, reduceMotion: reduceMotion)) {
                                store.switchBackend(.demo)
                                store.showToast(L10n.tr(
                                    "已进入演示模式，随时可以连接真实家庭",
                                    "Demo mode on; connect a real home any time"
                                ))
                            }
                        }
                        .buttonStyle(ClassicPillActionButtonStyle())
                    }
                    .padding(.top, 4)
                } else {
                    Text(
                        store.isDualSourceActive
                            ? L10n.tr("尚未连接到 Home Assistant 或米家云端", "Not connected to Home Assistant or Xiaomi Cloud")
                            : (disconnectedEmptyBackend == .xiaomiCloud
                                ? L10n.tr("尚未登录米家云端账号", "Not signed in to Xiaomi Cloud")
                                : L10n.tr("尚未连接到 Home Assistant", "Not connected to Home Assistant"))
                    )
                        .font(.system(size: DesignTokens.TypeSize.body, weight: .semibold))
                        .foregroundStyle(.primary)
                    Text(
                        store.isDualSourceActive
                            ? L10n.tr("请检查两端配置，或在设置中查看连接状态", "Check both configurations, or review connection status in Settings")
                            : (disconnectedEmptyBackend == .xiaomiCloud
                                ? L10n.tr("无需额外部署服务器，使用手机「米家」App 扫码即可同步设备", "Scan with the Mi Home app on your phone to sync devices without a server")
                                : L10n.tr("点击下方按钮配置服务器地址与令牌，或切换为手机米家扫码直连", "Configure your server URL and token below, or switch to Xiaomi Cloud QR login"))
                    )
                        .font(.system(size: DesignTokens.TypeSize.caption))
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                    HStack(spacing: ClassicDesign.Space.s) {
                        Button(L10n.tr("打开新手引导", "Setup Guide")) {
                            withAnimation(AppleMotion.resolve(.snappy, reduceMotion: reduceMotion)) {
                                store.reopenOnboarding()
                            }
                        }
                        .buttonStyle(ClassicPillActionButtonStyle(isSelected: true, tintColor: .accentColor))

                        Button {
                            presentSettingsWindow()
                        } label: {
                            Text(L10n.tr("设置", "Settings"))
                        }
                        .buttonStyle(ClassicPillActionButtonStyle())
                    }
                    .padding(.top, 4)
                }
            } else if store.hasReceivedInitialSnapshot && store.devices.isEmpty,
                      let otherCount = store.otherMiHomesDeviceCountWhenSelectedEmpty {
                // The chosen home is empty but the account has devices elsewhere: offer the switch
                // instead of the "synced, nothing came back" report (#76, #67).
                Text(L10n.tr("当前所选家庭暂无可显示的设备", "No devices to show in the selected home"))
                    .font(.system(size: DesignTokens.TypeSize.body, weight: .semibold))
                    .foregroundStyle(.primary)
                Text(L10n.tr(
                    "其他家庭共有 \(otherCount) 台设备，切换为「全部家庭」即可查看。",
                    "There are \(otherCount) devices in other homes. Switch to All Homes to view them."
                ))
                    .font(.system(size: DesignTokens.TypeSize.caption))
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                HStack(spacing: 8) {
                    Button(L10n.tr("显示全部家庭", "Show All Homes")) {
                        withAnimation(AppleMotion.resolve(.snappy, reduceMotion: reduceMotion)) { store.selectMiHome(nil) }
                    }
                    .buttonStyle(ClassicPillActionButtonStyle(isSelected: true, tintColor: .accentColor))

                    Button {
                        presentSettingsWindow()
                    } label: {
                        Text(L10n.tr("设置", "Settings"))
                    }
                    .buttonStyle(ClassicPillActionButtonStyle())
                }
                .padding(.top, 2)
            } else if store.hasReceivedInitialSnapshot && store.devices.isEmpty {
                // Synced but nothing came back: say so instead of spinning on "syncing" forever (#134).
                Text(L10n.tr("同步完成，但没有拉取到可显示的设备", "Synced, but no devices to show"))
                    .font(.system(size: DesignTokens.TypeSize.body, weight: .semibold))
                    .foregroundStyle(.primary)
                Text(EmptyPanelDiagnosisPresenter.syncedButEmptyDetail(store: store))
                    .font(.system(size: DesignTokens.TypeSize.caption))
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                HStack(spacing: 8) {
                    Button(L10n.tr("重新同步", "Sync Again")) {
                        store.refreshNow()
                    }
                    .buttonStyle(ClassicPillActionButtonStyle(isSelected: true, tintColor: .accentColor))

                    Button {
                        presentSettingsWindow()
                    } label: {
                        Text(L10n.tr("设置", "Settings"))
                    }
                    .buttonStyle(ClassicPillActionButtonStyle())
                }
                .padding(.top, 2)
            } else {
                Group {
                    if case .kind = store.listCut {
                        Text(store.hideOfflineDevices
                            ? L10n.tr("这一类暂无通电在线的设备", "Nothing of this type is online")
                            : L10n.tr("这一类暂无设备", "Nothing of this type"))
                    } else {
                        Text(
                            store.hideOfflineDevices
                                ? L10n.tr("该房间暂无通电在线的设备", "No online devices in this room")
                                : store.hasReceivedInitialSnapshot
                                    ? L10n.tr("这个房间暂无设备", "No devices in this room")
                                    : L10n.tr("正在同步设备列表…", "Syncing devices…")
                        )
                    }
                }
                .font(.system(size: DesignTokens.TypeSize.body, weight: .medium))
                .foregroundStyle(.secondary)
                if store.hideOfflineDevices {
                    Button(L10n.tr("显示离线设备", "Show Offline Devices")) {
                        withAnimation(AppleMotion.resolve(.snappy, reduceMotion: reduceMotion)) {
                            store.hideOfflineDevices = false
                        }
                    }
                    .buttonStyle(ClassicPillActionButtonStyle())
                }
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 36)
    }

    // MARK: - Home Assistant Address Question (#18)

    /// The app never moves the token to a new address by itself; it asks here first.
    func haAddressSuggestionBanner(_ instance: HADiscoveredInstance) -> some View {
        let place = instance.locationName.isEmpty || instance.locationName == "Home Assistant"
            ? instance.hostAndPort
            : "\(instance.locationName)（\(instance.hostAndPort)）"
        return VStack(alignment: .leading, spacing: 6) {
            Label(
                L10n.tr("连不上 Home Assistant。发现了 \(place)，要切换过去吗？", "Can't reach Home Assistant. Found \(place). Switch to it?"),
                systemImage: "questionmark.circle.fill"
            )
            .font(.system(size: DesignTokens.TypeSize.body, weight: .semibold))
            Text(L10n.tr(
                "切换后会把访问令牌发给这个地址。不认识这个地址就点「不切换」。",
                "Switching sends your access token to this address. If you don't recognize it, choose Don't Switch."
            ))
            .font(.system(size: DesignTokens.TypeSize.caption))
            .foregroundStyle(.secondary)
            HStack(spacing: 8) {
                Button(L10n.tr("切换", "Switch")) {
                    withAnimation(AppleMotion.resolve(.snappy, reduceMotion: reduceMotion)) { store.acceptHAAddressSuggestion() }
                }
                .buttonStyle(ClassicPillActionButtonStyle(isSelected: true, tintColor: .accentColor))
                Button(L10n.tr("不切换", "Don't Switch")) {
                    withAnimation(AppleMotion.resolve(.snappy, reduceMotion: reduceMotion)) { store.dismissHAAddressSuggestion() }
                }
                .buttonStyle(ClassicPillActionButtonStyle())
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// A public plain-http Home Assistant address: nothing carrying the token is sent until the user agrees (#276).
    func haPlaintextConsentBanner(_ prompt: HAPlaintextPrompt) -> some View {
        let host = HAPlaintextConsent.host(prompt.address)
        let isDeclined = prompt == .declined(prompt.address)
        return VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: "exclamationmark.shield.fill")
                    .font(.system(size: DesignTokens.TypeSize.body, weight: .semibold))
                    .foregroundStyle(.orange)
                VStack(alignment: .leading, spacing: 4) {
                    Text(isDeclined
                        ? HAPlaintextConsent.declinedMessage(prompt.address)
                        : L10n.tr("令牌会以明文发送", "Your token would be sent in plaintext"))
                        .font(.system(size: DesignTokens.TypeSize.body, weight: .semibold))
                        .fixedSize(horizontal: false, vertical: true)
                    if !isDeclined {
                        Text(L10n.tr(
                            "\(host) 是公网上的 http 地址，路上任何人都能看到 Home Assistant 令牌。能改用 https 就别连接。",
                            "\(host) is a public http address, so anyone on the path can read your Home Assistant token. Use https if you can."
                        ))
                        .font(.system(size: DesignTokens.TypeSize.caption))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            if isDeclined {
                Button(L10n.tr("改用 https…", "Use https…")) {
                    SettingsWindowOpener.shared.show(tab: .connection)
                }
                .buttonStyle(.plain)
                .font(.system(size: DesignTokens.TypeSize.caption, weight: .semibold))
                .foregroundStyle(Color.accentColor)
            }
            HStack(spacing: 8) {
                if !isDeclined {
                    Button(L10n.tr("不连接", "Don't Connect")) {
                        withAnimation(AppleMotion.resolve(.snappy, reduceMotion: reduceMotion)) { store.declineHAPlaintext() }
                    }
                    .buttonStyle(ClassicPillActionButtonStyle(isSelected: true, tintColor: .orange))
                }
                Spacer(minLength: 8)
                Button(L10n.tr("仍然连接", "Connect Anyway")) {
                    withAnimation(AppleMotion.resolve(.snappy, reduceMotion: reduceMotion)) { store.allowHAPlaintext() }
                }
                .buttonStyle(.plain)
                .font(.system(size: DesignTokens.TypeSize.caption, weight: .medium))
                .foregroundStyle(.secondary)
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    // MARK: - 3. Floating Undo & Toast Stack

    /// Undo and toast share one floating surface instead of taking turns (spec §2.2). The stack
    /// measures itself, so the device list reserves the real height rather than a guess.
    var overlayNotifications: some View {
        TransientStackView(
            store: store,
            toast: visibleToast,
            initialExpanded: initialTransientExpanded,
            onHeightChange: { transientStackHeight = $0 }
        )
    }

    // MARK: - 4. Footer Status Bar

    var footerBar: some View {
        PanelConnectionFooterBar(
            store: store,
            updateBadgeTitle: updateBadgeTitle,
            presentSettingsWindow: presentSettingsWindow
        )
    }

    /// `openSettings` is the supported way to reveal the Settings scene from a MenuBarExtra.
    func presentSettingsWindow() {
        SettingsWindowOpener.shared.show()
    }

    func updateBadgeTitle(for release: AppRelease) -> String {
        switch store.updateState {
        case .readyToRelaunch:
            return L10n.tr("重启更新 v\(release.version)", "Relaunch v\(release.version)")
        case .downloading(_, let progress):
            if let fraction = progress.fractionCompleted {
                return L10n.tr("下载 \(Int(fraction * 100))%", "DL \(Int(fraction * 100))%")
            }
            return L10n.tr("下载中…", "Downloading…")
        case .verifying:
            return L10n.tr("校验中…", "Verifying…")
        default:
            return L10n.tr("更新 v\(release.version)", "Update v\(release.version)")
        }
    }

    var statusDotColor: Color {
        PanelConnectionStatusPresentation.resolve(store: store).color
    }

    @ViewBuilder
    var statusFooterControl: some View {
        PanelConnectionStatusControl(store: store)
    }

    func performPanelHealthAction(_ action: PanelHealthAction) {
        PanelConnectionStatusPresentation.perform(action, store: store)
    }

    var statusFooterLabel: String {
        PanelConnectionStatusPresentation.resolve(store: store).text
    }
}

private struct ClassicActiveSummaryFilterButton: View {
    @Environment(\.effectiveReduceMotion) private var reduceMotion
    @State private var isHovered = false

    let summary: String
    let isSelected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            // A faint filter glyph and a hover well say this count is a control, not a caption.
            HStack(spacing: 2) {
                Text(summary)
                Image(systemName: "line.3.horizontal.decrease")
                    .font(.system(size: DesignTokens.TypeSize.footnote, weight: .semibold))
                    .foregroundStyle(isSelected ? Color.accentColor : ClassicDesign.tertiaryInk)
            }
                .font(.system(size: DesignTokens.TypeSize.caption, weight: isSelected ? .semibold : .regular))
                .foregroundStyle(isSelected ? Color.accentColor : (isHovered ? Color.primary : ClassicDesign.secondaryInk))
                .padding(.horizontal, ClassicDesign.Space.xs)
                .padding(.vertical, 2)
                .background {
                    if isSelected {
                        Capsule(style: .continuous)
                            .fill(Color.accentColor.opacity(0.12))
                    } else if isHovered {
                        Capsule(style: .continuous)
                            .fill(Color.primary.opacity(0.06))
                    }
                }
                .contentShape(Rectangle())
                .animation(AppleMotion.resolve(.snappy, reduceMotion: reduceMotion), value: isSelected)
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .accessibilityLabel(Text(L10n.format("筛选开启中的设备（%@）", "Filter active devices (%@)", summary)))
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .accessibilityHint(Text(isSelected
            ? L10n.tr("再次点击恢复显示全部设备", "Click again to show all devices")
            : L10n.tr("点击只看当前开启中的设备", "Click to show only active devices")))
        .accessibilityIdentifier("status-active-filter-button")
        .panelHelp(isSelected
            ? L10n.tr("再次点击恢复显示全部设备", "Click again to show all devices")
            : L10n.tr("只看开启中的设备", "Show only devices that are on"))
    }
}
