import AppKit
import Carbon
import Foundation
import PreferencesTestSupport
import StateTestSupport
import SwiftUI
import Testing
@testable import MijiaCore
@testable import MenuBarMijiaApp

@MainActor
@Suite("Local Light Group UI Presentation, Validation & Routing", .serialized)
struct LocalLightGroupUITests {
    private func makeLight(
        _ id: String,
        name: String,
        roomId: String = "living",
        roomName: String = "客厅",
        isOnline: Bool = true,
        isOn: Bool = false,
        brightness: Int? = 60,
        colorTemp: Int? = 4000,
        minKelvin: Int = 2700,
        maxKelvin: Int = 6500,
        brightnessWritable: Bool = true,
        colorWritable: Bool = true
    ) -> SmartDevice {
        SmartDevice(
            id: id,
            name: name,
            roomId: roomId,
            roomName: roomName,
            model: "yeelink.light.ceiling22",
            isOnline: isOnline,
            kind: .light(LightSpec(
                entityId: "light.\(id)",
                isOn: isOn,
                brightnessPercent: brightness,
                colorTempKelvin: colorTemp,
                minKelvin: minKelvin,
                maxKelvin: maxKelvin,
                powerWritable: true,
                brightnessWritable: brightnessWritable,
                colorWritable: colorWritable
            ))
        )
    }

    private func makeStore(
        devices: [SmartDevice],
        rooms: [RoomArea] = [
            RoomArea(id: "living", name: "客厅", sortOrder: 0),
            RoomArea(id: "bedroom", name: "卧室", sortOrder: 1),
        ]
    ) async throws -> (HomeStore, MockHomeProvider, InMemoryUserDefaults) {
        let defaults = InMemoryUserDefaults()
        let mock = MockHomeProvider(snapshot: SynthesizedHome(rooms: rooms, devices: devices))
        let store = HomeStore(provider: mock, defaults: defaults)
        try await store.waitForTestSnapshot()
        store.toastAutoDismissInterval = nil
        return (store, mock, defaults)
    }

    @Test("Group card follows split-tile light contract when online and unavailable contract when all offline")
    func cardContractAndPrimaryRouting() async throws {
        let l1 = makeLight("l1", name: "主灯", isOn: true, brightness: 50, minKelvin: 2700, maxKelvin: 6500)
        let l2 = makeLight("l2", name: "射灯", isOn: false, brightness: 80, minKelvin: 3000, maxKelvin: 5000)
        let (store, mock, _) = try await makeStore(devices: [l1, l2])
        let group = try store.createLocalLightGroup(name: "客厅灯组", memberIds: [l1.id, l2.id]).get()

        let onlineCard = store.localLightGroupCardDevice(for: group)
        #expect(onlineCard.isLocalLightGroup)
        #expect(!ClassicDeviceCardView.showsAllOffMenuOption(for: onlineCard))
        #expect(DeviceTileActionLayout.resolve(for: onlineCard, store: store) == .split(primary: .togglePower))

        // Tap name / adjust expands the group drawer.
        DeviceTileActionLayout.performAdjust(for: onlineCard, store: store)
        #expect(store.expandedDeviceId == group.id)

        // Tap icon / primary toggles the group power through toggleLocalLightGroupPower (turning off only l1).
        let toggleTask = DeviceTileActionLayout.performPrimary(for: onlineCard, store: store)
        store.pauseUndoBannerCountdown()
        #expect(await toggleTask?.value == true)
        #expect(await mock.executedCommands == [.setLightPower(entityId: "light.l1", isOn: false)])

        // All members offline -> readOnly / unavailable; primary & adjust are no-ops.
        await mock.updateSnapshot(SynthesizedHome(
            rooms: [RoomArea(id: "living", name: "客厅", sortOrder: 0)],
            devices: [
                makeLight("l1", name: "主灯", isOnline: false, isOn: false),
                makeLight("l2", name: "射灯", isOnline: false, isOn: false),
            ]
        ))
        try await awaitState {
            !store.localLightGroupState(for: group).isAvailable
        }
        let offlineCard = store.localLightGroupCardDevice(for: group)
        #expect(!offlineCard.isOnline)
        #expect(DeviceTileActionLayout.resolve(for: offlineCard, store: store) == .readOnly)
        #expect(DeviceTileActionLayout.performPrimary(for: offlineCard, store: store) == nil)
        DeviceTileActionLayout.performAdjust(for: offlineCard, store: store)
        #expect(store.expandedDeviceId == nil)
    }

    @Test("Panel sections, favorites, moveFavorite, custom order, tile size and quick index support local light groups")
    func panelGridFavoritesOrderTileSizeAndQuickIndex() async throws {
        let l1 = makeLight("l1", name: "主灯", isOn: true)
        let l2 = makeLight("l2", name: "台灯", isOn: false)
        let l3 = makeLight("l3", name: "卧室灯", roomId: "bedroom", roomName: "卧室", isOn: false)
        let (store, mock, defaults) = try await makeStore(devices: [l1, l2, l3])
        let group = try store.createLocalLightGroup(name: "客厅灯组", memberIds: [l1.id, l2.id]).get()

        let panel = ClassicControlCenterPanel(store: store)
        let built = panel.buildPartitionedPageSections()
        let renderedIds = built.sections.flatMap(\.devices).map(\.id)
        #expect(renderedIds.contains(group.id))
        #expect(!renderedIds.contains(l1.id), "hideMembers folds l1 behind the group card")
        #expect(!renderedIds.contains(l2.id), "hideMembers folds l2 behind the group card")
        #expect(renderedIds.contains(l3.id))

        // Favorites & moveFavorite include local light groups.
        store.favoriteDeviceIds = []
        store.favoriteOrder = []
        store.toggleFavorite(l3.id)
        store.toggleFavorite(group.id)
        #expect(store.favoriteOrder == [l3.id, group.id])
        store.moveFavorite(deviceId: group.id, direction: -1)
        #expect(store.favoriteOrder == [group.id, l3.id])
        let favSection = panel.buildPartitionedPageSections().sections.first { $0.id == "fav" }
        #expect(favSection?.devices.map(\.id) == [group.id, l3.id])

        // Per-id tile size & custom order work through PanelLayoutStore.
        let layoutStore = PanelLayoutStore.shared(for: defaults)
        layoutStore.setSize(.full, of: group.id, scope: "all")
        #expect(panel.tileSize(store.localLightGroupCardDevice(for: group)) == .full)
        layoutStore.setOrder([l3.id, group.id])
        let reorderedFavs = panel.buildPartitionedPageSections().sections.first { $0.id == "fav" }
        #expect(reorderedFavs?.devices.map(\.id) == [l3.id, group.id])

        // Quick-index digit dispatches to toggleLocalLightGroupPower when badge maps to a group.
        PanelQuickIndexState.shared.register(PanelQuickIndexOrder(deviceIds: [group.id, l3.id]), theme: .classic)
        defer { PanelQuickIndexState.shared.clear(theme: .classic) }
        PanelQuickIndexState.shared.select(1, store: store, theme: .classic)
        store.pauseUndoBannerCountdown()
        try await awaitState {
            store.undoBanner?.attemptedDeviceIds?.contains(l1.id) == true
        }
        #expect(await mock.executedCommands.contains(.setLightPower(entityId: "light.l1", isOn: false)))

        // Priority snapshot captures active state for local light groups too.
        let priority = PanelPrioritySnapshot.capture(from: store)
        #expect(priority.activeByDeviceId[group.id] != nil)
    }

    @Test("Accessibility labels and missing/ineligible membership notes localize across zh-Hans, en, and zh-Hant")
    func accessibilityAndMembershipNotesLocalized() {
        let l1 = makeLight("l1", name: "主灯", isOn: true)
        let l2 = makeLight("l2", name: "台灯", isOn: false)
        let group = LocalLightGroup(name: "客厅灯组", memberIds: [l1.id, l2.id, "missing_1"])
        let state = LocalLightGroupState.resolve(group: group, devices: [l1, l2], markedLightIds: [])
        let card = state.makeCardDevice()
        let offlineGroup = LocalLightGroup(name: "离线组", memberIds: [l1.id, l2.id])
        let offlineState = LocalLightGroupState.resolve(
            group: offlineGroup,
            devices: [
                makeLight("l1", name: "主灯", isOnline: false),
                makeLight("l2", name: "台灯", isOnline: false),
            ],
            markedLightIds: []
        )

        L10n.$overrideLanguage.withValue(.zhHans) {
            #expect(LocalLightGroupPresentation.cardAccessibilitySummary(for: card, state: state, readout: .live) == "客厅灯组，灯组，1/2 开启")
            #expect(LocalLightGroupPresentation.cardAccessibilitySummary(for: card, state: state, readout: .waiting) == "客厅灯组，灯组，等待中")
            #expect(LocalLightGroupPresentation.cardAccessibilitySummary(for: card, state: state, readout: .possiblyStale) == "客厅灯组，灯组，可能过期")
            #expect(LocalLightGroupPresentation.cardAccessibilitySummary(for: offlineState.makeCardDevice(), state: offlineState, readout: .live) == "离线组，灯组，全部离线，不可用")
            #expect(LocalLightGroupPresentation.brightnessSliderAccessibilityLabel(groupName: "客厅灯组") == "客厅灯组亮度")
            #expect(LocalLightGroupPresentation.colorTempSliderAccessibilityLabel(groupName: "客厅灯组") == "客厅灯组色温")
            #expect(LocalLightGroupPresentation.memberToggleAccessibilityLabel(name: "主灯", isOnline: true, isOn: true) == "主灯，已开启")
            #expect(LocalLightGroupPresentation.memberToggleAccessibilityLabel(name: "台灯", isOnline: true, isOn: false) == "台灯，已关闭")
            #expect(LocalLightGroupPresentation.memberToggleAccessibilityLabel(name: "灯带", isOnline: false, isOn: false) == "灯带，离线")
            #expect(LocalLightGroupPresentation.membershipNote(missingCount: 0, ineligibleCount: 0) == nil)
            #expect(LocalLightGroupPresentation.membershipNote(missingCount: 1, ineligibleCount: 0) == "1 盏成员暂未同步")
            #expect(LocalLightGroupPresentation.membershipNote(missingCount: 2, ineligibleCount: 1) == "2 盏成员暂未同步；1 个成员当前不可控（可能已撤销标灯）")
        }

        L10n.$overrideLanguage.withValue(.en) {
            #expect(LocalLightGroupPresentation.cardAccessibilitySummary(for: card, state: state, readout: .live) == "客厅灯组, light group, 1/2 On")
            #expect(LocalLightGroupPresentation.cardAccessibilitySummary(for: offlineState.makeCardDevice(), state: offlineState, readout: .live) == "离线组, light group, all offline, unavailable")
            #expect(LocalLightGroupPresentation.brightnessSliderAccessibilityLabel(groupName: "Living") == "Living brightness")
            #expect(LocalLightGroupPresentation.colorTempSliderAccessibilityLabel(groupName: "Living") == "Living color temperature")
            #expect(LocalLightGroupPresentation.memberToggleAccessibilityLabel(name: "Lamp", isOnline: true, isOn: true) == "Lamp, on")
            #expect(LocalLightGroupPresentation.membershipNote(missingCount: 1, ineligibleCount: 2) == "1 member not currently synced; 2 members currently ineligible (light marks may be revoked)")
        }

        L10n.$overrideLanguage.withValue(.zhHant) {
            #expect(LocalLightGroupPresentation.cardAccessibilitySummary(for: card, state: state, readout: .live) == "客厅灯组，燈組，1/2 開啟")
            #expect(LocalLightGroupPresentation.cardAccessibilitySummary(for: offlineState.makeCardDevice(), state: offlineState, readout: .live) == "离线组，燈組，全部離線，不可用")
            #expect(LocalLightGroupPresentation.colorTempSliderAccessibilityLabel(groupName: "客廳") == "客廳色溫")
            #expect(LocalLightGroupPresentation.memberToggleAccessibilityLabel(name: "主燈", isOnline: true, isOn: true) == "主燈，已開啟")
            #expect(LocalLightGroupPresentation.membershipNote(missingCount: 1, ineligibleCount: 1) == "1 盞成員暫未同步；1 個成員目前不可控（可能已撤銷標燈）")
        }
    }

    @Test("Editor validation messages cover every core error across zh-Hans, en, and zh-Hant")
    func editorValidationMessages() {
        let allErrors: [LocalLightGroupValidationError] = [
            .emptyName,
            .tooFewMembers(min: 2),
            .tooManyMembers(max: 12),
            .ineligibleMember(deviceId: "fan_1"),
            .unknownMember(deviceId: "gone_1"),
            .groupNotFound(id: "localgroup:old"),
        ]

        L10n.$overrideLanguage.withValue(.zhHans) {
            let messages = allErrors.map(LocalLightGroupPresentation.validationMessage(for:))
            #expect(messages == [
                "请输入灯组名称",
                "请至少选择 2 盏灯",
                "最多选择 12 盏灯",
                "包含不支持加入灯组的设备",
                "所选设备已不存在，请重新选择",
                "该灯组已被删除",
            ])
        }

        L10n.$overrideLanguage.withValue(.en) {
            let messages = allErrors.map(LocalLightGroupPresentation.validationMessage(for:))
            #expect(messages == [
                "Enter a name for this light group",
                "Select at least 2 lights",
                "Select at most 12 lights",
                "Includes a device that cannot join a light group",
                "A selected device is no longer available; please reselect",
                "This light group no longer exists",
            ])
        }

        L10n.$overrideLanguage.withValue(.zhHant) {
            let messages = allErrors.map(LocalLightGroupPresentation.validationMessage(for:))
            #expect(messages == [
                "請輸入燈組名稱",
                "請至少選擇 2 盞燈",
                "最多選擇 12 盞燈",
                "包含不支援加入燈組的裝置",
                "所選裝置已不存在，請重新選擇",
                "該燈組已被刪除",
            ])
        }
    }

    @Test("Editor groups eligible lights by room preserving order, aliases, and unassigned fallback")
    func groupedEligibleMembersByRoom() {
        let l1 = makeLight("l1", name: "客厅吸顶灯", roomId: "living", roomName: "客厅")
        let l2 = makeLight("l2", name: "客厅射灯", roomId: "living", roomName: "客厅")
        let l3 = makeLight("l3", name: "床头灯", roomId: "bedroom", roomName: "卧室")
        let l4 = makeLight("l4", name: "氛围灯带", roomId: "", roomName: "")

        let zhSections = L10n.$overrideLanguage.withValue(.zhHans) {
            LocalLightGroupPresentation.groupedEligibleMembers(
                [l1, l2, l3, l4],
                roomAliases: ["living": "大客厅"]
            )
        }
        #expect(zhSections.map(\.id) == ["living", "bedroom", "__unassigned__"])
        #expect(zhSections.map(\.title) == ["大客厅", "卧室", "未分配房间"])
        #expect(zhSections[0].devices.map(\.id) == ["l1", "l2"])
        #expect(zhSections[1].devices.map(\.id) == ["l3"])
        #expect(zhSections[2].devices.map(\.id) == ["l4"])

        let enSections = L10n.$overrideLanguage.withValue(.en) {
            LocalLightGroupPresentation.groupedEligibleMembers([l3, l4])
        }
        #expect(enSections.map(\.title) == ["Bedroom", "Unassigned"])
    }

    @Test("Editor prompt lifecycle integrates with LayoutUIState and PanelKeyRouter")
    func editorPromptLifecycleAndKeys() {
        let layout = LayoutUIState.shared
        defer { layout.resetForTesting() }

        layout.resetForTesting()
        #expect(!layout.hasActivePrompt)

        layout.editingLocalLightGroup = .edit("localgroup:abc")
        #expect(layout.hasActivePrompt)

        // While editor prompt is open, Esc dismisses it and Space/digits pass through without hitting cards.
        let ctx = PanelKeyRouter.Context(isPanelWindow: true, hasActivePrompt: true)
        #expect(PanelKeyRouter.beforeSearch(.init(code: kVK_Escape), ctx) == .dismissPrompt)
        #expect(PanelKeyRouter.afterSearch(.init(code: kVK_Space), ctx) == .passThrough)
        #expect(PanelKeyRouter.afterSearch(.init(code: kVK_ANSI_1, characters: "1"), ctx) == .passThrough)

        // Pruning drops stale .edit when the group vanishes, but keeps .create open.
        layout.pruneStalePrompts(deviceIds: [], roomIds: [], localLightGroupIds: [])
        #expect(layout.editingLocalLightGroup == nil)

        layout.editingLocalLightGroup = .create()
        layout.pruneStalePrompts(deviceIds: [], roomIds: [], localLightGroupIds: [])
        #expect(layout.editingLocalLightGroup == .create())
        #expect(layout.dismissActivePrompt())
        #expect(!layout.hasActivePrompt)
    }

    @Test("Group card, expanded drawer, and editor sheet render cleanly in light and dark appearances")
    func rendersCardDrawerAndEditorInLightAndDark() async throws {
        let l1 = makeLight("l1", name: "客厅吸顶灯", isOn: true, brightness: 75, colorTemp: 4200, minKelvin: 2700, maxKelvin: 6500)
        let l2 = makeLight("l2", name: "氛围灯带", isOn: false, brightness: 40, colorTemp: 3500, minKelvin: 3000, maxKelvin: 5000)
        let l3 = makeLight("l3", name: "卧室床头灯", roomId: "bedroom", roomName: "卧室", isOnline: false, isOn: false)
        let (store, _, _) = try await makeStore(devices: [l1, l2, l3])
        let group = try store.createLocalLightGroup(name: "客厅灯组", memberIds: [l1.id, l2.id, l3.id]).get()
        store.expandedDeviceId = group.id
        let card = store.localLightGroupCardDevice(for: group)
        let outDir = ProcessInfo.processInfo.environment["LOCAL_GROUP_PREVIEW_DIR"]

        for (schemeName, scheme) in [("light", ColorScheme.light), ("dark", ColorScheme.dark)] {
            let expanded = ClassicDeviceCardView(device: card, store: store, showRoomBadge: true)
                .padding(12)
                .frame(width: 376)
                .classicPanelRoot()
                .environment(\.colorScheme, scheme)
                .environment(\.reduceMotionOverride, true)
                .environment(\.reduceTransparencyOverride, true)
            let drawerPNG = try renderPNG(expanded, size: CGSize(width: 376, height: 320), scheme: scheme)
            #expect(!drawerPNG.isEmpty)

            let editor = ClassicLocalLightGroupEditorSheet(store: store, target: .edit(group.id), inPanel: true) {}
                .padding(16)
                .frame(width: 376, height: 500)
                .classicPanelRoot()
                .environment(\.colorScheme, scheme)
                .environment(\.reduceMotionOverride, true)
                .environment(\.reduceTransparencyOverride, true)
            let editorPNG = try renderPNG(editor, size: CGSize(width: 376, height: 500), scheme: scheme)
            #expect(!editorPNG.isEmpty)

            if let outDir {
                let dirURL = URL(fileURLWithPath: outDir, isDirectory: true)
                try FileManager.default.createDirectory(at: dirURL, withIntermediateDirectories: true)
                try drawerPNG.write(to: dirURL.appendingPathComponent("drawer-\(schemeName).png"))
                try editorPNG.write(to: dirURL.appendingPathComponent("editor-\(schemeName).png"))
            }
        }
    }

    private func renderPNG<V: View>(_ view: V, size: CGSize, scheme: ColorScheme) throws -> Data {
        _ = NSApplication.shared
        let hosting = NSHostingView(rootView: view.focusEffectDisabled())
        hosting.frame = NSRect(origin: .zero, size: size)
        let window = SnapshotWindow.make(size: size)
        window.appearance = NSAppearance(named: scheme == .dark ? .darkAqua : .aqua)
        window.contentView = hosting
        defer {
            window.contentView = nil
            window.orderOut(nil)
        }
        let bitmap = try #require(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: Int(size.width), pixelsHigh: Int(size.height),
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        ))
        bitmap.size = size
        SnapshotWindow.prepareForCapture(window)
        hosting.cacheDisplay(in: hosting.bounds, to: bitmap)
        return try #require(bitmap.representation(using: .png, properties: [:]))
    }
}
