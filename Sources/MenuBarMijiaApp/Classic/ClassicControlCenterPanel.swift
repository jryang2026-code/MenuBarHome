import SwiftUI
import AppKit
import Carbon
import MijiaCore

public struct ClassicControlCenterPanel: View {
    @Environment(\.colorScheme) private var colorScheme
    @AppStorage(PanelPrefs.climatePanelKey) var climatePanelModule: Bool = true
    @State var draggingId: String?
    @State var tileFrames: [String: CGRect] = [:]
    @State var dragLocation: CGPoint?
    @State var grabOffset: CGSize = .zero
    @State var lastSwapTarget: String?
    @State var lastSwapAt: Date = .distantPast
    @State var pressTask: Task<Void, Never>?
    @State var pressCancelled = false
    @State var pendingScrollToDeviceId: String?
    @AppStorage(DeviceAliasPrefs.collapsedSectionsKey) var collapsedRaw: String = "[]"
    @State var hoveredHeader: String?
    @AppStorage(DeviceAliasPrefs.aliasesKey) var aliasesRaw: String = "{}"
    // #146: room aliases and order, separate from device prefs so a room rename never touches devices.
    @AppStorage(RoomPrefs.aliasesKey) var roomAliasesRaw: String = "{}"
    @AppStorage(RoomPrefs.orderKey) var roomOrderRaw: String = "[]"
    @State var layoutUI = LayoutUIState.shared
    /// In-memory mirror of a just-committed room order: `@AppStorage` publishes a moment later, so
    /// reading only it would show the pre-session order for one frame (§6.3).
    @State var liveRoomOrder: [String]?
    /// Device-kind chip order (插座、扫地机…), edited in the same order session as rooms.
    @AppStorage(KindOrderPrefs.orderKey) var kindOrderRaw: String = "[]"
    @State var liveKindOrder: [String]?
    /// #60: type-to-search. The query lives outside `@State` because the app-wide key monitor
    /// (`PanelSearchKeyboard`) has to read and write it before AppKit dispatches the event.
    @State var search = PanelSearchState.shared
    @FocusState private var isSearchFieldFocused: Bool
    /// Persisted fold state for the unified Quick Actions & "For You" suggestions drawer.
    @State var quickDrawerState = PanelQuickDrawerState.shared
    @Environment(\.effectiveReduceMotion) var reduceMotion
    /// The kind strip's selection lens slides between pills. The room strip stays per-pill:
    /// its pills span a pinned 全部 and a clipped ScrollView, where one lens would be cut off mid-flight.
    @Namespace var filterLens
    @Environment(\.effectiveReduceTransparency) var reduceTransparency
    /// Flips with the menu-bar window so the room strip re-centers on every open.
    @State var isPresented = false
    /// Re-centers the active room pill when the user taps an already-selected pill after scrolling.
    @State var roomScrollTrigger = 0
    @State var kindScrollTrigger = 0
    /// The kind-chip row stays hidden until the user taps the active 全部 pill again.
    @State var kindChipsRevealed = false
    /// Bumped when the first-run tip is closed, so the panel re-reads the stored flag.
    @State var firstRunTipRevision = 0
    /// Inline >8-device long-tail expansion in the All (`全部`) overview; resets on panel close.
    @State var isLongTailExpanded = false
    /// Bottom offline/unpowered drawer expansion; resets on panel close.
    @State var isOfflineDrawerExpanded = false
    /// Frozen habit/active ordering for the current open session so toggling a tile does not jump it away from the pointer.
    @State var prioritySnapshot: PanelPrioritySnapshot?
    /// Expansion ends on panel close, backend change, or an empty activity feed.
    @State var activitiesExpanded = false
    /// Measured by the transient surface; reset when that surface disappears.
    @State var transientStackHeight: CGFloat = 0
    let initialTransientExpanded: Bool

    /// Card sizes are remembered per page: a room id, or "all" for the overview.
    var layoutScope: String { store.selectedRoomId ?? "all" }
    /// #146: the panel's edit state lives in one shared mode, so the key monitor and every view read
    /// the same value. `isEditingLayout` stays the name the card/panel modifiers already use.
    var isEditingLayout: Bool { layoutUI.editMode == .deviceLayout }
    var isRoomOrdering: Bool { layoutUI.editMode == .roomOrder }
    /// Either edit mode: cards and room pills stop hit-testing while one is active.
    var isEditing: Bool { layoutUI.editMode != .none }
    @AppStorage(PanelHeight.storageKey) private var panelHeightRaw: String = PanelHeight.standard.rawValue
    @AppStorage(AppAppearance.storageKey) private var appearanceRaw: String = AppAppearance.system.rawValue
    public let store: HomeStore
    let panelLayout: PanelLayoutStore

    private static let panelWidth: CGFloat = 376
    private var panelHeight: CGFloat { (PanelHeight(rawValue: panelHeightRaw) ?? .standard).points }
    var activityViewportHeight: CGFloat { panelHeight / 2 }
    private var appearance: AppAppearance { AppAppearance(rawValue: appearanceRaw) ?? .system }
    /// The panel sets `panelRoot` on its own body, so it cannot read that environment back;
    /// resolve the effective scheme locally (#51).
    var effectiveScheme: ColorScheme { appearance.colorScheme ?? colorScheme }

    public init(
        store: HomeStore,
        initialActivitiesExpanded: Bool = false,
        initialTransientExpanded: Bool = false,
        initialOfflineExpanded: Bool = false
    ) {
        self.store = store
        self.panelLayout = PanelLayoutStore.shared(for: store.userDefaults)
        _activitiesExpanded = State(initialValue: initialActivitiesExpanded)
        _isOfflineDrawerExpanded = State(initialValue: initialOfflineExpanded)
        self.initialTransientExpanded = initialTransientExpanded
    }
    public var body: some View {
        let _ = (store.effectiveLanguage, store.selectedRoomId, store.rooms.count)
        return dashboardRoot
            .frame(width: Self.panelWidth, height: panelHeight)
            .onChange(of: panelHeightRaw) { _, _ in syncMenuBarWindowSize() }
            .onChange(of: store.assistantState) { _, state in handleAssistantState(state) }
            // #45: the only place that sees every error toast is the panel root.
            .onChange(of: store.toastNotice?.id) { _, _ in handleToastNotice() }
            // Frequently opened utility: show immediately, including keyboard invocation.
            .onReceive(NotificationCenter.default.publisher(for: MenuBarPanelController.didShowNotification)) { _ in
                Task { @MainActor in
                    await LaunchAtLoginCoordinator.live(store: store).refreshInBackground()
                }
                prioritySnapshot = .capture(from: store)
                isPresented = true
                // A warm reopen keeps this view alive, so scenes that loaded while hidden still get
                // the first-run unfold here.
                if quickDrawerState.applyFirstRunDefault(hasScenes: !store.scenes.isEmpty) {
                    store.refreshRecentSuggestions()
                }
                registerTransientUIHandlers()
            }
            .onAppear { handlePanelAppear() }
            .onDisappear { handlePanelDidHide() }
            .onReceive(NotificationCenter.default.publisher(for: MenuBarPanelController.didHideNotification)) { _ in
                handlePanelDidHide()
                activitiesExpanded = false
                isOfflineDrawerExpanded = false
                PanelConnectionDetailState.shared.dismiss(restoreFocus: false)
            }
            // Leaving search puts the caret back on the panel, so Esc closes it instead of resigning the field.
            .onChange(of: search.isSearching) { _, searching in handleSearching(searching) }
            .onChange(of: store.homeBackend) { _, _ in
                activitiesExpanded = false
                isLongTailExpanded = false
                isOfflineDrawerExpanded = false
                prioritySnapshot = .capture(from: store)
                PanelConnectionDetailState.shared.dismiss(restoreFocus: false)
            }
            .onChange(of: store.panelActivities.count) { _, _ in
                let ordinaryCount = ActivityStackPolicy.partition(activities: store.panelActivities, store: store).ordinary.count
                activitiesExpanded = ordinaryCount > 0 ? activitiesExpanded : false
            }
            // Scenes and recent items open with the field; make sure recents are fresh by then.
            .onChange(of: isSearchFieldFocused) { _, focused in handleSearchFocus(focused) }
            .transaction { if reduceMotion { $0.disablesAnimations = true } }
            .environment(\.isEditingLayout, isEditingLayout)
            .classicPanelRoot()
            .task {
                await store.checkForUpdatesIfNeeded()
            }
    }

    /// The dashboard plus the hooks that only react to state the panel itself owns. Kept out of
    /// `body` on purpose: one 30-modifier chain made CI's compiler give up with "unable to
    /// type-check this expression in reasonable time", so the chain is split in two.
    private var dashboardRoot: some View {
        let _ = (store.effectiveLanguage, store.selectedRoomId, store.rooms.count)
        return ZStack(alignment: .bottom) {
            if store.showsFullOnboardingGuide {
                OnboardingGuideView(store: store)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .transition(.opacity.combined(with: .scale(scale: 0.98)))
            } else {
                mainDashboard
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .transition(.opacity.combined(with: .scale(scale: 0.98)))
            }

            overlayNotifications

            groupPromptOverlay
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .onChange(of: deviceIdsFingerprint) { _, _ in pruneStalePrompts() }
                .onChange(of: localLightGroupIdsFingerprint) { _, _ in pruneStalePrompts() }

            if store.isShowingMiReauth {
                miReauthOverlay
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .transition(.opacity)
                    .zIndex(3)
            }
        }
        .onChange(of: activitiesExpanded) { _, expanded in
            PanelTransientUIState.shared.hasExpandedReminders = expanded
        }
        .onChange(of: isOfflineDrawerStateActive) { _, expanded in
            PanelTransientUIState.shared.hasExpandedOfflineDrawer = expanded
        }
        .onChange(of: store.favoriteOrder) { _, favOrder in
            guard !favOrder.isEmpty else { return }
            var order = currentOrder
            guard !order.isEmpty else { return }
            // Permute only the favorites the saved order already holds. A favorite that is not in
            // it yet (a card that appeared after the last drag) would otherwise take another
            // favorite's slot and push that card out of the saved order.
            let known = Set(order)
            let favorites = favOrder.filter(known.contains)
            let favSet = Set(favorites)
            var favIdx = 0
            for i in order.indices where favSet.contains(order[i]) {
                if favIdx < favorites.count {
                    order[i] = favorites[favIdx]
                    favIdx += 1
                }
            }
            if order != currentOrder {
                withAnimation(AppleMotion.resolve(.stack, reduceMotion: reduceMotion)) { panelLayout.setOrder(order) }
            }
        }
        .animation(AppleMotion.resolve(.surface, reduceMotion: reduceMotion), value: layoutUI.renamingDeviceId)
        .animation(AppleMotion.resolve(.surface, reduceMotion: reduceMotion), value: layoutUI.renamingRoomId)
        .animation(AppleMotion.resolve(.surface, reduceMotion: reduceMotion), value: layoutUI.editingLocalLightGroup)
        // #41: the context menu's "Edit Layout" replaces the 0.6 s long-press for keyboard/VoiceOver users.
        .onChange(of: layoutUI.isEditingLayoutRequested) { _, requested in
            guard requested else { return }
            layoutUI.isEditingLayoutRequested = false
            withAnimation(AppleMotion.resolve(.snappy, reduceMotion: reduceMotion)) {
                store.expandedDeviceId = nil
                layoutUI.beginDeviceLayoutEditing()
            }
        }
        // Room preferences survive a room disappearing; only the open prompt cannot.
        .onChange(of: roomIdsFingerprint) { _, _ in handleRoomIds(store.rooms.map(\.id)) }
        // Another home, account, or server brings another room set: a draft or open prompt must never cross that boundary.
        .onChange(of: homeContextSignature) { _, _ in handleHomeContextChange() }
        .onChange(of: hasVisibleOfflineDevices) { _, hasOffline in if !hasOffline { isOfflineDrawerExpanded = false } }
        // The saved key caught up with the commit (or something else rewrote it): drop the mirror.
        .onChange(of: roomOrderRaw) { _, _ in liveRoomOrder = nil }
        .onChange(of: kindOrderRaw) { _, _ in liveKindOrder = nil }
        .onChange(of: store.kindChips) { _, _ in
            if isRoomOrdering { layoutUI.updateKindOrderDraft(kinds: kindItems) { _ in } }
        }
    }

    // MARK: - Body hooks
    //
    // The handlers live here rather than inline: closures with control flow inside the panel's long
    // modifier chain are what pushed CI's type checker over its limit.

    private func handleAssistantState(_ state: AssistantState) {
        switch state {
        case .done:
            SoundFeedback.playSuccess()
        case .failed:
            SoundFeedback.playFailure()
        default:
            break
        }
    }

    private func handleToastNotice() {
        // #54: failures get an audible cue when the user opted into feedback sounds.
        if store.toastNotice?.isError == true {
            SoundFeedback.playFailure()
        }
    }

    private var hasVisibleOfflineDevices: Bool {
        let snapshot = store.panelDeviceSnapshot
        return snapshot.devices.contains { !$0.isOnline } || snapshot.groups.contains { !$0.isAvailable }
    }

    private var isOfflineDrawerStateActive: Bool {
        isOfflineDrawerExpanded && hasVisibleOfflineDevices
    }

    private func registerTransientUIHandlers() {
        PanelTransientUIState.shared.hasExpandedReminders = activitiesExpanded
        PanelTransientUIState.shared.hasExpandedOfflineDrawer = isOfflineDrawerStateActive
        PanelTransientUIState.shared.collapseRemindersHandler = {
            withAnimation(AppleMotion.resolve(.snappy, reduceMotion: reduceMotion)) {
                activitiesExpanded = false
            }
        }
        PanelTransientUIState.shared.collapseOfflineDrawerHandler = {
            withAnimation(AppleMotion.resolve(.reveal, reduceMotion: reduceMotion)) {
                isOfflineDrawerExpanded = false
            }
        }
    }

    private func handlePanelAppear() {
        syncMenuBarWindowSize()
        prioritySnapshot = .capture(from: store)
        isPresented = true
        quickDrawerState.applyFirstRunDefault(hasScenes: !store.scenes.isEmpty)
        if quickDrawerState.isExpanded {
            store.refreshRecentSuggestions()
        }
        registerTransientUIHandlers()
    }

    private func handlePanelDidHide() {
        isPresented = false
        pressTask?.cancel()
        pressTask = nil
        pressCancelled = false
        draggingId = nil
        dragLocation = nil
        lastSwapTarget = nil
        isLongTailExpanded = false
        isOfflineDrawerExpanded = false
        prioritySnapshot = nil
        layoutUI.dismissActivePrompt()
        search.end()
        isSearchFieldFocused = false
    }

    private struct HomeContextSignature: Equatable {
        let selectedMiHomeId: String?
        let homeBackend: HomeBackend
        let miAccountIds: [String]
        let serverURLString: String
    }

    private var homeContextSignature: HomeContextSignature {
        HomeContextSignature(
            selectedMiHomeId: store.selectedMiHomeId,
            homeBackend: store.homeBackend,
            miAccountIds: store.miAccounts.map(\.id),
            serverURLString: store.serverURLString
        )
    }

    private func handleHomeContextChange() {
        layoutUI.commitRoomOrderIfNeeded()
        layoutUI.dismissActivePrompt()
        isLongTailExpanded = false
        isOfflineDrawerExpanded = false
        prioritySnapshot = .capture(from: store)
    }

    private static func idsFingerprint<S: Sequence>(_ ids: S) -> Int where S.Element == String {
        var hasher = Hasher()
        for id in ids {
            hasher.combine(id)
        }
        return hasher.finalize()
    }

    private var deviceIdsFingerprint: Int {
        Self.idsFingerprint(store.devices.lazy.map(\.id))
    }

    private var localLightGroupIdsFingerprint: Int {
        Self.idsFingerprint(store.localLightGroups.lazy.map(\.id))
    }

    private var roomIdsFingerprint: Int {
        Self.idsFingerprint(store.rooms.lazy.map(\.id))
    }

    private func pruneStalePrompts() {
        if let snapshot = prioritySnapshot {
            prioritySnapshot = snapshot.freezingNewDevices(from: store)
        }
        layoutUI.pruneStalePrompts(
            deviceIds: Set(store.devices.map(\.id)),
            roomIds: Set(store.rooms.map(\.id)),
            localLightGroupIds: Set(store.localLightGroups.map(\.id))
        )
    }

    private func handleSearching(_ searching: Bool) {
        if searching {
            // Results replace the room strip; reordering underneath them would be invisible.
            layoutUI.commitRoomOrderIfNeeded()
        }
    }

    private func handleSearchFocus(_ focused: Bool) {
        if focused { store.refreshRecentSuggestions() }
    }

    private func handleRoomIds(_ ids: [String]) {
        if let rid = layoutUI.renamingRoomId, !ids.contains(rid) {
            layoutUI.renamingRoomId = nil
        }
        // A room arriving or leaving mid-session joins the list at the end / keeps its slot.
        if isRoomOrdering { layoutUI.updateRoomOrderDraft(rooms: store.rooms) { _ in } }
    }

    private func syncMenuBarWindowSize() {
        MenuBarPanelController.shared.updatePanelSize(width: Self.panelWidth, height: panelHeight)
    }

    // MARK: - Main Dashboard

    private var mainDashboard: some View {
        VStack(alignment: .leading, spacing: 0) {
            topHeroHeader
                .padding(.horizontal, ClassicDesign.Space.gutter)
                .padding(.top, ClassicDesign.Space.m)
                .padding(.bottom, ClassicDesign.Space.m)

            if !store.panelActivities.isEmpty {
                activityStack
                    .layoutPriority(activitiesExpanded ? 1 : 0)
                    .accessibilityIdentifier("panel-system-notice")
                    .padding(.horizontal, ClassicDesign.Space.gutter)
                    .padding(.bottom, 8)
            }

            if !isRoomOrdering {
                HStack(spacing: ClassicDesign.Space.s) {
                    omnibar
                    if hasQuickDrawerContent, !search.isSearching, !isEditing {
                        PanelQuickDrawerToggleButton(
                            isExpanded: quickDrawerState.isExpanded,
                            action: toggleQuickDrawer
                        )
                    }
                }
                .padding(.horizontal, ClassicDesign.Space.gutter)
                .padding(.bottom, ClassicDesign.Space.s)

                if showsQuickDrawer {
                    quickDrawer
                        .padding(.horizontal, ClassicDesign.Space.gutter)
                        .padding(.bottom, 8)
                        .transition(AppleMotion.drawerTransition(reduceMotion: reduceMotion))
                }

                if store.isShowingAssistantBar {
                    AssistantResponseArea(store: store)
                        .padding(.horizontal, ClassicDesign.Space.gutter)
                        .padding(.bottom, 8)
                        .transition(AppleMotion.drawerTransition(reduceMotion: reduceMotion))
                }
            }

            // While a search is open the results replace the room strip, so the empty-query layout
            // is untouched and results are not silently narrowed by the selected room.
            // #146: sorting keeps the room strip as a live preview, but drops the kind-filter row.
            if !search.isSearching {
                if isRoomOrdering {
                    if showsRoomStripPreview {
                        VStack(alignment: .leading, spacing: 6) {
                            roomFilterBar
                            // Ordering kinds previews the chip row under the strip instead.
                            if layoutUI.orderTarget == .kinds { kindFilterBar }
                        }
                        .padding(.horizontal, ClassicDesign.Space.gutter)
                        .padding(.bottom, 8)
                    }
                } else {
                    browsingFilters
                        .padding(.horizontal, ClassicDesign.Space.gutter)
                        .padding(.bottom, ClassicDesign.Space.s)
                }
            }

            Divider()
                .overlay(Color.primary.opacity(0.07))

            if isRoomOrdering {
                RoomOrderEditor(store: store)
                    .frame(maxHeight: .infinity)
            } else {
                deviceGrid
                    .frame(maxHeight: .infinity)
            }

            Divider()
                .overlay(Color.primary.opacity(0.07))

            footerBar
                .padding(.horizontal, ClassicDesign.Space.gutter)
                .padding(.vertical, ClassicDesign.Space.s)
        }
        .animation(AppleMotion.resolve(.snappy, reduceMotion: reduceMotion), value: store.isShowingAssistantBar)
        .animation(AppleMotion.resolve(.snappy, reduceMotion: reduceMotion), value: layoutUI.editMode)
        .animation(AppleMotion.resolve(.snappy, reduceMotion: reduceMotion), value: kindChipsRevealed)
        .animation(AppleMotion.resolve(.snappy, reduceMotion: reduceMotion), value: quickDrawerState.isExpanded)
        .onChange(of: roomScrollTrigger) { _, value in handleAllPillReselect(value) }
        .onChange(of: store.focusedDeviceId) { _, id in revealClassicDeviceIfNeeded(id) }
        .onChange(of: store.scenes.isEmpty) { _, isEmpty in
            guard isPresented, quickDrawerState.applyFirstRunDefault(hasScenes: !isEmpty) else { return }
            store.refreshRecentSuggestions()
        }
        .onChange(of: store.expandedDeviceId) { _, id in revealClassicDeviceIfNeeded(id) }
    }

    func revealClassicDeviceIfNeeded(_ deviceId: String?) {
        guard let deviceId, !isEditingLayout else { return }
        let built = buildPartitionedPageSections()
        if built.offlineDevices.contains(where: { $0.id == deviceId }), !isOfflineDrawerExpanded {
            withAnimation(AppleMotion.resolve(.snappy, reduceMotion: reduceMotion)) { isOfflineDrawerExpanded = true }
            return
        }
        let orderedOnline = built.sections.flatMap(\.devices)
        if orderedOnline.contains(where: { $0.id == deviceId }), !isLongTailExpanded {
            let unkeptSlice = PanelDeviceOrganizer.overviewSlice(
                orderedOnline: orderedOnline,
                listCut: store.listCut,
                isExpanded: isLongTailExpanded,
                keepingVisibleIds: [],
                pinnedIds: store.favoriteDeviceIds,
                slotSize: { tileSize($0).overviewSlotSize }
            )
            let layoutState = buildClassicDeviceLayoutState(from: built)
            let isInCurrentOverview = unkeptSlice.visible.contains(where: { $0.id == deviceId })
                && layoutState.sections.flatMap(\.devices).contains(where: { $0.id == deviceId })
            if !isInCurrentOverview {
                withAnimation(AppleMotion.resolve(.snappy, reduceMotion: reduceMotion)) { isLongTailExpanded = true }
            }
        }
    }

    /// Re-tapping the already-selected 全部 pill increments `roomScrollTrigger`. That second tap
    /// is the gesture that shows or hides the kind chips.
    private func handleAllPillReselect(_ value: Int) {
        guard value > 0, store.listCut == .all else { return }
        kindChipsRevealed.toggle()
    }

    private var showsHomeSummaryRow: Bool {
        store.showHomeSummaryRow && !search.isSearching && !isEditingLayout && !store.homeSummary.isEmpty
    }

    private var showsScrollPreface: Bool { showsHomeSummaryRow || showsFirstRunTip }

    private var showsFirstRunTip: Bool {
        _ = firstRunTipRevision
        return PanelFirstRunTipPolicy.isShown(
            dismissed: store.userDefaults.bool(forKey: PanelFirstRunTipPolicy.dismissedKey),
            hasDevices: !store.devices.isEmpty,
            backend: store.homeBackend,
            isSearching: search.isSearching,
            isEditing: isEditingLayout
        )
    }

    private var firstRunTipText: String {
        PanelFirstRunTipPolicy.text(
            hotkey: store.enableGlobalHotkey ? HotkeySettingsState.shared.shortcut.displayString : nil,
            commandExample: PanelSearch.commandExample(devices: store.devices)
        )
    }

    /// The toast the panel actually draws. A pinned blocked notice already carries the same
    /// message and Scan action, so #47's persistent expiry toast must not repeat it.
    var visibleToast: ToastNotice? {
        guard let toast = store.toastNotice else { return nil }
        guard !store.panelNoticeKinds.contains(where: { $0.repeats(toast) }) else { return nil }
        return toast
    }

    private var showsKindChips: Bool {
        ClassicKindChipRowPolicy.isShown(listCut: store.listCut, revealed: kindChipsRevealed)
    }

    private var browsingFilters: some View {
        VStack(alignment: .leading, spacing: ClassicDesign.Space.xs) {
            roomFilterBar
            if showsKindChips {
                kindFilterBar
            }
        }
    }

    @ViewBuilder
    private var scrollPreface: some View {
        VStack(alignment: .leading, spacing: ClassicDesign.Space.s) {
            if showsFirstRunTip {
                ClassicFirstRunTip(text: firstRunTipText) {
                    PanelFirstRunTipPolicy.dismiss(in: store.userDefaults)
                    withAnimation(AppleMotion.resolve(.snappy, reduceMotion: reduceMotion)) { firstRunTipRevision &+= 1 }
                }
                .transition(.opacity)
            }
            if showsHomeSummaryRow {
                HomeSummaryRowView(
                    summary: store.homeSummary,
                    activeListCut: store.listCut
                ) { capsule in
                    HomeSummaryCapsuleRouter.handleTap(
                        capsule,
                        store: store,
                        expandActivities: { activitiesExpanded = true },
                        scrollToDevice: { pendingScrollToDeviceId = $0 }
                    )
                }
            }
        }
        .padding(.bottom, ClassicDesign.Space.m)
    }


    /// The 460 pt panel gives the height to the list instead of a strip that duplicates it (§5.1).
    var showsRoomStripPreview: Bool { panelHeight > PanelHeight.compact.points }

    private var deviceGrid: some View {
        Group {
            ScrollViewReader { scrollProxy in
                let isSearching = search.isSearching
                let activeSearchResults = isSearching ? searchResults : []
                let layoutState = isSearching ? nil : classicDeviceLayoutState
                let quickIndex = classicQuickIndexOrder(layoutState: layoutState, searchResults: activeSearchResults)
                let quickIndexMap = quickIndex.badges
                ScrollView(.vertical, showsIndicators: false) {
                    VStack(alignment: .leading, spacing: 0) {
                        if showsScrollPreface {
                            scrollPreface
                        }
                        if isEditingLayout, !isSearching {
                            editModeLocalLightGroupBar
                                .padding(.bottom, ClassicDesign.Space.m)
                        }
                        VStack(alignment: .leading, spacing: ClassicDesign.Space.m) {
                            if isSearching {
                                searchResultsList(results: activeSearchResults)
                            } else if store.visibleDevices.isEmpty && store.visibleLocalLightGroups.isEmpty {
                                emptyStateView
                            } else if let layoutState {
                                ForEach(layoutState.sections) { section in
                                    if section.title != nil {
                                        groupHeader(section)
                                    }
                                    if !collapsedGroups.contains(collapseKey(section)) {
                                        deviceCollectionView(
                                            devices: section.devices,
                                            showRoomBadge: store.selectedRoomId == nil,
                                            quickIndexMap: quickIndexMap
                                        )
                                        .transition(.asymmetric(
                                            insertion: .opacity.combined(with: .offset(y: -8)),
                                            removal: .opacity.combined(with: .scale(scale: 0.97, anchor: .top))
                                        ))
                                    }
                                }

                                if layoutState.showsLongTailControl {
                                    PanelLongTailBar(
                                        hiddenCount: layoutState.hiddenOnlineCount,
                                        isExpanded: isLongTailExpanded,
                                        rooms: classicRoomBrowseOptions,
                                        onToggleExpand: {
                                            withAnimation(AppleMotion.resolve(.snappy, reduceMotion: reduceMotion)) {
                                                isLongTailExpanded.toggle()
                                            }
                                        },
                                        onSelectRoom: { roomId in
                                            selectRoom(roomId, animation: AppleMotion.resolve(.snappy, reduceMotion: reduceMotion))
                                        }
                                    )
                                    .transition(.opacity)
                                }

                                if !layoutState.offlineDevices.isEmpty {
                                    VStack(alignment: .leading, spacing: ClassicDesign.Space.s) {
                                        ClassicOfflineDrawerHeader(
                                            count: layoutState.offlineDevices.count,
                                            summary: PanelDeviceOrganizer.offlineStackSummary(
                                                devices: layoutState.offlineDevices,
                                                aliases: DeviceAliasPrefs.map(aliasesRaw)
                                            ),
                                            isExpanded: isOfflineDrawerExpanded
                                        ) {
                                            withAnimation(AppleMotion.resolve(.snappy, reduceMotion: reduceMotion)) {
                                                isOfflineDrawerExpanded.toggle()
                                            }
                                        }

                                        if isOfflineDrawerExpanded {
                                            deviceCollectionView(
                                                devices: layoutState.offlineDevices,
                                                showRoomBadge: store.selectedRoomId == nil,
                                                quickIndexMap: quickIndexMap,
                                                allowsLayoutEditing: false
                                            )
                                            .transition(.asymmetric(
                                                insertion: .opacity.combined(with: .offset(y: -8)),
                                                removal: .opacity.combined(with: .scale(scale: 0.97, anchor: .top))
                                            ))
                                        }
                                    }
                                }
                            }
                        }
                        .coordinateSpace(name: TileSpace.name)
                        // Cards stop hit-testing in edit mode; the container must still catch the press.
                        .contentShape(Rectangle())
                        .simultaneousGesture(tileDragGesture)
                        .onPreferenceChange(TileFramesKey.self) { frames in
                            if frames != tileFrames { tileFrames = frames }
                        }
                    }
                    .padding(.horizontal, ClassicDesign.Space.gutter)
                    .padding(.top, ClassicDesign.Space.m)
                    .padding(.bottom, max(ClassicDesign.Space.m, transientStackHeight + ClassicDesign.Space.s))
                }
                .onChange(of: pendingScrollToDeviceId) { _, targetId in
                    guard let targetId else { return }
                    pendingScrollToDeviceId = nil
                    Task { @MainActor in
                        try? await Task.sleep(for: .milliseconds(80))
                        withAnimation(AppleMotion.resolve(.snappy, reduceMotion: reduceMotion)) {
                            scrollProxy.scrollTo(targetId, anchor: .center)
                        }
                    }
                }
                .onAppear { PanelQuickIndexState.shared.register(quickIndex, theme: .classic) }
                .onChange(of: quickIndex) { _, next in PanelQuickIndexState.shared.register(next, theme: .classic) }
                .onDisappear { PanelQuickIndexState.shared.clear(theme: .classic) }
            }
        }
    }

    private func classicQuickIndexOrder(
        layoutState: ClassicDeviceLayoutState?,
        searchResults: [SmartDevice]
    ) -> PanelQuickIndexOrder {
        guard let layoutState else {
            return PanelQuickIndexOrder(deviceIds: searchResults.map(\.id))
        }
        var ids = layoutState.sections
            .filter { !collapsedGroups.contains(collapseKey($0)) }
            .flatMap { DeviceLayoutPrefs.apply(order: currentOrder, to: $0.devices) }
            .map(\.id)
        if isOfflineDrawerExpanded {
            ids.append(contentsOf: layoutState.offlineDevices.map(\.id))
        }
        return PanelQuickIndexOrder(deviceIds: ids)
    }

    // MARK: - Search (#60)

    /// Ranked results for the current query. While the bar is open but still empty, every searchable
    /// device is listed in the panel's own order, so opening search never reshuffles the page.
    private var searchResults: [SmartDevice] {
        search.results(store: store)
    }

    var hasQuickDrawerContent: Bool {
        PanelQuickDrawerPolicy.hasContent(
            showQuickActionsBar: store.showQuickActionsBar,
            hasScenes: !store.scenes.isEmpty,
            suggestionCount: store.assistantSuggestions.count
        )
    }

    /// Unified Quick Actions / Scenes and recent suggestions drawer; folded by default and
    /// remembered per user so the first screen stays at ≤3 stacked layers.
    private var showsQuickDrawer: Bool {
        PanelQuickDrawerPolicy.shouldShowDrawer(
            isExpanded: quickDrawerState.isExpanded,
            hasContent: hasQuickDrawerContent,
            isSearching: search.isSearching,
            isEditing: isEditing
        )
    }

    func toggleQuickDrawer() {
        withAnimation(AppleMotion.resolve(.snappy, reduceMotion: reduceMotion)) {
            let expanded = quickDrawerState.toggle()
            if expanded {
                store.refreshRecentSuggestions()
            }
        }
    }

    private var quickDrawer: some View {
        VStack(alignment: .leading, spacing: 7) {
            if store.showQuickActionsBar {
                quickActionsAndScenesBar
            }
            if !store.assistantSuggestions.isEmpty {
                AssistantSuggestionsRow(store: store)
            }
        }
        .tahoeHoverHitTarget()
        .accessibilityIdentifier("panel-quick-drawer")
    }

    /// The single input: typing filters devices, a sentence plus Return runs as a local command.
    private var omnibar: some View {
        let shape = RoundedRectangle(cornerRadius: DesignTokens.Radius.card, style: .continuous)
        return HStack(spacing: 4) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: DesignTokens.TypeSize.caption, weight: .semibold))
                .foregroundStyle(Color.secondary)
                .symbolEffect(.pulse, isActive: store.assistantState == .thinking && !reduceMotion)
                .padding(.trailing, 3)

            TextField(
                omnibarPlaceholder,
                text: Binding(
                    get: { search.query },
                    set: { search.query = $0 }
                )
            )
            .textFieldStyle(.plain)
            .font(.system(size: DesignTokens.TypeSize.body, weight: .medium))
            .focused($isSearchFieldFocused)
            .onSubmit { submitSearch() }
            .onChange(of: isSearchFieldFocused) { _, focused in
                search.isFieldFocused = focused
                if focused { search.placeCaretAtEndIfNeeded(in: NSApp.keyWindow?.firstResponder) }
            }

            if !search.query.isEmpty {
                Text(searchCountLabel)
                    .font(.system(size: DesignTokens.TypeSize.caption, weight: .semibold))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)

                Button {
                    withAnimation(AppleMotion.resolve(.snappy, reduceMotion: reduceMotion)) { search.query = "" }
                    focusInput()
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: DesignTokens.TypeSize.caption, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: DesignTokens.minHitTarget, height: DesignTokens.minHitTarget)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text(L10n.tr("清空输入", "Clear input")))
                .panelHelp(L10n.tr("清空输入", "Clear input"))
            }

            if store.assistantState == .thinking {
                ProgressView()
                    .controlSize(.small)
                    .scaleEffect(0.7)
                    .frame(width: DesignTokens.minHitTarget, height: DesignTokens.minHitTarget)
            }
        }
        .padding(.leading, 10)
        .padding(.trailing, 4)
        .padding(.vertical, 2)
        .frame(minHeight: 32)
        .classicAdaptiveGlass(in: shape, interactive: true)
        .overlay(
            shape.strokeBorder(
                Color.accentColor.opacity(isSearchFieldFocused ? 0.55 : 0.16),
                lineWidth: DesignTokens.hairline
            )
        )
        .onChange(of: search.focusRequest) { _, _ in focusInput() }
        .onChange(of: store.assistantFocusRequest) { _, _ in focusInput() }
        .onAppear {
            if search.focusRequest > 0 {
                focusInput()
            }
        }
        .accessibilityElement(children: .contain)
        .panelHelp(L10n.tr(
            "打字过滤设备，只有一台匹配或用 ↑↓ 选中后回车开关；整句话（如「书房灯月光模式」）回车按本机口令执行。⌘F 聚焦，→ 展开，Esc 清空，再按 Esc 关闭面板",
            "Type to filter devices; Return toggles a single match or the one picked with ↑↓. A whole sentence runs as a local command. ⌘F focuses, → expands, Esc clears, then closes"
        ))
    }

    private func focusInput() {
        MenuBarPanelController.shared.activateForTextInputIfNeeded()
        Task { @MainActor in isSearchFieldFocused = true }
    }

    private var omnibarPlaceholder: String {
        let example = PanelSearch.commandExample(devices: store.devices)
        return L10n.tr("搜索设备，或试试「\(example)」", "Search devices, or try “\(example)”")
    }

    private var searchCountLabel: String {
        let count = searchResults.count
        return count == 1 ? L10n.tr("1 台", "1 device") : L10n.tr("\(count) 台", "\(count) devices")
    }

    /// Return inside the field: same rules as the global key monitor (`PanelSearch.action`).
    private func submitSearch() {
        let results = searchResults
        let context = PanelSearchKeyboard.searchContext(state: search, store: store, results: results)
        switch PanelSearch.action(for: PanelSearchKey(kind: .return), context: context) {
        case .toggleSelection:
            if let device = search.selected(in: results) { toggleSearchResult(device) }
        case .runCommand:
            PanelSearchKeyboard.runCommand(search.query, store: store, state: search)
        case .selectBestMatch:
            search.selectBestMatch(in: results)
        default:
            break
        }
    }

    private func toggleSearchResult(_ device: SmartDevice) {
        let write = withAnimation(AppleMotion.resolve(.snappy, reduceMotion: reduceMotion)) { store.togglePrimary(device) }
        SoundFeedback.playSuccess(after: write)
    }

    @ViewBuilder
    private func searchResultsList(results: [SmartDevice]) -> some View {
        if results.isEmpty {
            VStack(spacing: 7) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: DesignTokens.TypeSize.reading))
                    .foregroundStyle(.secondary)
                Text(L10n.tr("没有匹配的设备", "No matching devices"))
                    .font(.system(size: DesignTokens.TypeSize.body, weight: .semibold))
                    .foregroundStyle(.primary)
                if !search.isExplicitSelection,
                   PanelSearch.kind(of: search.query, devices: store.devices, scenes: store.scenes) == .command {
                    Text(L10n.tr("回车按本机口令执行", "Press Return to run this as a local command"))
                        .font(.system(size: DesignTokens.TypeSize.caption))
                        .foregroundStyle(.secondary)
                } else {
                    let example = PanelSearch.commandExample(devices: store.devices)
                    Text(search.query.isEmpty
                        ? L10n.tr("输入设备名、房间或拼音首字母", "Type a device, room or pinyin initials")
                        : L10n.tr(
                            "试试房间名「书房」、首字母「sfd」，或口令「\(example)」",
                            "Try a room (书房), initials (sfd), or a command like “\(example)”"
                        ))
                        .font(.system(size: DesignTokens.TypeSize.caption))
                        .foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 30)
        } else {
            let quickIndexMap = Dictionary(
                uniqueKeysWithValues: results.prefix(9).enumerated().map { ($1.id, $0 + 1) }
            )
            VStack(alignment: .leading, spacing: 7) {
                HStack(spacing: ClassicDesign.Space.xs) {
                    Text(L10n.tr("搜索结果", "Results"))
                        .font(.system(size: DesignTokens.TypeSize.caption, weight: .semibold))
                        .foregroundStyle(.secondary)
                    Spacer(minLength: 0)
                    // Return toggles only a single or picked match, so several matches say how to pick.
                    if search.isExplicitSelection, search.selected(in: results) == nil {
                        Text(L10n.tr("设备已移出结果，回车重新选择", "Device no longer listed. Return to pick again."))
                            .font(.system(size: DesignTokens.TypeSize.caption))
                            .foregroundStyle(ClassicDesign.secondaryInk)
                            .lineLimit(1)
                    } else if results.count > 1 {
                        Text(L10n.tr("↑↓ 选择，回车开关", "↑↓ to pick, Return to toggle"))
                            .font(.system(size: DesignTokens.TypeSize.caption))
                            .foregroundStyle(ClassicDesign.secondaryInk)
                            .lineLimit(1)
                    }
                }
                .padding(.leading, 3)

                // The highlight is the keyboard selection, drawn as the card's own focus ring would be.
                deviceCollectionView(
                    devices: results,
                    showRoomBadge: true,
                    quickIndexMap: quickIndexMap,
                    highlightId: search.selected(in: results)?.id,
                    sortByUserOrder: false
                )
            }
        }
    }

}

