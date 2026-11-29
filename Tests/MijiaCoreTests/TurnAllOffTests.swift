import Foundation
import PreferencesTestSupport
import StateTestSupport
import Testing
@testable import MijiaCore

/// #23: 全关 only touches what is on screen, leaves plugs and vacuums alone by default, and can be undone.
struct TurnAllOffTests {
    static let bedroomLight = SmartDevice(
        id: "light_bed", name: "主卧吸顶灯", roomId: "bed", roomName: "主卧",
        model: "yeelink.light.ceiling13", isOnline: true,
        kind: .light(LightSpec(entityId: "light.bed", isOn: true))
    )
    static let studyLight = SmartDevice(
        id: "light_study", name: "书房台灯", roomId: "study", roomName: "书房",
        model: "yeelink.light.lamp4", isOnline: true,
        kind: .light(LightSpec(entityId: "light.study", isOn: true))
    )
    static let hiddenLight = SmartDevice(
        id: "light_aquarium", name: "鱼缸灯", roomId: "study", roomName: "书房",
        model: "yeelink.light.strip2", isOnline: true,
        kind: .light(LightSpec(entityId: "light.aquarium", isOn: true))
    )
    static let routerPlug = SmartDevice(
        id: "plug_router", name: "路由器插座", roomId: "study", roomName: "书房",
        model: "cuco.plug.v3", isOnline: true,
        kind: .plug(PlugSpec(switchEntityId: "switch.router", isOn: true))
    )
    static let vacuum = SmartDevice(
        id: "vacuum", name: "扫地机", roomId: "bed", roomName: "主卧",
        model: "roborock.vacuum.a15", isOnline: true,
        kind: .vacuum(VacuumSpec(entityId: "vacuum.roborock", status: "cleaning"))
    )

    @MainActor
    func makeStore() async throws -> (HomeStore, MockHomeProvider) {
        let snapshot = SynthesizedHome(
            rooms: [RoomArea(id: "bed", name: "主卧", sortOrder: 1), RoomArea(id: "study", name: "书房", sortOrder: 2)],
            devices: [Self.bedroomLight, Self.studyLight, Self.hiddenLight, Self.routerPlug, Self.vacuum],
            scenes: []
        )
        let mock = MockHomeProvider(snapshot: snapshot)
        let store = HomeStore(provider: mock, defaultsSuiteName: "test.alloff.\(UUID().uuidString)")
        try await store.waitForTestSnapshot()
        store.hideDevice(Self.hiddenLight.id)
        return (store, mock)
    }

    @MainActor
    func isOn(_ store: HomeStore, _ id: String) -> Bool {
        store.devices.first(where: { $0.id == id })?.isActiveOn ?? false
    }

    @Test("Hidden devices, plugs and vacuums are left alone")
    @MainActor
    func leavesHiddenPlugAndVacuum() async throws {
        let (store, mock) = try await makeStore()
        #expect(Set(store.allOffTargets.map(\.id)) == ["light_bed", "light_study"])

        let task = store.turnAllOff()
        store.pauseUndoBannerCountdown()
        #expect(!isOn(store, "light_bed"))
        #expect(!isOn(store, "light_study"))
        #expect(isOn(store, "light_aquarium"))
        #expect(isOn(store, "plug_router"))
        #expect(isOn(store, "vacuum"))
        #expect(store.undoBanner?.title == "已关闭 2 台设备")

        await task?.value
        let sent = await mock.executedCommands
        #expect(!sent.contains(.setSwitch(entityId: "switch.router", isOn: false)))
        #expect(!sent.contains(.setLightPower(entityId: "light.aquarium", isOn: false)))
        #expect(!sent.contains(.vacuumAction(entityId: "vacuum.roborock", action: .returnToBase)))
    }

    @Test("Only the selected room is switched off")
    @MainActor
    func limitedToSelectedRoom() async throws {
        let (store, _) = try await makeStore()
        store.selectRoom("study")
        #expect(store.allOffScopeName == "书房")
        #expect(store.allOffTargets.map(\.id) == ["light_study"])
        store.turnAllOff()
        #expect(!isOn(store, "light_study"))
        #expect(isOn(store, "light_bed"))
    }

    @Test("A plug can be added to 全关 and a light left out; the choice is saved")
    @MainActor
    func perDeviceChoice() async throws {
        let (store, _) = try await makeStore()
        store.setJoinsAllOff(true, deviceId: "plug_router")
        store.setJoinsAllOff(false, deviceId: "light_bed")
        #expect(Set(store.allOffTargets.map(\.id)) == ["light_study", "plug_router"])
        #expect(store.userDefaults.dictionary(forKey: "all_off_overrides") as? [String: Bool] == ["plug_router": true, "light_bed": false])

        // Choosing the default again removes the override instead of storing it.
        store.setJoinsAllOff(true, deviceId: "light_bed")
        #expect(store.allOffOverrides == ["plug_router": true])
    }

    @Test("Legacy allOffOverrides=true on HA or Mi camera is ignored, preserved, and cannot be re-written")
    @MainActor
    func legacyCameraOverrideIsIgnored() async throws {
        let haCamera = SmartDevice(
            id: "cam_ha", name: "客厅摄像头", roomId: "study", roomName: "书房",
            model: "chuangmi.camera.81ac1", isOnline: true,
            kind: .camera(CameraSpec(
                entityId: "switch.cam_ha_power",
                isOn: true,
                streamEntityId: "camera.cam_ha",
                snapshotPath: "/api/camera_proxy/camera.cam_ha",
                powerWritable: true
            ))
        )
        let miCamera = SmartDevice(
            id: "cam_mi", name: "玄关摄像头", roomId: "study", roomName: "书房",
            model: "chuangmi.camera.069a01", isOnline: true,
            kind: .camera(CameraSpec(entityId: "miot:cam_mi:2", isOn: true, powerWritable: true))
        )

        let defaults = InMemoryUserDefaults()
        defaults.set([haCamera.id: true, miCamera.id: true], forKey: ViewPreferenceKeys.allOffOverrides)

        let mock = MockHomeProvider(snapshot: SynthesizedHome(devices: [Self.studyLight, haCamera, miCamera]))
        let store = HomeStore(provider: mock, defaults: defaults)
        try await store.waitForTestSnapshot()

        #expect(store.joinsAllOff(haCamera) == false)
        #expect(store.joinsAllOff(miCamera) == false)
        #expect(HomeStore.allOffChange(for: haCamera) == nil)
        #expect(HomeStore.allOffChange(for: miCamera) == nil)
        #expect(!HomeStore.canConfigureAllOff(haCamera))
        #expect(!HomeStore.canConfigureAllOff(miCamera))
        #expect(store.allOffConfigurableDevices.map(\.id) == [Self.studyLight.id])
        #expect(store.allOffTargets.map(\.id) == [Self.studyLight.id])
        #expect(store.allOffOverrides[haCamera.id] == true)
        #expect(store.allOffOverrides[miCamera.id] == true)

        let cleanStore = HomeStore(
            provider: MockHomeProvider(snapshot: SynthesizedHome(devices: [Self.studyLight, haCamera, miCamera])),
            defaults: InMemoryUserDefaults()
        )
        try await cleanStore.waitForTestSnapshot()
        cleanStore.setJoinsAllOff(true, deviceId: haCamera.id)
        cleanStore.setJoinsAllOff(true, deviceId: miCamera.id)
        #expect(cleanStore.allOffOverrides[haCamera.id] == nil)
        #expect(cleanStore.allOffOverrides[miCamera.id] == nil)

        let task = store.turnAllOff()
        _ = await task?.value
        #expect(store.devices.first { $0.id == Self.studyLight.id }?.isActiveOn == false)
        #expect(store.devices.first { $0.id == haCamera.id }?.isActiveOn == true)
        #expect(store.devices.first { $0.id == miCamera.id }?.isActiveOn == true)
        let sent = await mock.executedCommands
        #expect(sent == [.setLightPower(entityId: "light.study", isOn: false)])
    }

    @Test("The undo banner lasts 10 seconds for one or two devices and 15 seconds from three")
    func undoBannerLasts() {
        #expect(HomeStore.undoBannerSeconds(forDeviceCount: 1) == 10)
        #expect(HomeStore.undoBannerSeconds(forDeviceCount: 2) == 10)
        #expect(HomeStore.undoBannerSeconds(forDeviceCount: 3) == 15)
        #expect(HomeStore.undoBannerSeconds(forDeviceCount: 8) == 15)
    }

    @Test("undoBannerSecondsOverride defaults to nil, applies to schedule and resume, and yields to explicit duration", .timeLimit(.minutes(1)))
    @MainActor
    func undoBannerSecondsOverridePrecedence() async throws {
        let store = HomeStore(
            provider: MockHomeProvider(snapshot: SynthesizedHome(devices: [], scenes: [])),
            defaults: InMemoryUserDefaults()
        )
        defer { store.stop() }

        #expect(store.undoBannerSecondsOverride == nil)
        #expect(store.resolvedUndoBannerSeconds(duration: nil, deviceCount: 1) == 10)
        #expect(store.resolvedUndoBannerSeconds(duration: nil, deviceCount: 3) == 15)

        store.undoBannerSecondsOverride = HomeStore.testUndoBannerSeconds
        #expect(store.resolvedUndoBannerSeconds(duration: nil, deviceCount: 1) == 600)
        #expect(store.resolvedUndoBannerSeconds(duration: nil, deviceCount: 3) == 600)
        #expect(store.resolvedUndoBannerSeconds(duration: 30, deviceCount: 1) == 30)

        // Explicit banner duration still beats a long per-store override.
        store.scheduleUndoBanner(
            title: "Explicit",
            restoreCommands: [],
            previousDevices: [],
            deviceCount: 1,
            duration: 0.01
        )
        #expect(store.undoBanner != nil)
        try await awaitState { store.undoBanner == nil }

        // Both scheduleUndoBanner and resumeUndoBannerCountdown honor undoBannerSecondsOverride.
        store.undoBannerSecondsOverride = 0.01
        store.scheduleUndoBanner(
            title: "Scheduled",
            restoreCommands: [],
            previousDevices: [],
            deviceCount: 1
        )
        #expect(store.undoBanner != nil)
        try await awaitState { store.undoBanner == nil }

        store.undoBannerSecondsOverride = HomeStore.testUndoBannerSeconds
        store.scheduleUndoBanner(
            title: "Resumed",
            restoreCommands: [],
            previousDevices: [],
            deviceCount: 3
        )
        store.pauseUndoBannerCountdown()
        store.undoBannerSecondsOverride = 0.01
        store.resumeUndoBannerCountdown()
        #expect(store.undoBanner != nil)
        try await awaitState { store.undoBanner == nil }
    }
}
