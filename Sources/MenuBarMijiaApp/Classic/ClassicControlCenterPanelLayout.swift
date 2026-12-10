import SwiftUI
import AppKit
import MijiaCore

extension ClassicControlCenterPanel {
    // MARK: - Layout Editing

    func editable(_ device: SmartDevice) -> ClassicLayoutEditable {
        ClassicLayoutEditable(
            deviceId: device.id,
            isDragging: draggingId == device.id,
            dragOffset: dragOffset(for: device.id),
            isLocalLightGroup: device.isLocalLightGroup,
            onRename: {
                if device.isLocalLightGroup {
                    layoutUI.editingLocalLightGroup = .edit(device.id)
                } else {
                    layoutUI.renamingDeviceId = device.id
                }
            }
        )
    }

    var editModeLocalLightGroupBar: some View {
        let canCreate = store.eligibleLocalLightGroupMembers().count >= LocalLightGroup.minMembers
        return HStack(spacing: ClassicDesign.Space.s) {
            Button {
                layoutUI.editingLocalLightGroup = .create()
            } label: {
                Label(L10n.tr("新建灯组", "New Light Group"), systemImage: "plus")
            }
            .buttonStyle(ClassicPillActionButtonStyle(isSelected: canCreate))
            .disabled(!canCreate)
            .accessibilityLabel(Text(L10n.tr("新建本地灯组", "Create local light group")))
            .panelHelp(canCreate
                ? L10n.tr("将多盏灯合并为一张灯组卡统一控制", "Group multiple lights into one control card")
                : L10n.tr("至少需要 2 盏可控灯光才能新建灯组", "At least 2 eligible lights are required to create a group"))

            Spacer(minLength: ClassicDesign.Space.s)

            if !store.localLightGroups.isEmpty {
                Text(L10n.format("%@ 个灯组", "%@ groups", "\(store.localLightGroups.count)"))
                    .font(.system(size: DesignTokens.TypeSize.caption))
                    .monospacedDigit()
                    .foregroundStyle(ClassicDesign.secondaryInk)
            }
        }
    }

    // MARK: - Room Strip (#146)

    /// Aliases the strip draws: the session draft while reordering, the saved ones otherwise.
    var roomAliases: [String: String] {
        layoutUI.roomOrderDraft?.aliases ?? RoomPrefs.decodeAliases(roomAliasesRaw)
    }

    /// Rooms with the saved order applied; while a session is open the draft wins, which is what
    /// makes the strip a live preview. Saved ids for rooms that vanished are ignored.
    var displayRooms: [RoomArea] {
        let order = layoutUI.roomOrderDraft?.order
            ?? liveRoomOrder
            ?? RoomPrefs.decodeOrder(roomOrderRaw)
        return RoomPrefs.apply(order: order, to: store.rooms)
    }

    func roomDisplayTitle(_ room: RoomArea) -> String {
        RoomPrefs.alias(for: room.id, in: roomAliases) ?? L10n.displayRoomName(room.name)
    }

    /// The All-Off button names the selected room; a saved alias wins over the snapshot name.
    var allOffScopeDisplayName: String? {
        guard case .room(let id) = store.listCut,
              let room = store.rooms.first(where: { $0.id == id }) else {
            return store.allOffScopeName
        }
        return roomDisplayTitle(room)
    }

    /// Saved order seeded with every visible room, so a move never drops an id whose room is
    /// temporarily missing from the snapshot.
    var currentRoomOrder: [String] {
        RoomPrefs.seededOrder(RoomPrefs.decodeOrder(roomOrderRaw), rooms: store.rooms)
    }

    // MARK: - Kind Chips Order

    /// Kind chips in the user's order; the session draft wins while the order list is open.
    var displayKinds: [DeviceKindTag] {
        let order = layoutUI.kindOrderDraft?.order
            ?? liveKindOrder
            ?? RoomPrefs.decodeOrder(kindOrderRaw)
        return KindOrderPrefs.apply(order: order, to: store.kindChips)
    }

    var kindItems: [RoomArea] { KindOrderPrefs.items(for: store.kindChips) }

    var canReorderRooms: Bool { store.rooms.count >= 2 }
    var canReorderKinds: Bool { store.kindChips.count >= 2 }

    /// One visible slot left/right for a kind chip's context menu; written straight away, like the
    /// room pills' one-step moves.
    func moveKind(_ tag: DeviceKindTag, by delta: Int) {
        let visible = displayKinds.map(\.rawValue)
        guard let from = visible.firstIndex(of: tag.rawValue) else { return }
        let current = RoomPrefs.seededOrder(RoomPrefs.decodeOrder(kindOrderRaw), rooms: kindItems)
        let next = RoomPrefs.reordered(current, id: tag.rawValue, toVisibleIndex: from + delta, visible: visible)
        guard next != current else { return }
        withAnimation(AppleMotion.resolve(.surface, reduceMotion: reduceMotion)) {
            kindOrderRaw = RoomPrefs.encodeOrder(next)
        }
    }

    // MARK: - Room Order Session (#146 redesign)

    /// Opens the reorder list from the strip's sort button or a pill's "排序房间…" item. `target`
    /// picks the list shown first; it falls back to the other one when it has nothing to order.
    func beginRoomOrder(target: OrderListTarget = .rooms) {
        guard canReorderRooms || canReorderKinds else { return }
        let start: OrderListTarget = switch target {
        case .rooms: canReorderRooms ? .rooms : .kinds
        case .kinds: canReorderKinds ? .kinds : .rooms
        }
        withAnimation(AppleMotion.resolve(.snappy, reduceMotion: reduceMotion)) {
            store.expandedDeviceId = nil
            draggingId = nil
            // Only reachable from browsing, but make the transition explicit so a future entry point
            // cannot leave device-layout editing half-open (§5.2).
            layoutUI.endDeviceLayoutEditing()
            liveRoomOrder = nil
            liveKindOrder = nil
            // The grid is gone for the duration of the session, so its frames are stale (§5.1).
            tileFrames = [:]
            layoutUI.beginRoomOrder(
                rooms: store.rooms,
                order: currentRoomOrder,
                aliases: roomAliases,
                kinds: kindItems,
                kindOrder: RoomPrefs.decodeOrder(kindOrderRaw),
                target: start
            )
        }
    }

    /// Done / Cancel. Everything but an explicit cancel writes the draft back; a session where
    /// neither draft has changes writes nothing, matching cancel without touching `UserDefaults`.
    func finishRoomOrder(_ exit: RoomOrderExit) {
        let draft = layoutUI.roomOrderDraft
        let kindDraft = layoutUI.kindOrderDraft
        let nothingToWrite = exit == .commit
            && draft?.hasChanges != true
            && kindDraft?.hasChanges != true
        withAnimation(AppleMotion.resolve(.snappy, reduceMotion: reduceMotion)) {
            if exit == .commit, !nothingToWrite {
                // `@AppStorage` republishes a moment after the write; without this mirror the strip
                // would fall back to the pre-session order for one frame (§6.3).
                liveRoomOrder = draft?.committedLiveOrder(currentRaw: roomOrderRaw)
                liveKindOrder = kindDraft?.committedLiveOrder(currentRaw: kindOrderRaw)
            }
            layoutUI.exitRoomOrder(nothingToWrite ? .cancel : exit)
        }
    }

    /// One visible slot left/right, for a pill's context menu and VoiceOver.
    func moveRoom(_ id: String, by delta: Int) {
        guard let from = displayRooms.firstIndex(where: { $0.id == id }) else { return }
        moveRoom(id, toVisibleIndex: from + delta)
    }

    /// Moves a room to `index` of the visible list. Inside a session this edits the draft; on the
    /// strip it writes the saved order straight away, so one-step adjustments skip the whole mode.
    func moveRoom(_ id: String, toVisibleIndex index: Int) {
        let visible = displayRooms.map(\.id)
        if layoutUI.editMode == .roomOrder {
            withAnimation(AppleMotion.resolve(.snappy, reduceMotion: reduceMotion)) {
                layoutUI.updateRoomOrderDraft(rooms: store.rooms) { draft in
                    draft.move(id: id, toVisibleIndex: index, visible: draft.visibleOrder(for: store.rooms))
                }
            }
            return
        }
        let next = RoomPrefs.reordered(currentRoomOrder, id: id, toVisibleIndex: index, visible: visible)
        guard next != currentRoomOrder else { return }
        withAnimation(AppleMotion.resolve(.surface, reduceMotion: reduceMotion)) {
            roomOrderRaw = RoomPrefs.encodeOrder(next)
        }
    }

    /// First / last visible slot, for the VoiceOver actions on a row and on a pill.
    func moveRoom(_ id: String, toFront: Bool) {
        if layoutUI.editMode == .roomOrder {
            withAnimation(AppleMotion.resolve(.snappy, reduceMotion: reduceMotion)) {
                layoutUI.updateRoomOrderDraft(rooms: store.rooms) { draft in
                    if toFront { draft.moveToFront(id: id) } else { draft.moveToEnd(id: id) }
                }
            }
            return
        }
        let next = toFront
            ? RoomPrefs.moveToFront(currentRoomOrder, id: id)
            : RoomPrefs.moveToEnd(currentRoomOrder, id: id)
        guard next != currentRoomOrder else { return }
        withAnimation(AppleMotion.resolve(.surface, reduceMotion: reduceMotion)) {
            roomOrderRaw = RoomPrefs.encodeOrder(next)
        }
    }

    /// Writes one room alias: the session draft while reordering, `UserDefaults` otherwise.
    func setRoomAlias(_ id: String, to alias: String?) {
        if layoutUI.editMode == .roomOrder {
            withAnimation(AppleMotion.resolve(.surface, reduceMotion: reduceMotion)) {
                layoutUI.updateRoomOrderDraft(rooms: store.rooms) { $0.rename(id: id, to: alias) }
                layoutUI.renamingRoomId = nil
            }
            return
        }
        var aliases = RoomPrefs.decodeAliases(roomAliasesRaw)
        aliases[id] = alias
        withAnimation(AppleMotion.resolve(.surface, reduceMotion: reduceMotion)) {
            roomAliasesRaw = RoomPrefs.encodeAliases(aliases)
            layoutUI.renamingRoomId = nil
        }
    }

    // MARK: - Page Sections (favorites, accounts, rest)

    struct PageSection: Identifiable {
        let id: String
        let title: String?
        let devices: [SmartDevice]
    }

    /// Saved card order and sizes for this store's defaults.
    var panelLayout: PanelLayoutStore { PanelLayoutStore.shared(for: store.userDefaults) }

    var collapsedGroups: Set<String> { DeviceAliasPrefs.set(collapsedRaw) }

    /// Collapse state is per page: folding "更多设备" in All must not hide "其他" in a room.
    func collapseKey(_ section: PageSection) -> String { "\(layoutScope)|\(section.id)" }

    struct ClassicDeviceLayoutState {
        let sections: [PageSection]
        let showsLongTailControl: Bool
        let hiddenOnlineCount: Int
        let offlineDevices: [SmartDevice]
    }

    var visibleLocalLightGroupCards: [SmartDevice] {
        store.visibleLocalLightGroups.map { store.localLightGroupCardDevice(for: $0) }
    }

    var combinedVisibleDevices: [SmartDevice] {
        LocalLightGroupPresentation.mergeVisibleDevices(
            groupCards: visibleLocalLightGroupCards,
            devices: store.visibleDevices
        )
    }

    private func orderedFavorites(from pool: [SmartDevice]) -> [SmartDevice] {
        let favs = pool.filter { store.favoriteDeviceIds.contains($0.id) }
        guard !store.favoriteOrder.isEmpty else { return favs }
        let orderIndex = Dictionary(store.favoriteOrder.enumerated().map { ($1, $0) }, uniquingKeysWith: { first, _ in first })
        return favs.enumerated().sorted { lhs, rhs in
            let ia = orderIndex[lhs.element.id] ?? Int.max
            let ib = orderIndex[rhs.element.id] ?? Int.max
            if ia != ib { return ia < ib }
            return lhs.offset < rhs.offset
        }.map(\.element)
    }

    var classicRoomBrowseOptions: [PanelRoomBrowseOption] {
        let visibleByRoom = Dictionary(grouping: combinedVisibleDevices, by: \.roomId)
        return displayRooms.compactMap { room in
            guard let members = visibleByRoom[room.id], !members.isEmpty else { return nil }
            return PanelRoomBrowseOption(
                id: room.id,
                title: roomDisplayTitle(room),
                onlineCount: members.filter(\.isOnline).count
            )
        }
    }

    struct PartitionedPageSections {
        let sections: [PageSection]
        let offlineDevices: [SmartDevice]
    }

    func buildPartitionedPageSections() -> PartitionedPageSections {
        let order = currentOrder
        let visiblePool = combinedVisibleDevices
        let allFavorites = orderedFavorites(from: visiblePool)
        if isEditingLayout {
            var editSections: [PageSection] = []
            let editPool: [SmartDevice]
            if store.selectedRoomId == nil {
                if !allFavorites.isEmpty {
                    let orderedFavs = DeviceLayoutPrefs.apply(order: order, to: allFavorites)
                    editSections.append(PageSection(id: "fav", title: L10n.tr("常用控制", "Favorites"), devices: orderedFavs))
                }
                editPool = visiblePool.filter { !store.favoriteDeviceIds.contains($0.id) }
            } else {
                editPool = visiblePool
            }
            appendClassicRestSections(
                from: editPool,
                orderFn: { DeviceLayoutPrefs.apply(order: order, to: $0) },
                into: &editSections
            )
            return PartitionedPageSections(sections: editSections, offlineDevices: [])
        }

        let habitOrder = prioritySnapshot?.habitOrder ?? store.userHabitMemory.usageOrder()
        let activeState: (SmartDevice) -> Bool = { device in
            prioritySnapshot?.activeByDeviceId[device.id] ?? store.presentsAsActive(device)
        }
        func prioritized(_ devices: [SmartDevice]) -> [SmartDevice] {
            PanelDeviceOrganizer.prioritizePool(
                devices,
                habitOrder: habitOrder,
                customOrder: order,
                isActive: activeState
            )
        }

        let partition = PanelDeviceOrganizer.partition(visiblePool, customOrder: order)
        var sections: [PageSection] = []
        let pool: [SmartDevice]
        if store.selectedRoomId == nil {
            let onlineIdSet = Set(partition.online.map(\.id))
            let starredRaw = allFavorites.filter { onlineIdSet.contains($0.id) }
            let starredIds = Set(starredRaw.map(\.id))
            let favDevices = PanelDeviceOrganizer.prioritizeOnline(
                starredRaw,
                favoriteIds: starredIds,
                favoriteOrder: store.favoriteOrder,
                habitOrder: habitOrder,
                customOrder: order,
                isActive: activeState
            )
            if !favDevices.isEmpty {
                sections.append(PageSection(id: "fav", title: L10n.tr("常用控制", "Favorites"), devices: favDevices))
            }
            pool = partition.online.filter { !starredIds.contains($0.id) }
        } else {
            pool = PanelDeviceOrganizer.prioritizeOnline(
                partition.online,
                favoriteIds: store.favoriteDeviceIds,
                favoriteOrder: store.favoriteOrder,
                habitOrder: habitOrder,
                customOrder: order,
                isActive: activeState
            )
        }

        appendClassicRestSections(from: pool, orderFn: prioritized, into: &sections)
        return PartitionedPageSections(sections: sections, offlineDevices: partition.offline)
    }

    var pageSections: [PageSection] {
        buildPartitionedPageSections().sections
    }

    func buildClassicDeviceLayoutState(from built: PartitionedPageSections) -> ClassicDeviceLayoutState {
        if isEditingLayout {
            return ClassicDeviceLayoutState(
                sections: built.sections,
                showsLongTailControl: false,
                hiddenOnlineCount: 0,
                offlineDevices: []
            )
        }
        let allOrderedOnline = built.sections.flatMap(\.devices)
        let keepIds = Set([store.focusedDeviceId, store.expandedDeviceId].compactMap { $0 })
        let slice = PanelDeviceOrganizer.overviewSlice(
            orderedOnline: allOrderedOnline,
            listCut: store.listCut,
            isExpanded: isLongTailExpanded,
            keepingVisibleIds: keepIds,
            pinnedIds: store.favoriteDeviceIds,
            slotSize: { tileSize($0).overviewSlotSize }
        )
        let visibleSet = Set(slice.visible.map(\.id))
        let slicedSections: [PageSection] = built.sections.compactMap { section in
            let visibleDevices = section.devices.filter { visibleSet.contains($0.id) }
            guard !visibleDevices.isEmpty else { return nil }
            return PageSection(
                id: section.id,
                title: section.title,
                devices: visibleDevices
            )
        }
        return ClassicDeviceLayoutState(
            sections: slicedSections,
            showsLongTailControl: slice.showsLongTailControl,
            hiddenOnlineCount: slice.hiddenCount,
            offlineDevices: built.offlineDevices
        )
    }

    var classicDeviceLayoutState: ClassicDeviceLayoutState {
        buildClassicDeviceLayoutState(from: buildPartitionedPageSections())
    }

    private func appendClassicRestSections(
        from pool: [SmartDevice],
        orderFn: ([SmartDevice]) -> [SmartDevice],
        into sections: inout [PageSection]
    ) {
        let rest = orderFn(pool)
        if !rest.isEmpty {
            // Several Mi Cloud accounts in one panel: devices stay grouped under the account that
            // owns them. Other backends have no account to group by, even when Mi accounts remain
            // signed in.
            let accountIds = Set(store.miAccounts.map(\.id))
            let hasAccountOwnedDevices = rest.contains { device in
                guard let accountId = device.accountId else { return false }
                return accountIds.contains(accountId)
            }
            if store.miAccounts.count > 1,
               store.selectedRoomId == nil,
               store.homeBackend != .demo,
               store.homeBackend == .xiaomiCloud || hasAccountOwnedDevices {
                for account in store.miAccounts {
                    let members = rest.filter { $0.accountId == account.id }
                    if !members.isEmpty {
                        sections.append(PageSection(
                            id: "account:\(account.id)",
                            title: account.displayName,
                            devices: members
                        ))
                    }
                }
                let unowned = rest.filter { device in
                    guard let accountId = device.accountId else { return true }
                    return !accountIds.contains(accountId)
                }
                if !unowned.isEmpty {
                    sections.append(PageSection(id: "rest", title: L10n.tr("其他", "Other"), devices: unowned))
                }
            } else {
                let titled = !sections.isEmpty
                let title: String? = store.selectedRoomId == nil
                    ? (sections.isEmpty ? L10n.tr("全屋设备", "All Devices") : L10n.tr("更多设备", "More Devices"))
                    : (titled ? L10n.tr("其他", "Other") : nil)
                sections.append(PageSection(id: "rest", title: title, devices: rest))
            }
        }
    }

    /// Section key used to detect a drag into a different section.
    func sectionKey(of id: String) -> String {
        if store.selectedRoomId == nil, store.favoriteDeviceIds.contains(id) { return "fav" }
        return "rest"
    }

    /// Files `dragged` into `target`'s section (favorites vs rest).
    func adoptSection(of target: String, for dragged: String) {
        let from = sectionKey(of: dragged), to = sectionKey(of: target)
        guard from != to else { return }
        withAnimation(AppleMotion.resolve(.surface, reduceMotion: reduceMotion)) {
            if store.selectedRoomId == nil, (from == "fav") != (to == "fav") {
                store.toggleFavorite(dragged)
            }
        }
    }

    func groupHeader(_ section: PageSection) -> some View {
        let collapsed = collapsedGroups.contains(collapseKey(section))
        return Button {
            withAnimation(AppleMotion.resolve(.surface, reduceMotion: reduceMotion)) {
                var set = collapsedGroups
                if collapsed { set.remove(collapseKey(section)) } else { set.insert(collapseKey(section)) }
                collapsedRaw = DeviceAliasPrefs.encode(set)
            }
        } label: {
            HStack(spacing: ClassicDesign.Space.xs) {
                Text(section.title ?? "")
                    .font(.system(size: DesignTokens.TypeSize.caption, weight: .semibold))
                    .foregroundStyle(hoveredHeader == section.id ? Color.primary : ClassicDesign.secondaryInk)
                Text("\(section.devices.count)")
                    .font(.system(size: DesignTokens.TypeSize.caption, design: .rounded))
                    .monospacedDigit()
                    .contentTransition(.numericText(value: Double(section.devices.count)))
                    .foregroundStyle(ClassicDesign.tertiaryInk)
                Image(systemName: "chevron.down")
                    .font(.system(size: DesignTokens.TypeSize.micro, weight: .semibold))
                    .rotationEffect(.degrees(collapsed ? -90 : 0))
                    .foregroundStyle(ClassicDesign.tertiaryInk)
                    // The fold control shows by intent: on hover, or while the group is folded.
                    .opacity(collapsed || hoveredHeader == section.id ? 1 : 0)
                Spacer()
            }
            .padding(.horizontal, ClassicDesign.Space.xs)
            .frame(minHeight: DesignTokens.minHitTarget)
            .tahoeHoverHitTarget()
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hoveredHeader = $0 ? section.id : (hoveredHeader == section.id ? nil : hoveredHeader) }
        .animation(AppleMotion.resolve(.pressFeedback, reduceMotion: reduceMotion), value: hoveredHeader)
        .accessibilityLabel(Text(section.title ?? ""))
        .panelHelp(collapsed
            ? L10n.tr("展开分组", "Expand section")
            : L10n.tr("收起分组", "Collapse section"))
        .padding(.bottom, -ClassicDesign.Space.s)
    }

    /// Name prompt overlay for renaming a device or room locally.
    @ViewBuilder
    var groupPromptOverlay: some View {
        if let did = layoutUI.renamingDeviceId, let dev = store.devices.first(where: { $0.id == did }) {
            let currentAliases = DeviceAliasPrefs.map(aliasesRaw)
            let originalName = store.originalDeviceName(for: did) ?? dev.name
            promptBackdrop {
                ClassicNamePrompt(
                    title: L10n.tr("重命名设备", "Rename Device"),
                    name: currentAliases[did] ?? dev.name,
                    placeholder: originalName,
                    onReset: currentAliases[did] != nil ? {
                        var aliases = DeviceAliasPrefs.map(aliasesRaw)
                        aliases.removeValue(forKey: did)
                        withAnimation(AppleMotion.resolve(.surface, reduceMotion: reduceMotion)) {
                            aliasesRaw = DeviceAliasPrefs.encode(aliases)
                            store.applyDeviceAliases(aliases)
                            layoutUI.renamingDeviceId = nil
                        }
                    } : nil
                ) { name in
                    var aliases = DeviceAliasPrefs.map(aliasesRaw)
                    // Saving the original Mi Home name clears the alias.
                    aliases[did] = name == originalName ? nil : name
                    withAnimation(AppleMotion.resolve(.surface, reduceMotion: reduceMotion)) {
                        aliasesRaw = DeviceAliasPrefs.encode(aliases)
                        store.applyDeviceAliases(aliases)
                        layoutUI.renamingDeviceId = nil
                    }
                } onCancel: {
                    withAnimation(AppleMotion.resolve(.snappy, reduceMotion: reduceMotion)) { layoutUI.renamingDeviceId = nil }
                }
            }
        } else if let rid = layoutUI.renamingRoomId, let room = store.rooms.first(where: { $0.id == rid }) {
            // In the reorder session the alias is part of the draft, so Cancel rolls it back too.
            let currentAliases = roomAliases
            let originalName = room.name
            promptBackdrop {
                ClassicNamePrompt(
                    title: L10n.tr("重命名房间", "Rename Room"),
                    name: RoomPrefs.alias(for: rid, in: currentAliases) ?? L10n.displayRoomName(originalName),
                    placeholder: L10n.displayRoomName(originalName),
                    onReset: currentAliases[rid] != nil ? {
                        setRoomAlias(rid, to: nil)
                    } : nil
                ) { name in
                    // Saving the original room name clears the alias.
                    setRoomAlias(rid, to: name == L10n.displayRoomName(originalName) ? nil : name)
                } onCancel: {
                    withAnimation(AppleMotion.resolve(.snappy, reduceMotion: reduceMotion)) { layoutUI.renamingRoomId = nil }
                }
            }
        } else if let target = layoutUI.editingLocalLightGroup {
            promptBackdrop {
                ClassicLocalLightGroupEditorSheet(store: store, target: target, inPanel: true) {
                    withAnimation(AppleMotion.resolve(.snappy, reduceMotion: reduceMotion)) {
                        layoutUI.editingLocalLightGroup = nil
                    }
                }
            }
        }
    }

    func promptBackdrop<C: View>(
        onDismiss: (() -> Void)? = nil,
        @ViewBuilder _ content: () -> C
    ) -> some View {
        ZStack {
            Rectangle()
                .fill(reduceTransparency ? AnyShapeStyle(Color(nsColor: .windowBackgroundColor)) : AnyShapeStyle(.ultraThinMaterial))
                .overlay(Color.black.opacity(reduceTransparency ? 0.32 : 0.18))
                .ignoresSafeArea()
                .onTapGesture {
                    if let onDismiss {
                        onDismiss()
                    } else {
                        withAnimation(AppleMotion.resolve(.snappy, reduceMotion: reduceMotion)) {
                            layoutUI.renamingDeviceId = nil
                            layoutUI.renamingRoomId = nil
                            layoutUI.editingLocalLightGroup = nil
                        }
                    }
                }
                .transition(.opacity)
            content()
                .transition(.scale(scale: 0.88).combined(with: .opacity))
        }
    }

    // MARK: - Container Drag (survives card reordering)

    /// Lives on the tile container, not on a card: a card's own gesture is cancelled the moment the
    /// card moves to a new slot, which froze the drag right after each swap.
    var tileDragGesture: some Gesture {
        DragGesture(minimumDistance: 0, coordinateSpace: .named(TileSpace.name))
            .onChanged { d in
                // A filtered list is ranked, not ordered: the long-press "edit layout" would let a
                // search result be dragged into the saved order. Cards stay tappable instead.
                guard !search.isSearching else { return }
                let moved = hypot(d.translation.width, d.translation.height)
                if draggingId == nil {
                    if isEditingLayout {
                        if moved > 3, let id = cardId(at: d.startLocation) { beginDrag(id, at: d.startLocation) }
                    } else if pressTask == nil, !pressCancelled, let id = cardId(at: d.startLocation) {
                        let start = d.startLocation
                        pressTask = Task { @MainActor in
                            try? await Task.sleep(for: .milliseconds(450))
                            guard !Task.isCancelled else { return }
                            // #698: a press on a hold-to-confirm control (heater power, temperature
                            // steps…) needs 650 ms; entering layout edit at 450 ms would cancel it.
                            // The control owns this press, so the layout hold stands down.
                            guard !PanelTransientUIState.shared.isConfirmationGestureActive else { return }
                            NSHapticFeedbackManager.defaultPerformer.perform(.levelChange, performanceTime: .now)
                            withAnimation(AppleMotion.resolve(.snappy, reduceMotion: reduceMotion)) {
                                store.expandedDeviceId = nil
                                // Entering layout commits any open room-order draft: no draft crosses
                                // into another context (§5.2).
                                layoutUI.beginDeviceLayoutEditing()
                            }
                            beginDrag(id, at: start)
                        }
                    } else if moved > 8 {
                        // Moving before the hold completes is an ordinary drag (e.g. dimming).
                        pressTask?.cancel()
                        pressCancelled = true
                    }
                }
                if let id = draggingId {
                    dragLocation = d.location
                    swapIfNeeded(dragged: id, at: d.location)
                }
            }
            .onEnded { _ in
                pressTask?.cancel()
                pressTask = nil
                pressCancelled = false
                lastSwapTarget = nil
                guard draggingId != nil else { return }
                withAnimation(AppleMotion.resolve(.reveal, reduceMotion: reduceMotion)) {
                    draggingId = nil
                    dragLocation = nil
                }
            }
    }

    func cardId(at point: CGPoint) -> String? {
        tileFrames.first { $0.value.contains(point) }?.key
    }

    func beginDrag(_ id: String, at start: CGPoint) {
        let origin = tileFrames[id]?.origin ?? start
        grabOffset = CGSize(width: start.x - origin.x, height: start.y - origin.y)
        dragLocation = start
        withAnimation(AppleMotion.resolve(.control, reduceMotion: reduceMotion)) { draggingId = id }
    }

    /// Decides where the dragged card should go: before or after the card under the pointer (top
    /// half / left half means before), or first when the pointer is above every card. The same
    /// slot never fires twice in a row and swaps are at least 0.25s apart, since frames animate
    /// after each move and could otherwise ping-pong.
    func swapIfNeeded(dragged: String, at location: CGPoint) {
        guard Date().timeIntervalSince(lastSwapAt) > 0.25 else { return }
        let others = tileFrames.filter { $0.key != dragged }
        guard !others.isEmpty else { return }

        let target: String
        let after: Bool
        if let top = others.min(by: { $0.value.minY < $1.value.minY }), location.y < top.value.minY {
            target = top.key
            after = false
        } else if let hit = others.first(where: { $0.value.contains(location) }) {
            let f = hit.value
            target = hit.key
            if location.y < f.minY + f.height * 0.3 {
                after = false
            } else if location.y > f.maxY - f.height * 0.3 {
                after = true
            } else {
                after = location.x > f.midX
            }
        } else {
            return
        }

        let slot = "\(target)|\(after)"
        guard slot != lastSwapTarget else { return }
        lastSwapTarget = slot
        lastSwapAt = Date()
        // Dropping onto a card in another section (常用 vs 更多) moves the card into it.
        adoptSection(of: target, for: dragged)
        moveDevice(dragged, relativeTo: target, after: after)
    }

    /// Offset that keeps the picked-up card under the pointer even after its slot moves.
    func dragOffset(for id: String) -> CGSize {
        guard draggingId == id, let loc = dragLocation, let frame = tileFrames[id] else { return .zero }
        return CGSize(width: loc.x - grabOffset.width - frame.minX, height: loc.y - grabOffset.height - frame.minY)
    }

    /// Moves `dragged` to `target`'s slot in the saved order (seeded from the full device list).
    var currentOrder: [String] { panelLayout.order }

    func moveDevice(_ dragged: String, relativeTo target: String, after: Bool) {
        var order = currentOrder
        for id in store.devices.map(\.id) where !order.contains(id) { order.append(id) }
        for id in store.localLightGroups.map(\.id) where !order.contains(id) { order.append(id) }
        guard order.contains(dragged), order.contains(target) else { return }
        order.removeAll { $0 == dragged }
        guard let t = order.firstIndex(of: target) else { return }
        order.insert(dragged, at: after ? t + 1 : t)
        guard order != currentOrder else { return }
        withAnimation(AppleMotion.resolve(.stack, reduceMotion: reduceMotion)) {
            panelLayout.setOrder(order)
            if store.favoriteDeviceIds.contains(dragged) {
                store.favoriteOrder = order.filter { store.favoriteDeviceIds.contains($0) }
            }
        }
    }

    /// "完成" for either edit mode. In the room-order list Return is routed by the panel's key
    /// monitor (so it can never fall through to `toggleFocusedDevice`), which is why the default
    /// action shortcut is only attached in device-layout mode.
    @ViewBuilder
    var doneEditingButton: some View {
        if isRoomOrdering {
            doneButton
        } else {
            doneButton.keyboardShortcut(.defaultAction)
        }
    }

    private var doneButton: some View {
        Button {
            if isRoomOrdering {
                finishRoomOrder(.commit)
                return
            }
            withAnimation(AppleMotion.resolve(.snappy, reduceMotion: reduceMotion)) {
                draggingId = nil
                layoutUI.endDeviceLayoutEditing()
            }
        } label: {
            Text(L10n.tr("完成", "Done")).font(.system(size: DesignTokens.TypeSize.body, weight: .semibold))
        }
        .buttonStyle(ClassicPillActionButtonStyle(isSelected: true))
        .accessibilityHint(isRoomOrdering
            ? L10n.tr("保存房间顺序并返回首页", "Save the room order and go back")
            : L10n.tr("结束布局编辑", "Finish editing the layout"))
    }

    /// "取消" only exists for the room-order session: it discards the draft and rolls the strip
    /// back to the order from before the session started. Esc does the same.
    var cancelRoomOrderButton: some View {
        Button {
            finishRoomOrder(.cancel)
        } label: {
            Text(L10n.tr("取消", "Cancel")).font(.system(size: DesignTokens.TypeSize.body, weight: .semibold))
        }
        .buttonStyle(ClassicPillActionButtonStyle())
        .accessibilityHint(Text(L10n.tr("放弃本次排序并恢复原顺序", "Discard this order and restore the previous one")))
        .panelHelp(L10n.tr("取消并恢复排序前的房间顺序（Esc）", "Cancel and restore the previous room order (Esc)"))
    }

    /// The device's card size with `.auto` resolved; full and panel sizes take a whole row.
    /// `.small` / `.hero` from the liquid-glass grid fall back to the classic capsule / full row.
    func tileSize(_ device: SmartDevice) -> TileSize {
        classicTileSize(DeviceLayoutPrefs.resolved(
            panelLayout.size(of: device.id, scope: layoutScope),
            device: device,
            compactGrid: store.isCompactGridMode,
            climatePanel: climatePanelModule
        ))
    }

    // MARK: - Device Collection (flow layout with per-card spans)

    /// Column span out of 6 for each device: half = 3, full/panel = 6; Bento alternates 4+2 and 2+2+2.
    func spans(for devices: [SmartDevice]) -> [String: Int] {
        var result: [String: Int] = [:]
        for dev in devices {
            let size = tileSize(dev)
            let isTransientlyExpanded = !isEditingLayout && store.expandedDeviceId == dev.id
            result[dev.id] = (size == .half && !isTransientlyExpanded) ? 3 : 6
        }
        return result
    }

    private static func layoutSignature(ordered: [SmartDevice], spanMap: [String: Int]) -> Int {
        var hasher = Hasher()
        for dev in ordered {
            hasher.combine(dev.id)
            hasher.combine(spanMap[dev.id] ?? 6)
        }
        return hasher.finalize()
    }

    /// Cards for one collection. Search results pass `sortByUserOrder: false`, so rank wins over the
    /// saved layout order.
    @ViewBuilder
    func deviceCollectionView(
        devices: [SmartDevice],
        showRoomBadge: Bool,
        quickIndexMap: [String: Int],
        highlightId: String? = nil,
        sortByUserOrder: Bool = true,
        allowsLayoutEditing: Bool = true
    ) -> some View {
        let aliases = DeviceAliasPrefs.map(aliasesRaw)
        let currentRoomAliases = roomAliases
        let source = sortByUserOrder
            ? DeviceLayoutPrefs.apply(order: currentOrder, to: devices)
            : devices
        let ordered = source.map { dev -> SmartDevice in
            var d = dev
            if !dev.isLocalLightGroup, let alias = aliases[dev.id] {
                d.name = alias
            }
            if let roomAlias = RoomPrefs.alias(for: dev.roomId, in: currentRoomAliases) {
                d.roomName = roomAlias
            }
            return d
        }
        let spanMap = spans(for: ordered)
        let expandedId = store.expandedDeviceId
        let focusedId = store.focusedDeviceId
        let favoriteIds = store.favoriteDeviceIds
        let showQuickBadges = store.isOptionKeyPressed || focusedId != nil
        let layoutSignature = Self.layoutSignature(ordered: ordered, spanMap: spanMap)
        // Every card is its own child keyed by device id, so a reorder slides cards instead of rebuilding rows.
        ClassicTileFlowLayout(spacing: ClassicDesign.Space.s) {
            ForEach(ordered) { dev in
                let span = spanMap[dev.id] ?? 6
                let quickIdx = quickIndexMap[dev.id]
                ClassicDeviceCardView(
                    device: dev,
                    store: store,
                    showRoomBadge: showRoomBadge,
                    isCompactTile: span < 6,
                    quickIndex: quickIdx,
                    isExpandedOverride: expandedId == dev.id,
                    isKeyboardFocusedOverride: focusedId == dev.id,
                    isFavoriteOverride: favoriteIds.contains(dev.id),
                    shouldShowQuickBadgeOverride: quickIdx != nil && showQuickBadges
                )
                .frame(maxHeight: .infinity, alignment: .top)
                .modifier(OptionalModifier(allowsLayoutEditing ? editable(dev) : nil))
                .modifier(PanelCardHoverSelection(
                    deviceId: dev.id,
                    store: store,
                    search: highlightId == nil ? nil : search,
                    isEnabled: !isEditingLayout
                ))
                .overlay {
                    if highlightId == dev.id {
                        RoundedRectangle(
                            cornerRadius: ClassicDesign.Radius.card,
                            style: .continuous
                        )
                        .strokeBorder(
                            Color.accentColor.opacity(0.85),
                            lineWidth: 1.6
                        )
                        .allowsHitTesting(false)
                    }
                }
                // Measured outside the jiggle/drag effects: those transforms would otherwise change the
                .background {
                    GeometryReader { geo in
                        let f = geo.frame(in: .named(TileSpace.name))
                        Color.clear
                            .preference(
                                key: TileFramesKey.self,
                                value: allowsLayoutEditing ? [dev.id: CGRect(x: f.minX.rounded(), y: f.minY.rounded(), width: f.width.rounded(), height: f.height.rounded())] : [:]
                            )
                    }
                }
                .layoutValue(key: ClassicTileSpanKey.self, value: span)
            }
        }
        .animation(AppleMotion.resolve(.snappy, reduceMotion: reduceMotion), value: layoutSignature)
        .id("rows")
    }
}

/// Applies a modifier only when there is one; keeps a single view identity either way.
struct OptionalModifier<Wrapped: ViewModifier>: ViewModifier {
    let wrapped: Wrapped?

    init(_ wrapped: Wrapped?) { self.wrapped = wrapped }

    func body(content: Content) -> some View {
        if let wrapped {
            content.modifier(wrapped)
        } else {
            content
        }
    }
}

// MARK: - Kind Chip Row Policy

/// The classic panel's kind-chip row: visible while a kind filter is on, hidden behind a second tap
/// on the active 全部 pill, and never shown in a room (the room already narrows the list).
enum ClassicKindChipRowPolicy {
    static func isShown(listCut: DeviceListCut, revealed: Bool) -> Bool {
        switch listCut {
        case .kind: return true
        case .all: return revealed
        case .room, .active: return false
        }
    }
}

/// Floating name prompt for renaming a device or room locally in the classic panel.
struct ClassicNamePrompt: View {
    static let overlayRadius: CGFloat = 16

    let title: String
    @State var name: String
    var placeholder: String = ""
    var onReset: (() -> Void)? = nil
    let onSave: (String) -> Void
    let onCancel: () -> Void
    @FocusState private var focused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(title).font(.system(size: DesignTokens.TypeSize.body, weight: .semibold))
            TextField(placeholder, text: $name)
                .textFieldStyle(.plain)
                .font(.system(size: DesignTokens.TypeSize.body))
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
                .classicAdaptiveGlass(in: RoundedRectangle(cornerRadius: DesignTokens.Radius.inset, style: .continuous))
                .focused($focused)
                .onSubmit(save)
            HStack {
                if let onReset {
                    Button(L10n.tr("恢复原名", "Reset"), action: onReset)
                        .buttonStyle(ClassicPillActionButtonStyle())
                }
                Spacer()
                Button(L10n.tr("取消", "Cancel"), action: onCancel)
                    .buttonStyle(ClassicPillActionButtonStyle())
                    .keyboardShortcut(.cancelAction)
                Button(L10n.tr("保存", "Save"), action: save)
                    .buttonStyle(ClassicPillActionButtonStyle(isSelected: true))
                    .disabled(name.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
        .padding(14)
        .frame(width: 280)
        .background {
            RoundedRectangle(cornerRadius: Self.overlayRadius, style: .continuous)
                .fill(.regularMaterial)
                .shadow(color: .black.opacity(0.3), radius: 20, y: 8)
        }
        .overlay {
            RoundedRectangle(cornerRadius: Self.overlayRadius, style: .continuous)
                .stroke(Color.primary.opacity(0.1), lineWidth: 1)
        }
        .onAppear { focused = true }
    }

    private func save() {
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return }
        onSave(trimmed)
    }
}
