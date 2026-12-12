import Foundation
import PreferencesTestSupport
import StateTestSupport
import Testing
@testable import MijiaCore

@MainActor
struct LocalLightGroupTests {
    private func makeLight(
        _ id: String,
        name: String,
        entityId: String? = nil,
        roomId: String = "living",
        roomName: String = "客厅",
        model: String = "yeelink.light.ceiling22",
        isOnline: Bool = true,
        isOn: Bool = false,
        brightness: Int? = 60,
        colorTemp: Int? = 4000,
        minKelvin: Int = 2700,
        maxKelvin: Int = 6500,
        currentEffect: String? = nil,
        availableEffects: [String] = [],
        powerWritable: Bool = true,
        brightnessWritable: Bool = true,
        colorWritable: Bool = true,
        accountId: String? = nil
    ) -> SmartDevice {
        SmartDevice(
            id: id,
            name: name,
            roomId: roomId,
            roomName: roomName,
            model: model,
            isOnline: isOnline,
            kind: .light(LightSpec(
                entityId: entityId ?? "light.\(id)",
                isOn: isOn,
                brightnessPercent: brightness,
                colorTempKelvin: colorTemp,
                minKelvin: minKelvin,
                maxKelvin: maxKelvin,
                currentEffect: currentEffect,
                availableEffects: availableEffects,
                powerWritable: powerWritable,
                brightnessWritable: brightnessWritable,
                colorWritable: colorWritable
            )),
            accountId: accountId
        )
    }

    private func makeWallSwitch(
        _ id: String,
        name: String = "玄关开关",
        entityId: String? = nil,
        roomId: String = "living",
        roomName: String = "客厅",
        model: String = "lumi.switch.b2nacn02",
        isOnline: Bool = true,
        isOn: Bool = false,
        powerWritable: Bool = true
    ) -> SmartDevice {
        SmartDevice(
            id: id,
            name: name,
            roomId: roomId,
            roomName: roomName,
            model: model,
            isOnline: isOnline,
            kind: .plug(PlugSpec(
                switchEntityId: entityId ?? "switch.\(id)",
                isOn: isOn,
                powerWritable: powerWritable
            ))
        )
    }

    private func makeStore(
        devices: [SmartDevice],
        rooms: [RoomArea] = [
            RoomArea(id: "living", name: "客厅", sortOrder: 1),
            RoomArea(id: "bedroom", name: "卧室", sortOrder: 2),
        ],
        defaults: InMemoryUserDefaults = InMemoryUserDefaults()
    ) async throws -> (HomeStore, MockHomeProvider, InMemoryUserDefaults) {
        let mock = MockHomeProvider(snapshot: SynthesizedHome(rooms: rooms, devices: devices))
        let store = HomeStore(provider: mock, defaults: defaults)
        try await store.waitForTestSnapshot()
        store.toastAutoDismissInterval = nil
        return (store, mock, defaults)
    }

    // MARK: - Eligibility & CRUD Validation

    @Test("Panel groups share a snapshot, preserving member order and updating after a device disappears")
    func panelGroupSnapshot() async throws {
        let lights = ["a", "b", "c"].map { makeLight($0, name: $0) }
        let (store, _, _) = try await makeStore(devices: lights)
        store.localLightGroups = [
            LocalLightGroup(name: "First", memberIds: ["b", "a"]),
            LocalLightGroup(name: "Second", memberIds: ["b", "c"], hideMembers: false)
        ]
        let snapshot = store.panelDeviceSnapshot
        #expect(snapshot.groups.map { $0.members.map(\.id) } == [["b", "a"], ["b", "c"]])
        #expect(snapshot.devices.map(\.id) == ["c"])
        store.devices.removeAll { $0.id == "b" }
        #expect(store.panelDeviceSnapshot.groups.map(\.missingMemberIds) == [["b"], ["b"]])
    }

    @Test("Validation enforces 2-12 eligible members (lights + marked wall switches) and rejects everything else")
    func eligibilityAndValidation() async throws {
        let l1 = makeLight("mi_l1", name: "米家吸顶灯", entityId: "miot:mi_l1:2", accountId: "acc1")
        let l2 = makeLight("ha_l2", name: "HA 台灯", entityId: "light.ha_l2", roomId: "bedroom", roomName: "卧室")
        let wallMarked = makeWallSwitch("sw_marked", name: "玄关按键", entityId: "miot:sw_marked:2")
        let wallUnmarked = makeWallSwitch("sw_unmarked", name: "走廊按键", entityId: "miot:sw_unmarked:2")
        let smartPlug = makeWallSwitch("plug_1", name: "书房插座", model: "cuco.plug.cp1")
        let namedLightSwitch = makeWallSwitch("sw_named", name: "过道灯", entityId: "miot:sw_named:2")
        let namedLightPlug = makeWallSwitch("plug_named", name: "台灯插座灯", model: "cuco.plug.cp1")
        let fan = SmartDevice(
            id: "fan_1", name: "风扇", roomId: "living", roomName: "客厅",
            model: "dmaker.fan.p18", isOnline: true,
            kind: .fan(FanSpec(entityId: "fan.1", isOn: false))
        )
        let cover = SmartDevice(
            id: "cover_1", name: "窗帘", roomId: "living", roomName: "客厅",
            model: "lumi.curtain.hagl04", isOnline: true,
            kind: .cover(CoverSpec(entityId: "cover.1", subtype: .curtain, positionPercent: 50))
        )
        let extraLights = (3...13).map { makeLight("l_\($0)", name: "灯\($0)") }

        let (store, _, defaults) = try await makeStore(
            devices: [l1, l2, wallMarked, wallUnmarked, smartPlug, namedLightSwitch, namedLightPlug, fan, cover] + extraLights
        )
        store.markSwitchAsLight(wallMarked.id)
        // Even a stale SwitchLightMarks entry on a real plug must stay rejected.
        var rawMarks = SwitchLightMarks.load(defaults: defaults)
        rawMarks.insert(smartPlug.id)
        SwitchLightMarks.save(rawMarks, defaults: defaults)

        #expect(store.createLocalLightGroup(name: "   ", memberIds: [l1.id, l2.id]) == .failure(.emptyName))
        #expect(store.createLocalLightGroup(name: "单灯", memberIds: [l1.id, l1.id]) == .failure(.tooFewMembers(min: 2)))
        #expect(
            store.createLocalLightGroup(name: "太多", memberIds: ([l1.id, l2.id] + extraLights.map(\.id)))
                == .failure(.tooManyMembers(max: 12))
        )
        #expect(store.createLocalLightGroup(name: "含风扇", memberIds: [l1.id, fan.id]) == .failure(.ineligibleMember(deviceId: fan.id)))
        #expect(store.createLocalLightGroup(name: "含窗帘", memberIds: [l1.id, cover.id]) == .failure(.ineligibleMember(deviceId: cover.id)))
        #expect(
            store.createLocalLightGroup(name: "含未标记开关", memberIds: [l1.id, wallUnmarked.id])
                == .failure(.ineligibleMember(deviceId: wallUnmarked.id))
        )
        #expect(
            store.createLocalLightGroup(name: "含插座", memberIds: [l1.id, smartPlug.id])
                == .failure(.ineligibleMember(deviceId: smartPlug.id))
        )
        #expect(
            store.createLocalLightGroup(name: "嵌套灯组", memberIds: [l1.id, "localgroup:nested"])
                == .failure(.ineligibleMember(deviceId: "localgroup:nested"))
        )
        #expect(
            store.createLocalLightGroup(name: "不存在", memberIds: [l1.id, "missing_id"])
                == .failure(.unknownMember(deviceId: "missing_id"))
        )

        let created = try store.createLocalLightGroup(
            name: "  客厅混合灯组  ",
            memberIds: [l1.id, l2.id, wallMarked.id, l1.id]
        ).get()
        #expect(created.id.hasPrefix("localgroup:"))
        #expect(created.name == "客厅混合灯组")
        #expect(created.memberIds == [l1.id, l2.id, wallMarked.id])
        #expect(created.hideMembers)

        let eligible = store.eligibleLocalLightGroupMembers()
        let eligibleIds = Set(eligible.map(\.id))
        #expect(eligibleIds.contains(l1.id))
        #expect(eligibleIds.contains(l2.id))
        #expect(eligibleIds.contains(wallMarked.id))
        #expect(!eligibleIds.contains(wallUnmarked.id))
        // A wall switch already named as a light cannot be marked by hand, so it is eligible unmarked;
        // a real plug stays out even when its name says 灯.
        #expect(eligibleIds.contains(namedLightSwitch.id))
        #expect(!eligibleIds.contains(namedLightPlug.id))
        #expect(!eligibleIds.contains(smartPlug.id))
        #expect(!eligibleIds.contains(fan.id))
        #expect(!eligibleIds.contains(cover.id))

        store.expandedDeviceId = created.id
        store.focusedDeviceId = created.id
        store.deleteLocalLightGroup(created.id)
        #expect(store.localLightGroups.isEmpty)
        #expect(store.expandedDeviceId == nil)
        #expect(store.focusedDeviceId == nil)
    }

    // MARK: - Aggregation State, Missing Members & Availability

    @Test("Aggregates any-on, x/y subtitle, offline unavailable, missing members without auto-deletion")
    func aggregationStateAndMissingMembers() async throws {
        let l1 = makeLight("l1", name: "主灯", isOn: true, brightness: 40, colorTemp: 3500, minKelvin: 2700, maxKelvin: 6500)
        let l2 = makeLight("l2", name: "落地灯", isOn: false, brightness: 80, colorTemp: 5000, minKelvin: 3000, maxKelvin: 5000)
        let l3 = makeLight("l3", name: "灯带", isOnline: false, isOn: true)
        let (store, mock, _) = try await makeStore(devices: [l1, l2, l3])
        let group = try store.createLocalLightGroup(name: "客厅灯组", memberIds: [l1.id, l2.id, l3.id]).get()

        L10n.$overrideLanguage.withValue(.zhHans) {
            let state = store.localLightGroupState(for: group)
            #expect(state.isAvailable)
            #expect(state.isOn)
            #expect(state.onCount == 1)
            #expect(state.onlineCount == 2)
            #expect(state.totalPresentCount == 3)
            #expect(state.missingMemberCount == 0)
            #expect(state.subtitle == "1/3 开启")
            #expect(state.brightnessPercent == 40)
            #expect(state.colorTempRange == 3000...5000)
            #expect(state.colorTempKelvin == 3500)
            #expect(state.sharedRoomId == "living")
            let card = state.makeCardDevice()
            #expect(card.isLocalLightGroup)
            #expect(store.presentedStatus(for: card) == "1/3 开启")
            #expect(store.hasDetailDrawer(for: card))
        }

        // Remove l3 from snapshot: missing member is ignored in x/y, counted, never auto-deleted.
        store.toggleExpanded(group.id)
        #expect(store.expandedDeviceId == group.id)
        await mock.updateSnapshot(SynthesizedHome(
            rooms: [RoomArea(id: "living", name: "客厅", sortOrder: 1)],
            devices: [l1, l2]
        ))
        try await awaitState {
            store.localLightGroupState(for: group).missingMemberCount == 1
        }
        #expect(store.localLightGroups.first?.memberIds == [l1.id, l2.id, l3.id])
        #expect(store.expandedDeviceId == group.id, "online group stays expanded across snapshots")
        L10n.$overrideLanguage.withValue(.zhHans) {
            let state = store.localLightGroupState(for: group)
            #expect(state.subtitle == "1/2 开启")
            #expect(state.missingMemberIds == [l3.id])
        }
        // Renaming preserves the missing member ID rather than rejecting or deleting it.
        let renamed = try store.updateLocalLightGroup(
            id: group.id, name: "客厅氛围灯", memberIds: [l1.id, l2.id, l3.id], hideMembers: true
        ).get()
        #expect(renamed.memberIds == [l1.id, l2.id, l3.id])

        // All remaining members go offline -> unavailable and drawer auto-collapses.
        await mock.updateSnapshot(SynthesizedHome(
            rooms: [RoomArea(id: "living", name: "客厅", sortOrder: 1)],
            devices: [
                makeLight("l1", name: "主灯", isOnline: false, isOn: false),
                makeLight("l2", name: "落地灯", isOnline: false, isOn: false),
            ]
        ))
        try await awaitState {
            !store.localLightGroupState(for: renamed).isAvailable
        }
        #expect(store.expandedDeviceId == nil)
        store.toggleExpanded(renamed.id)
        #expect(store.expandedDeviceId == nil, "unavailable group cannot expand")
        L10n.$overrideLanguage.withValue(.zhHans) {
            let state = store.localLightGroupState(for: renamed)
            #expect(!state.isOn)
            #expect(state.subtitle == "全部离线 · 不可用")
            #expect(store.presentedStatus(for: state.makeCardDevice()) == "全部离线 · 不可用")
        }
    }

    // MARK: - Power Tap & Undo

    @Test("Power tap turns off only on members when any is on, else turns on all online members, with single undo")
    func powerTapLogicAndUndo() async throws {
        let onLight = makeLight("l_on", name: "吸顶灯", entityId: "light.on", isOn: true)
        let offLight = makeLight("l_off", name: "台灯", entityId: "light.off", isOn: false)
        let offlineLight = makeLight("l_offline", name: "离线灯", entityId: "light.offline", isOnline: false, isOn: false)
        let wallSwitch = makeWallSwitch("sw_1", name: "走廊按键", entityId: "switch.wall", isOn: true)

        let (store, mock, _) = try await makeStore(devices: [onLight, offLight, offlineLight, wallSwitch])
        store.markSwitchAsLight(wallSwitch.id)
        #expect(store.isSwitchMarkedAsLight(wallSwitch.id))
        let group = try store.createLocalLightGroup(
            name: "客厅灯", memberIds: [onLight.id, offLight.id, offlineLight.id, wallSwitch.id]
        ).get()

        // Any on -> turn off ONLY on members (l_on + sw_1), leave l_off and l_offline untouched.
        let offTask = store.toggleLocalLightGroupPower(group.id)
        store.pauseUndoBannerCountdown()
        #expect(await offTask?.value == .completed)
        #expect(await mock.executedCommands == [
            .setLightPower(entityId: "light.on", isOn: false),
            .setSwitch(entityId: "switch.wall", isOn: false),
        ])
        let offBanner = try #require(store.undoBanner)
        #expect(offBanner.deviceCount == 2)
        #expect(offBanner.restoreCommands == [
            .setLightPower(entityId: "light.on", isOn: true),
            .setSwitch(entityId: "switch.wall", isOn: true),
        ])

        // Undo restores only the 2 touched members.
        await store.undoTurnAllOff()?.value
        #expect(store.devices.first(where: { $0.id == onLight.id })?.isActiveOn == true)
        #expect(store.devices.first(where: { $0.id == wallSwitch.id })?.isActiveOn == true)
        #expect(store.devices.first(where: { $0.id == offLight.id })?.isActiveOn == false)

        // Turn both off, then tap power while all online members are off -> turns on ALL online members.
        let offAgain = store.toggleLocalLightGroupPower(group.id)
        store.pauseUndoBannerCountdown()
        _ = await offAgain?.value
        let markBeforeOn = await mock.executedCommands.count

        let onTask = store.toggleLocalLightGroupPower(group.id)
        store.pauseUndoBannerCountdown()
        #expect(await onTask?.value == .completed)
        let onCommands = Array((await mock.executedCommands).dropFirst(markBeforeOn))
        #expect(onCommands == [
            .setLightPower(entityId: "light.on", isOn: true),
            .setLightPower(entityId: "light.off", isOn: true),
            .setSwitch(entityId: "switch.wall", isOn: true),
        ])
        #expect(store.undoBanner?.deviceCount == 3)
        await store.undoTurnAllOff()?.value
        #expect(store.devices.first(where: { $0.id == onLight.id })?.isActiveOn == false)
        #expect(store.devices.first(where: { $0.id == offLight.id })?.isActiveOn == false)
        #expect(store.devices.first(where: { $0.id == wallSwitch.id })?.isActiveOn == false)
    }

    // MARK: - Brightness Rule (Only-On & All-Off Wake)

    @Test("Brightness writes only to on dimmable members; all-off + brightness > 0 wakes all online members")
    func brightnessOnlyOnAndAllOffWake() async throws {
        let onDim = makeLight("l_on", name: "主灯", entityId: "light.on", isOn: true, brightness: 30)
        let offDim = makeLight("l_off", name: "灯带", entityId: "light.off", isOn: false, brightness: 50)
        let nonDim = makeLight(
            "l_nodim", name: "筒灯", entityId: "light.nodim", isOn: false,
            brightness: nil, brightnessWritable: false, colorWritable: false
        )
        let sw = makeWallSwitch("sw_1", name: "玄关开关", entityId: "switch.sw1", isOn: true)
        let offline = makeLight("l_offline", name: "离线灯", entityId: "light.offline", isOnline: false, isOn: false)

        let (store, mock, _) = try await makeStore(devices: [onDim, offDim, nonDim, sw, offline])
        store.markSwitchAsLight(sw.id)
        let group = try store.createLocalLightGroup(
            name: "全屋灯", memberIds: [onDim.id, offDim.id, nonDim.id, sw.id, offline.id]
        ).get()

        // Only l_on (dimmable & on) should receive brightness; l_off stays off, sw untouched.
        let dimTask = store.setLocalLightGroupBrightness(group.id, percent: 85)
        store.pauseUndoBannerCountdown()
        #expect(await dimTask?.value == .completed)
        #expect(await mock.executedCommands == [.setLightBrightness(entityId: "light.on", percent: 85)])
        #expect(store.devices.first(where: { $0.id == offDim.id })?.isActiveOn == false)

        // Undo restores l_on back to 30%.
        let markUndoDim = await mock.executedCommands.count
        await store.undoTurnAllOff()?.value
        #expect(Array((await mock.executedCommands).dropFirst(markUndoDim)) == [.setLightBrightness(entityId: "light.on", percent: 30)])

        // Dragging brightness to 0 while l_on is on sends setLightPower(false) (HA-safe).
        let markZero = await mock.executedCommands.count
        let zeroTask = store.setLocalLightGroupBrightness(group.id, percent: 0)
        store.pauseUndoBannerCountdown()
        #expect(await zeroTask?.value == .completed)
        #expect(Array((await mock.executedCommands).dropFirst(markZero)) == [.setLightPower(entityId: "light.on", isOn: false)])

        // Now turn sw off too so ALL members are off.
        _ = await store.toggleLocalLightGroupPower(group.id)?.value
        let markAllOff = await mock.executedCommands.count
        #expect(!store.localLightGroupState(for: group).isOn)

        // All off + brightness == 0 -> strict no-op.
        #expect(store.setLocalLightGroupBrightness(group.id, percent: 0) == nil)
        #expect((await mock.executedCommands).count == markAllOff)

        // All off + brightness > 0 -> wake ALL online members (dimmable get brightness, others power on).
        let wakeTask = store.setLocalLightGroupBrightness(group.id, percent: 70)
        store.pauseUndoBannerCountdown()
        #expect(await wakeTask?.value == .completed)
        #expect(Array((await mock.executedCommands).dropFirst(markAllOff)) == [
            .setLightBrightness(entityId: "light.on", percent: 70),
            .setLightBrightness(entityId: "light.off", percent: 70),
            .setLightPower(entityId: "light.nodim", isOn: true),
            .setSwitch(entityId: "switch.sw1", isOn: true),
        ])
        #expect(store.undoBanner?.deviceCount == 4)

        // Single undo turns all 4 woken members back off.
        let markUndoWake = await mock.executedCommands.count
        await store.undoTurnAllOff()?.value
        #expect(Array((await mock.executedCommands).dropFirst(markUndoWake)) == [
            .setLightPower(entityId: "light.on", isOn: false),
            .setLightPower(entityId: "light.off", isOn: false),
            .setLightPower(entityId: "light.nodim", isOn: false),
            .setSwitch(entityId: "switch.sw1", isOn: false),
        ])
    }

    // MARK: - Color Temperature Intersection & Only-On Rule

    @Test("Color temperature uses intersection range, hides empty intersection, writes only to on CT members")
    func colorTempIntersectionAndOnlyOn() async throws {
        let ctA = makeLight(
            "ct_a", name: "主灯", entityId: "light.cta", isOn: true,
            colorTemp: 4000, minKelvin: 2700, maxKelvin: 6500,
            currentEffect: "Reading", availableEffects: ["Reading", "Night"]
        )
        let ctB = makeLight(
            "ct_b", name: "台灯", entityId: "light.ctb", isOn: false,
            colorTemp: 3500, minKelvin: 3000, maxKelvin: 5000
        )
        let ctDisjoint = makeLight(
            "ct_c", name: "暖光灯", entityId: "light.ctc", isOn: true,
            colorTemp: 2800, minKelvin: 2200, maxKelvin: 2900
        )
        let sw = makeWallSwitch("sw_1", name: "玄关开关", entityId: "switch.sw1", isOn: true)

        let (store, mock, _) = try await makeStore(devices: [ctA, ctB, ctDisjoint, sw])
        store.markSwitchAsLight(sw.id)
        let group = try store.createLocalLightGroup(name: "色温组", memberIds: [ctA.id, ctB.id, sw.id]).get()

        let state = store.localLightGroupState(for: group)
        #expect(state.colorTempRange == 3000...5000)

        // Request 2500K -> clamped to 3000K, sent ONLY to currently-on ctA (not off ctB, not sw).
        let ctTask = store.setLocalLightGroupColorTemp(group.id, kelvin: 2500)
        store.pauseUndoBannerCountdown()
        #expect(await ctTask?.value == .completed)
        #expect(await mock.executedCommands == [.setLightColorTemp(entityId: "light.cta", kelvin: 3000)])

        // Undo restores prior Kelvin AND prior effect on ctA.
        let markUndoCT = await mock.executedCommands.count
        await store.undoTurnAllOff()?.value
        #expect(Array((await mock.executedCommands).dropFirst(markUndoCT)) == [
            .setLightColorTemp(entityId: "light.cta", kelvin: 4000),
            .setLightEffect(entityId: "light.cta", effect: "Reading"),
        ])

        // All members off -> CT is a no-op (never wakes off lights).
        _ = await store.toggleLocalLightGroupPower(group.id)?.value
        let markOffCT = await mock.executedCommands.count
        #expect(store.setLocalLightGroupColorTemp(group.id, kelvin: 4000) == nil)
        #expect((await mock.executedCommands).count == markOffCT)

        // Disjoint CT ranges hide CT and refuse CT writes.
        let disjointGroup = try store.createLocalLightGroup(name: "无交集", memberIds: [ctB.id, ctDisjoint.id]).get()
        #expect(store.localLightGroupState(for: disjointGroup).colorTempRange == nil)
        #expect(!store.localLightGroupState(for: disjointGroup).supportsColorTemp)
        #expect(store.setLocalLightGroupColorTemp(disjointGroup.id, kelvin: 3500) == nil)
    }

    // MARK: - Safety Gates, Write Epochs & Partial Rollback

    @Test("Screen lock, ManualControlPolicy, optimistic write epochs, and partial failure rollback all apply")
    func safetyGatesAndRollback() async throws {
        let safeLight = makeLight("l_safe", name: "客厅主灯", entityId: "light.safe", isOn: false)
        let wallSwitch = makeWallSwitch("sw_1", name: "玄关按键", entityId: "switch.sw1", isOn: false)
        let secondLight = makeLight("l_second", name: "落地灯", entityId: "light.second", isOn: false)

        let (store, mock, _) = try await makeStore(devices: [safeLight, wallSwitch, secondLight])
        store.markSwitchAsLight(wallSwitch.id)
        let switchGroup = try store.createLocalLightGroup(name: "玄关组", memberIds: [safeLight.id, wallSwitch.id]).get()
        let pairGroup = try store.createLocalLightGroup(name: "客厅双灯", memberIds: [safeLight.id, secondLight.id]).get()

        // 1. Screen lock blocks every group write.
        store.setScreenLocked(true)
        #expect(store.toggleLocalLightGroupPower(pairGroup.id) == nil)
        #expect(store.setLocalLightGroupBrightness(pairGroup.id, percent: 50) == nil)
        #expect(store.toastNotice?.isError == true)
        #expect(await mock.executedCommands.isEmpty)
        store.setScreenLocked(false)

        // 2. Revoking SwitchLightMarks fails closed: switch moves to ineligibleMemberIds and is not written,
        //    while confirmLocalLightGroupTargets enforces ManualControlPolicy on any hazardous candidate.
        store.unmarkSwitchAsLight(wallSwitch.id)
        #expect(store.localLightGroupState(for: switchGroup).ineligibleMemberIds == [wallSwitch.id])
        var prompts: [ManualControlConfirmation] = []
        store.manualControlConfirmationHandler = { prompt in
            prompts.append(prompt)
            return false
        }
        let declined = store.confirmLocalLightGroupTargets([
            (safeLight, .power(true)),
            (wallSwitch, .power(true)),
        ])
        #expect(prompts.count == 1)
        #expect(declined?.map(\.id) == [safeLight.id])
        store.manualControlConfirmationHandler = { prompt in
            prompts.append(prompt)
            return true
        }
        let approved = store.confirmLocalLightGroupTargets([
            (safeLight, .power(true)),
            (wallSwitch, .power(true)),
        ])
        #expect(prompts.count == 2)
        #expect(approved?.map(\.id) == [safeLight.id, wallSwitch.id])

        // Toggling switchGroup after unmarking only writes to safeLight, never the unmarked wallSwitch.
        let revokedTask = store.toggleLocalLightGroupPower(switchGroup.id)
        store.pauseUndoBannerCountdown()
        #expect(await revokedTask?.value == .completed)
        #expect(await mock.executedCommands == [.setLightPower(entityId: "light.safe", isOn: true)])
        #expect(store.devices.first(where: { $0.id == wallSwitch.id })?.isActiveOn == false)

        // Reset safeLight off for partial-failure & write-epoch check.
        _ = await store.toggleLocalLightGroupPower(pairGroup.id)?.value

        // 3. Partial failure rolls back only the failed member and trims the undo banner.
        await mock.setFailingTargets(["light.second"])
        let partialTask = store.toggleLocalLightGroupPower(pairGroup.id)
        store.pauseUndoBannerCountdown()
        #expect(store.fieldWriteEpochs[.field(safeLight.id, .power)] != nil, "write epoch stamped on optimistic write")
        #expect(await partialTask?.value == .partial)
        #expect(store.devices.first(where: { $0.id == safeLight.id })?.isActiveOn == true)
        #expect(store.devices.first(where: { $0.id == secondLight.id })?.isActiveOn == false)
        #expect(store.optimisticFieldLocks[.field(secondLight.id, .power)] == nil)
        let trimmedBanner = try #require(store.undoBanner)
        #expect(trimmedBanner.deviceCount == 1)
        #expect(trimmedBanner.restoreCommands == [.setLightPower(entityId: "light.safe", isOn: false)])
        #expect(store.toastNotice?.isError == true)
        #expect(store.toastNotice?.message.contains("落地灯") == true)
    }

    // MARK: - Hide Members, Search, All-Off & Quick Actions Non-Interference

    @Test("hideMembers folds members in grid while keeping them searchable and targeted by all-off without double writes")
    func foldingSearchAllOffAndQuickActions() async throws {
        let l1 = makeLight("l1", name: "客厅吸顶灯", entityId: "light.l1", roomId: "living", roomName: "客厅", isOn: true)
        let l2 = makeLight("l2", name: "卧室床头灯", entityId: "light.l2", roomId: "bedroom", roomName: "卧室", isOn: true)
        let l3 = makeLight("l3", name: "餐厅吊灯", entityId: "light.l3", roomId: "living", roomName: "客厅", isOn: true)

        let (store, mock, _) = try await makeStore(devices: [l1, l2, l3])
        // Independent of global Mi light-group hideGroupedLights setting.
        store.hideGroupedLights = false
        let crossRoomGroup = try store.createLocalLightGroup(name: "跨房间灯组", memberIds: [l1.id, l2.id]).get()

        #expect(store.visibleLocalLightGroups.map(\.id) == [crossRoomGroup.id])
        #expect(Set(store.visibleDevices.map(\.id)) == [l3.id])
        #expect(Set(store.filteredDevices.map(\.id)) == [l1.id, l2.id, l3.id])
        #expect(!store.devices.contains { $0.isLocalLightGroup })
        #expect(!store.allOffTargets.contains { $0.isLocalLightGroup })
        #expect(Set(store.allOffTargets.map(\.id)) == [l1.id, l2.id, l3.id])
        #expect(PanelSearch.results("床头", devices: store.devices, hiddenIds: store.hiddenDeviceIds).map(\.id) == [l2.id])
        #expect(store.homeSummary.capsules.first(where: { $0.kind == .lightsOn })?.count == 3)

        // Switching to a room cut where the cross-room group is not shown unfolds its member there.
        _ = store.selectRoom("living")
        #expect(store.visibleLocalLightGroups.isEmpty)
        #expect(Set(store.visibleDevices.map(\.id)) == [l1.id, l3.id])

        // Back to .all, toggling per-group hideMembers off reveals members in grid.
        _ = store.selectRoom(nil)
        store.setLocalLightGroupHideMembers(crossRoomGroup.id, hideMembers: false)
        #expect(Set(store.visibleDevices.map(\.id)) == [l1.id, l2.id, l3.id])
        store.setLocalLightGroupHideMembers(crossRoomGroup.id, hideMembers: true)

        // Active-only filter shows active groups and hides groups with all members off.
        store.toggleActiveFilter()
        #expect(store.visibleLocalLightGroups.map(\.id) == [crossRoomGroup.id])
        #expect(Set(store.visibleDevices.map(\.id)) == [l3.id])
        store.toggleActiveFilter()

        // turnAllOff writes once per real device (3 commands), never targeting localgroup:*.
        let allOffTask = store.turnAllOff()
        store.pauseUndoBannerCountdown()
        #expect(await allOffTask?.value == .completed)
        let sent = await mock.executedCommands
        #expect(sent == [
            .setLightPower(entityId: "light.l1", isOn: false),
            .setLightPower(entityId: "light.l2", isOn: false),
            .setLightPower(entityId: "light.l3", isOn: false),
        ])
    }

    // MARK: - Persistence & Canonical ID Survival Across Mi/HA Switches

    @Test("Storage persists across relaunch and survives Mi/HA source switches and dual-history adoption")
    func persistenceAndCanonicalIdSurvival() async throws {
        let defaults = InMemoryUserDefaults()
        let miLight = makeLight(
            "mi_100", name: "客厅主灯", entityId: "miot:mi_100:2",
            model: "yeelink.light.ceiling22", isOn: true
        )
        let miSecond = makeLight(
            "mi_200", name: "餐厅灯", entityId: "miot:mi_200:2",
            model: "yeelink.light.ceiling22", isOn: false
        )

        // 1. Create on Mi-only defaults and verify persistence + DevicePreferenceIndex anchoring.
        let (miStore, _, _) = try await makeStore(devices: [miLight, miSecond], defaults: defaults)
        let saved = try miStore.createLocalLightGroup(name: "客餐厅", memberIds: ["mi_100", "mi_200"]).get()
        #expect(DevicePreferenceIndex.referencedIDs(defaults: defaults).isSuperset(of: ["mi_100", "mi_200"]))

        // 2. HA joins with the same physical lights (matched by MAC) in DualSourceHomeProvider.
        let haLight1 = makeLight(
            "light.ha_living", name: "客厅主灯", entityId: "light.ha_living",
            model: "yeelink.light.ceiling22", isOn: true
        )
        let haLight2 = makeLight(
            "light.ha_dining", name: "餐厅灯", entityId: "light.ha_dining",
            model: "yeelink.light.ceiling22", isOn: false
        )
        var haHome = SynthesizedHome(devices: [haLight1, haLight2])
        haHome.deviceIdentities = [
            haLight1.id: DeviceSourceIdentity(
                dids: [], macAddresses: ["AA:BB:CC:DD:EE:01"], uniqueIds: ["uid-1"],
                model: "yeelink.light.ceiling22", name: "客厅主灯", roomName: "客厅", kindTag: .light
            ),
            haLight2.id: DeviceSourceIdentity(
                dids: [], macAddresses: ["AA:BB:CC:DD:EE:02"], uniqueIds: ["uid-2"],
                model: "yeelink.light.ceiling22", name: "餐厅灯", roomName: "客厅", kindTag: .light
            ),
        ]
        var miHome = SynthesizedHome(devices: [miLight, miSecond])
        miHome.deviceIdentities = [
            miLight.id: DeviceSourceIdentity(
                dids: ["mi_100"], macAddresses: ["AA:BB:CC:DD:EE:01"], uniqueIds: [],
                model: "yeelink.light.ceiling22", name: "客厅主灯", roomName: "客厅", kindTag: .light
            ),
            miSecond.id: DeviceSourceIdentity(
                dids: ["mi_200"], macAddresses: ["AA:BB:CC:DD:EE:02"], uniqueIds: [],
                model: "yeelink.light.ceiling22", name: "餐厅灯", roomName: "客厅", kindTag: .light
            ),
        ]
        let dualStore = HomeStore(
            dualSource: (homeAssistant: MockHomeProvider(snapshot: haHome), xiaomiCloud: MockHomeProvider(snapshot: miHome)),
            defaults: defaults
        )
        try await awaitState {
            Set(dualStore.devices.map(\.id)) == ["mi_100", "mi_200"]
        }
        #expect(dualStore.localLightGroups == [saved])
        #expect(dualStore.localLightGroupState(for: saved).totalPresentCount == 2)
        #expect(dualStore.localLightGroupState(for: saved).missingMemberCount == 0)

        // 3. Dual-history migration adopts an orphaned marked wall switch's group membership AND
        //    SwitchLightMarks onto the winning canonical ID, reloading store state live.
        let adoptDefaults = InMemoryUserDefaults()
        SwitchLightMarks.save(["orphan_sw_1"], defaults: adoptDefaults)
        let orphanGroup = LocalLightGroup(name: "书房组", memberIds: ["orphan_sw_1", "stable_2"])
        LocalLightGroupStorage.save([orphanGroup], defaults: adoptDefaults)
        let adoptedSwitch = makeWallSwitch("ha_canonical_sw", name: "书房按键", entityId: "switch.ha_study", isOn: false)
        let stableLight = makeLight("stable_2", name: "书房台灯", entityId: "light.stable_2", isOn: false)
        let (adoptStore, adoptMock, _) = try await makeStore(
            devices: [adoptedSwitch, stableLight],
            defaults: adoptDefaults
        )
        adoptStore.adoptPairedDevicePreferences(["ha_canonical_sw": "orphan_sw_1"])
        let adoptedGroup = try #require(adoptStore.localLightGroups.first)
        #expect(adoptedGroup.memberIds == ["ha_canonical_sw", "stable_2"])
        #expect(adoptStore.isSwitchMarkedAsLight("ha_canonical_sw"))
        let adoptedState = adoptStore.localLightGroupState(for: adoptedGroup)
        #expect(adoptedState.missingMemberCount == 0)
        #expect(adoptedState.ineligibleMemberIds.isEmpty)
        #expect(adoptedState.totalPresentCount == 2)
        #expect(LocalLightGroupStorage.load(defaults: adoptDefaults).first?.memberIds == ["ha_canonical_sw", "stable_2"])

        let adoptToggle = adoptStore.toggleLocalLightGroupPower(adoptedGroup.id)
        adoptStore.pauseUndoBannerCountdown()
        #expect(await adoptToggle?.value == .completed)
        #expect(await adoptMock.executedCommands == [
            .setSwitch(entityId: "switch.ha_study", isOn: true),
            .setLightPower(entityId: "light.stable_2", isOn: true),
        ])
    }

    // MARK: - Telemetry Overflow Safety & Slider Serialization

    @Test("Malformed extreme brightness and color-temp telemetry never overflows group aggregation")
    func malformedTelemetryDoesNotOverflow() {
        let huge = 8_000_000_000_000_000_000
        let onA = makeLight("a", name: "灯A", isOn: true, brightness: Int.max, colorTemp: huge, minKelvin: 2700, maxKelvin: 6500)
        let onB = makeLight("b", name: "灯B", isOn: true, brightness: Int.max, colorTemp: huge, minKelvin: 3000, maxKelvin: 5000)
        let group = LocalLightGroup(name: "异常遥测组", memberIds: ["a", "b"])

        let onState = LocalLightGroupState.resolve(group: group, devices: [onA, onB], markedLightIds: [])
        #expect(onState.brightnessPercent == 100)
        #expect(onState.colorTempRange == 3000...5000)
        #expect(onState.colorTempKelvin == 5000)

        let offA = makeLight("a", name: "灯A", isOn: false, brightness: Int.min, colorTemp: Int.min, minKelvin: 2700, maxKelvin: 6500)
        let offB = makeLight("b", name: "灯B", isOn: false, brightness: Int.min, colorTemp: huge, minKelvin: 3000, maxKelvin: 5000)
        let offState = LocalLightGroupState.resolve(group: group, devices: [offA, offB], markedLightIds: [])
        #expect(offState.brightnessPercent == 0)
        #expect(offState.colorTempKelvin == 4000)

        // No Kelvin reading + an extreme supported range: the midpoint must not overflow.
        let wideA = makeLight("a", name: "灯A", colorTemp: nil, minKelvin: -huge, maxKelvin: huge)
        let wideB = makeLight("b", name: "灯B", colorTemp: nil, minKelvin: -huge, maxKelvin: huge)
        let wideState = LocalLightGroupState.resolve(group: group, devices: [wideA, wideB], markedLightIds: [])
        #expect(wideState.colorTempRange == -huge...huge)
        #expect(wideState.colorTempKelvin == 0)
    }

    @Test("Successive group slider writes serialize per member and coalesce superseded values")
    func successiveGroupSliderWritesSerializeAndCoalesce() async throws {
        let lA = makeLight("la", name: "主灯A", entityId: "light.a", isOn: true, brightness: 30)
        let lB = makeLight("lb", name: "主灯B", entityId: "light.b", isOn: true, brightness: 30)
        let (store, mock, _) = try await makeStore(devices: [lA, lB])
        let group = try store.createLocalLightGroup(name: "客厅双灯", memberIds: [lA.id, lB.id]).get()

        await mock.holdNextExecute()
        let first = store.setLocalLightGroupBrightness(group.id, percent: 40)
        await waitUntil { await mock.executeStarted == 1 }

        // Queue two newer slider writes while the first write to light.a is still in flight.
        let second = store.setLocalLightGroupBrightness(group.id, percent: 60)
        let third = store.setLocalLightGroupBrightness(group.id, percent: 80)
        store.pauseUndoBannerCountdown()
        // Yield to confirm neither queued batch sends concurrently before the in-flight write finishes.
        await Task.yield()
        #expect(await mock.executeStarted == 1)

        await mock.releaseExecute()
        _ = await first?.value
        _ = await second?.value
        let thirdOutcome = await third?.value
        #expect(thirdOutcome == .completed)
        #expect(await mock.executedCommands == [
            .setLightBrightness(entityId: "light.a", percent: 40),
            .setLightBrightness(entityId: "light.a", percent: 80),
            .setLightBrightness(entityId: "light.b", percent: 80),
        ])
    }

    @Test("Issue #661: revoking switch light mark mid-batch skips pending switch write and trims undo")
    func revokingSwitchLightMarkMidBatchDropsPendingSwitchWrite() async throws {
        let l1 = makeLight("l_first", name: "客厅主灯", entityId: "light.first", isOn: false)
        let wallSwitch = makeWallSwitch("sw_second", name: "玄关开关", entityId: "switch.second", isOn: false)
        let (store, mock, _) = try await makeStore(devices: [l1, wallSwitch])
        store.markSwitchAsLight(wallSwitch.id)
        let group = try store.createLocalLightGroup(name: "玄关组", memberIds: [l1.id, wallSwitch.id]).get()

        // 1. Power-on toggle: hold while light.first is in flight, then revoke switch's light mark.
        await mock.holdNextExecute()
        let toggleTask = store.toggleLocalLightGroupPower(group.id)
        store.pauseUndoBannerCountdown()
        await waitUntil { await mock.executeStarted == 1 }
        #expect(store.devices.first(where: { $0.id == wallSwitch.id })?.isActiveOn == true)

        store.unmarkSwitchAsLight(wallSwitch.id)
        // Optimistic state and undo entry drop immediately before the light finishes.
        #expect(store.devices.first(where: { $0.id == wallSwitch.id })?.isActiveOn == false)
        #expect(store.undoBanner?.deviceCount == 1)
        #expect(store.undoBanner?.restoreCommands == [.setLightPower(entityId: "light.first", isOn: false)])

        await mock.releaseExecute()
        #expect(await toggleTask?.value == .partial)
        #expect(await mock.executedCommands == [.setLightPower(entityId: "light.first", isOn: true)])
        #expect(store.devices.first(where: { $0.id == l1.id })?.isActiveOn == true)
        #expect(store.devices.first(where: { $0.id == wallSwitch.id })?.isActiveOn == false)
        #expect(store.undoBanner?.deviceCount == 1)
        #expect(store.undoBanner?.restoreCommands == [.setLightPower(entityId: "light.first", isOn: false)])
        #expect(store.toastNotice?.isError != true)

        // 2. All-off brightness wake: revoking mid-batch also skips energizing the switch.
        await store.undoTurnAllOff()?.value
        store.markSwitchAsLight(wallSwitch.id)
        let markBeforeWake = await mock.executedCommands.count
        await mock.holdNextExecute()
        let wakeTask = store.setLocalLightGroupBrightness(group.id, percent: 65)
        store.pauseUndoBannerCountdown()
        await waitUntil { await mock.executeStarted == markBeforeWake + 1 }

        store.unmarkSwitchAsLight(wallSwitch.id)
        await mock.releaseExecute()
        #expect(await wakeTask?.value == .partial)
        #expect(Array((await mock.executedCommands).dropFirst(markBeforeWake)) == [
            .setLightBrightness(entityId: "light.first", percent: 65),
        ])
        #expect(store.devices.first(where: { $0.id == wallSwitch.id })?.isActiveOn == false)
        #expect(store.undoBanner?.deviceCount == 1)
        #expect(store.undoBanner?.restoreCommands == [.setLightPower(entityId: "light.first", isOn: false)])
        #expect(store.toastNotice?.isError != true)
    }

    // MARK: - Queued Chain Undo (#660)

    private func lightBrightness(_ store: HomeStore, id: String) -> Int? {
        guard let device = store.devices.first(where: { $0.id == id }),
              case .light(let spec) = device.kind else { return nil }
        return spec.brightnessPercent
    }

    private func lightIsOn(_ store: HomeStore, id: String) -> Bool? {
        guard let device = store.devices.first(where: { $0.id == id }),
              case .light(let spec) = device.kind else { return nil }
        return spec.isOn
    }

    private func replayLightHardware(
        initial: [String: (isOn: Bool, brightness: Int)],
        commands: [DeviceCommand]
    ) -> [String: (isOn: Bool, brightness: Int)] {
        var hardware = initial
        for command in commands {
            switch command {
            case .setLightPower(let entityId, let isOn):
                if var state = hardware[entityId] {
                    state.isOn = isOn
                    hardware[entityId] = state
                }
            case .setLightBrightness(let entityId, let percent):
                if var state = hardware[entityId] {
                    state.isOn = percent > 0
                    state.brightness = percent
                    hardware[entityId] = state
                }
            default:
                break
            }
        }
        return hardware
    }

    @Test("Issue #660: undo while queued group write waits on predecessor keeps UI and hardware in sync")
    func undoDuringQueuedGroupWritePreservesPredecessorState() async throws {
        let lA = makeLight("la", name: "主灯A", entityId: "light.a", isOn: true, brightness: 30)
        let lB = makeLight("lb", name: "主灯B", entityId: "light.b", isOn: true, brightness: 30)
        let (store, mock, _) = try await makeStore(devices: [lA, lB])
        let group = try store.createLocalLightGroup(name: "客厅双灯", memberIds: [lA.id, lB.id]).get()

        await mock.holdNextExecute()
        let first = store.setLocalLightGroupBrightness(group.id, percent: 40)
        await waitUntil { await mock.executeStarted == 1 }

        // Queue 80% while light.a's 40% write is still in flight, then Undo before releasing light.a.
        let second = store.setLocalLightGroupBrightness(group.id, percent: 80)
        store.pauseUndoBannerCountdown()
        let undo = try #require(store.undoTurnAllOff())

        // Optimistic UI immediately shows the pre-chain baseline (30%) for both lights.
        #expect(lightBrightness(store, id: lA.id) == 30)
        #expect(lightBrightness(store, id: lB.id) == 30)

        await mock.releaseExecute()
        _ = await first?.value
        _ = await second?.value
        await undo.value

        // Only light.a was ever attempted; light.b must never receive a hardware write or restore.
        let executed = await mock.executedCommands
        #expect(executed == [
            .setLightBrightness(entityId: "light.a", percent: 40),
            .setLightBrightness(entityId: "light.a", percent: 30),
        ])
        let hardware = replayLightHardware(
            initial: ["light.a": (true, 30), "light.b": (true, 30)],
            commands: executed
        )
        #expect(hardware["light.a"]?.brightness == 30)
        #expect(hardware["light.b"]?.brightness == 30)
        #expect(lightBrightness(store, id: lA.id) == hardware["light.a"]?.brightness)
        #expect(lightBrightness(store, id: lB.id) == hardware["light.b"]?.brightness)
        #expect(store.localLightGroupState(for: group).brightnessPercent == 30)
        #expect(store.runningBatches.isEmpty)
        #expect(store.undoBanner == nil)
    }

    @Test("Issue #660: multi-step chain and all-off wake undo carry pre-chain baseline without touching unsent members")
    func undoDuringDeepChainAndAllOffWake() async throws {
        // 1. Three-deep chain: 30% -> 40% (held on A) -> 60% -> 80% -> Undo before release.
        let lA = makeLight("la", name: "主灯A", entityId: "light.a", isOn: true, brightness: 30)
        let lB = makeLight("lb", name: "主灯B", entityId: "light.b", isOn: true, brightness: 30)
        let (store, mock, _) = try await makeStore(devices: [lA, lB])
        let group = try store.createLocalLightGroup(name: "客厅双灯", memberIds: [lA.id, lB.id]).get()

        await mock.holdNextExecute()
        let first = store.setLocalLightGroupBrightness(group.id, percent: 40)
        await waitUntil { await mock.executeStarted == 1 }
        let second = store.setLocalLightGroupBrightness(group.id, percent: 60)
        let third = store.setLocalLightGroupBrightness(group.id, percent: 80)
        store.pauseUndoBannerCountdown()

        let undo = try #require(store.undoTurnAllOff())
        await mock.releaseExecute()
        _ = await first?.value
        _ = await second?.value
        _ = await third?.value
        await undo.value

        #expect(await mock.executedCommands == [
            .setLightBrightness(entityId: "light.a", percent: 40),
            .setLightBrightness(entityId: "light.a", percent: 30),
        ])
        #expect(lightBrightness(store, id: lA.id) == 30)
        #expect(lightBrightness(store, id: lB.id) == 30)

        // 2. All-off wake (40%, held on A) -> queued 80% -> Undo before release turns off ONLY A.
        _ = await store.toggleLocalLightGroupPower(group.id)?.value
        let markBeforeWake = await mock.executedCommands.count
        await mock.holdNextExecute()
        let wake = store.setLocalLightGroupBrightness(group.id, percent: 40)
        await waitUntil { await mock.executeStarted == markBeforeWake + 1 }
        let raise = store.setLocalLightGroupBrightness(group.id, percent: 80)
        store.pauseUndoBannerCountdown()

        let wakeUndo = try #require(store.undoTurnAllOff())
        #expect(lightIsOn(store, id: lA.id) == false)
        #expect(lightIsOn(store, id: lB.id) == false)

        await mock.releaseExecute()
        _ = await wake?.value
        _ = await raise?.value
        await wakeUndo.value

        let wakeCommands = Array((await mock.executedCommands).dropFirst(markBeforeWake))
        #expect(wakeCommands == [
            .setLightBrightness(entityId: "light.a", percent: 40),
            .setLightPower(entityId: "light.a", isOn: false),
        ])
        let wakeHardware = replayLightHardware(
            initial: ["light.a": (false, 30), "light.b": (false, 30)],
            commands: wakeCommands
        )
        #expect(wakeHardware["light.a"]?.isOn == false)
        #expect(wakeHardware["light.b"]?.isOn == false)
        #expect(lightIsOn(store, id: lA.id) == false)
        #expect(lightIsOn(store, id: lB.id) == false)
    }

    @Test("Issue #660: undo with disjoint queued field, overlapping groups, and lock-screen interception")
    func undoChainWithDisjointFieldOverlappingGroupsAndScreenLock() async throws {
        // 1. Disjoint color-temp write queued between two brightness writes stays intact on undo.
        let lA = makeLight("la", name: "主灯A", entityId: "light.a", isOn: true, brightness: 30, colorTemp: 4000)
        let lB = makeLight("lb", name: "主灯B", entityId: "light.b", isOn: true, brightness: 30, colorTemp: 4000)
        let lC = makeLight("lc", name: "主灯C", entityId: "light.c", isOn: true, brightness: 30, colorTemp: 4000)
        let (store, mock, _) = try await makeStore(devices: [lA, lB, lC])
        let gAB = try store.createLocalLightGroup(name: "AB组", memberIds: [lA.id, lB.id]).get()
        let gBC = try store.createLocalLightGroup(name: "BC组", memberIds: [lB.id, lC.id]).get()

        await mock.holdNextExecute()
        let bri1 = store.setLocalLightGroupBrightness(gAB.id, percent: 40)
        await waitUntil { await mock.executeStarted == 1 }
        let ct = store.setLocalLightGroupColorTemp(gAB.id, kelvin: 3500)
        let bri2 = store.setLocalLightGroupBrightness(gAB.id, percent: 80)
        store.pauseUndoBannerCountdown()

        let undoBri = try #require(store.undoTurnAllOff())
        await mock.releaseExecute()
        _ = await bri1?.value
        _ = await ct?.value
        _ = await bri2?.value
        await undoBri.value

        #expect(await mock.executedCommands == [
            .setLightBrightness(entityId: "light.a", percent: 40),
            .setLightColorTemp(entityId: "light.a", kelvin: 3500),
            .setLightColorTemp(entityId: "light.b", kelvin: 3500),
            .setLightBrightness(entityId: "light.a", percent: 30),
        ])
        #expect(lightBrightness(store, id: lA.id) == 30)
        #expect(lightBrightness(store, id: lB.id) == 30)
        if case .light(let specA) = store.devices.first(where: { $0.id == lA.id })?.kind,
           case .light(let specB) = store.devices.first(where: { $0.id == lB.id })?.kind {
            #expect(specA.colorTempKelvin == 3500)
            #expect(specB.colorTempKelvin == 3500)
        } else {
            Issue.record("expected light specs for A and B")
        }

        // 2. Overlapping groups: G1={A,B} holds A=40%, G2={B,C} queues 80%, Undo G2 leaves A=40% and B/C=30% untouched.
        let markOverlap = await mock.executedCommands.count
        await mock.holdNextExecute()
        let g1Task = store.setLocalLightGroupBrightness(gAB.id, percent: 40)
        await waitUntil { await mock.executeStarted == markOverlap + 1 }
        let g2Task = store.setLocalLightGroupBrightness(gBC.id, percent: 80)
        store.pauseUndoBannerCountdown()

        let undoG2 = try #require(store.undoTurnAllOff())
        await mock.releaseExecute()
        _ = await g1Task?.value
        _ = await g2Task?.value
        await undoG2.value

        #expect(Array((await mock.executedCommands).dropFirst(markOverlap)) == [
            .setLightBrightness(entityId: "light.a", percent: 40),
        ])
        #expect(lightBrightness(store, id: lA.id) == 40)
        #expect(lightBrightness(store, id: lB.id) == 30)
        #expect(lightBrightness(store, id: lC.id) == 30)

        // 3. Screen lock during queued-chain undo wait blocks hardware restore and keeps retry scoped to A only.
        _ = await store.setLocalLightGroupBrightness(gAB.id, percent: 30)?.value
        let markLock = await mock.executedCommands.count
        await mock.holdNextExecute()
        let lockFirst = store.setLocalLightGroupBrightness(gAB.id, percent: 40)
        await waitUntil { await mock.executeStarted == markLock + 1 }
        let lockSecond = store.setLocalLightGroupBrightness(gAB.id, percent: 80)
        store.pauseUndoBannerCountdown()

        let lockedUndo = try #require(store.undoTurnAllOff())
        await waitUntil { store.undoInFlightWaiters == 1 }
        store.setScreenLocked(true)
        await mock.releaseExecute()
        _ = await lockFirst?.value
        _ = await lockSecond?.value
        await lockedUndo.value

        #expect(Array((await mock.executedCommands).dropFirst(markLock)) == [
            .setLightBrightness(entityId: "light.a", percent: 40),
        ])
        let retryBanner = try #require(store.undoBanner)
        #expect(retryBanner.restoreCommands == [.setLightBrightness(entityId: "light.a", percent: 30)])
        #expect(lightBrightness(store, id: lB.id) == 30)

        store.setScreenLocked(false)
        await store.undoTurnAllOff()?.value
        #expect(Array((await mock.executedCommands).dropFirst(markLock)) == [
            .setLightBrightness(entityId: "light.a", percent: 40),
            .setLightBrightness(entityId: "light.a", percent: 30),
        ])
        #expect(lightBrightness(store, id: lA.id) == 30)
        #expect(lightBrightness(store, id: lB.id) == 30)
    }

    @Test("Issue #660: failed in-flight predecessor stays silent after queued batch undo")
    func failedPredecessorAfterQueuedUndoStaysSilent() async throws {
        let lA = makeLight("la", name: "主灯A", entityId: "light.a", isOn: true, brightness: 30)
        let lB = makeLight("lb", name: "主灯B", entityId: "light.b", isOn: true, brightness: 30)
        let (store, mock, _) = try await makeStore(devices: [lA, lB])
        let group = try store.createLocalLightGroup(name: "客厅双灯", memberIds: [lA.id, lB.id]).get()

        await mock.setFailingCommands { command in
            if case .setLightBrightness(let entityId, let percent) = command {
                return entityId == "light.a" && percent == 40
            }
            return false
        }
        await mock.holdNextExecute()
        let first = store.setLocalLightGroupBrightness(group.id, percent: 40)
        await waitUntil { await mock.executeStarted == 1 }
        let second = store.setLocalLightGroupBrightness(group.id, percent: 80)
        store.pauseUndoBannerCountdown()

        let undo = try #require(store.undoTurnAllOff())
        await mock.releaseExecute()
        _ = await first?.value
        _ = await second?.value
        await undo.value

        #expect(await mock.executedCommands == [.setLightBrightness(entityId: "light.a", percent: 30)])
        #expect(lightBrightness(store, id: lA.id) == 30)
        #expect(lightBrightness(store, id: lB.id) == 30)
        #expect(store.toastNotice?.isError == false)
        #expect(store.undoBanner == nil)
    }
}
