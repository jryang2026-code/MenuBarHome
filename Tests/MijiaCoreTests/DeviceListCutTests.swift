import Foundation
import Testing
@testable import MijiaCore

@MainActor
struct DeviceListCutTests {
    private func light(_ id: String, roomId: String, roomName: String, isOn: Bool, isOnline: Bool = true) -> SmartDevice {
        SmartDevice(
            id: id, name: id, roomId: roomId, roomName: roomName, model: "yeelink.light",
            isOnline: isOnline, kind: .light(LightSpec(entityId: "light.\(id)", isOn: isOn))
        )
    }

    private func makeStore() async throws -> (HomeStore, String) {
        let living = light("light.living", roomId: "ke_ting", roomName: "客厅", isOn: true)
        let study = light("light.study", roomId: "shu_fang", roomName: "书房", isOn: false)
        let heater = SmartDevice(
            id: "climate.heater", name: "电暖器", roomId: "ke_ting", roomName: "客厅",
            model: "zhimi.heater", isOnline: true,
            kind: .climate(ClimateSpec(
                entityId: "climate.heater", isOn: true, hvacMode: "heat",
                availableModes: ["heat", "off"], targetTemperature: 22
            ))
        )
        let purifier = SmartDevice(
            id: "fan.purifier", name: "净化器", roomId: "shu_fang", roomName: "书房",
            model: "zhimi.airpurifier", isOnline: true,
            kind: .fan(FanSpec(entityId: "fan.purifier", isOn: true))
        )
        let hidden = light("light.hidden", roomId: "ke_ting", roomName: "客厅", isOn: true)
        let offline = light("light.offline", roomId: "shu_fang", roomName: "书房", isOn: true, isOnline: false)
        let snapshot = SynthesizedHome(
            rooms: [
                RoomArea(id: "ke_ting", name: "客厅", sortOrder: 1),
                RoomArea(id: "shu_fang", name: "书房", sortOrder: 2)
            ],
            devices: [purifier, study, heater, living, hidden, offline]
        )
        let suite = "test.listcut.\(UUID().uuidString)"
        let store = HomeStore(provider: MockHomeProvider(snapshot: snapshot), defaultsSuiteName: suite)
        try await store.waitForTestSnapshot()
        store.hideOfflineDevices = true
        store.hideDevice(hidden.id)
        return (store, suite)
    }

    private func ids(_ store: HomeStore) -> Set<String> {
        Set(store.filteredDevices.map(\.id))
    }

    @Test("A light cut keeps the online lights from every room")
    func lightCutKeepsOnlineLights() async throws {
        let (store, suite) = try await makeStore()
        defer { store.userDefaults.removePersistentDomain(forName: suite) }

        store.selectKind(.light)
        #expect(ids(store) == ["light.living", "light.study"])
        #expect(!ids(store).contains("climate.heater"))
        #expect(!ids(store).contains("fan.purifier"))
        #expect(!ids(store).contains("light.hidden"))
        #expect(!ids(store).contains("light.offline"))
        #expect(store.selectedRoomId == nil)
        #expect(store.listCut == .kind(.light))
    }

    @Test("A heater is climate and a purifier is a fan")
    func foldedMembersStayInTheirKind() async throws {
        let (store, suite) = try await makeStore()
        defer { store.userDefaults.removePersistentDomain(forName: suite) }

        store.selectKind(.climate)
        #expect(store.filteredDevices.map(\.name) == ["电暖器"])
        store.selectKind(.fan)
        #expect(store.filteredDevices.map(\.name) == ["净化器"])
    }

    @Test("Selecting a kind does not write a UserDefaults key")
    func kindCutIsNotPersisted() async throws {
        let (store, suite) = try await makeStore()
        defer { store.userDefaults.removePersistentDomain(forName: suite) }
        let before = store.userDefaults.persistentDomain(forName: suite)?.keys.sorted()

        store.selectKind(.light)

        #expect(store.userDefaults.persistentDomain(forName: suite)?.keys.sorted() == before)
    }

    @Test("Room and kind replace each other, and the same cut does not")
    func roomAndKindReplaceEachOther() async throws {
        let (store, suite) = try await makeStore()
        defer { store.userDefaults.removePersistentDomain(forName: suite) }
        let visible: Set<String> = ["light.living", "light.study", "climate.heater", "fan.purifier"]

        store.selectKind(.light)
        #expect(store.selectRoom("ke_ting"))
        #expect(store.listCut == .room("ke_ting"))
        #expect(ids(store) == ["light.living", "climate.heater"])

        store.selectKind(.light)
        #expect(store.selectedRoomId == nil)
        #expect(ids(store) == ["light.living", "light.study"])

        #expect(store.selectRoom(nil))
        #expect(store.listCut == .all)
        #expect(ids(store) == visible)

        store.selectKind(.light)
        let first = store.filteredDevices.map(\.id)
        store.selectKind(.light)
        #expect(store.filteredDevices.map(\.id) == first)
        #expect(store.listCut == .kind(.light))

        #expect(store.selectRoom("shu_fang"))
        #expect(store.selectRoom("shu_fang") == false)
        #expect(store.selectRoom(nil))
        #expect(store.selectRoom(nil) == false)
    }

    @Test("Tab from a kind cut steps into the first room")
    func cycleRoomFromKindEntersTheFirstRoom() async throws {
        let (store, suite) = try await makeStore()
        defer { store.userDefaults.removePersistentDomain(forName: suite) }

        store.selectKind(.light)
        store.cycleRoom()
        #expect(store.selectedRoomId == "ke_ting")
        #expect(store.listCut == .room("ke_ting"))
    }

    @Test("Tab follows the display order, skips unknown room ids, and wraps")
    func cycleRoomFollowsDisplayOrder() async throws {
        let (store, suite) = try await makeStore()
        defer { store.userDefaults.removePersistentDomain(forName: suite) }

        let order = ["shu_fang", "ke_ting", "gone"]
        store.cycleRoom(delta: 1, order: order)
        #expect(store.selectedRoomId == "shu_fang")
        store.cycleRoom(delta: 1, order: order)
        #expect(store.selectedRoomId == "ke_ting")
        store.cycleRoom(delta: 1, order: order)
        #expect(store.selectedRoomId == nil)
        store.cycleRoom(delta: -1, order: order)
        #expect(store.selectedRoomId == "ke_ting")
    }

    @Test("Switching home clears a kind cut")
    func selectMiHomeClearsTheKind() async throws {
        let (store, suite) = try await makeStore()
        defer { store.userDefaults.removePersistentDomain(forName: suite) }

        store.selectKind(.light)
        store.selectMiHome("other-home")
        #expect(store.listCut == .all)
    }

    @Test("全关 follows the cut, and a room cut still names the room")
    func allOffFollowsTheCut() async throws {
        let (store, suite) = try await makeStore()
        defer { store.userDefaults.removePersistentDomain(forName: suite) }

        store.selectKind(.light)
        #expect(store.allOffTargets.map(\.id) == ["light.living"])
        #expect(store.allOffScopeName == DeviceKindTag.light.chipTitle)
        store.turnAllOff()
        #expect(store.devices.first { $0.id == "climate.heater" }?.isActiveOn == true)
        #expect(store.devices.first { $0.id == "light.living" }?.isActiveOn == false)

        store.selectKind(.climate)
        #expect(store.allOffScopeName == DeviceKindTag.climate.chipTitle)
        store.selectRoom(nil)
        #expect(store.allOffScopeName == nil)
        store.selectRoom("shu_fang")
        #expect(store.allOffScopeName == "书房")
    }

    @Test("Kind chips follow rank, and a selected kind with no device stays")
    func kindChipsFollowRank() async throws {
        let (store, suite) = try await makeStore()
        defer { store.userDefaults.removePersistentDomain(forName: suite) }

        #expect(store.kindChips == [.climate, .light, .fan])

        store.selectKind(.light)
        store.hideDevice("light.living")
        store.hideDevice("light.study")
        #expect(store.kindChips == [.climate, .light, .fan])
        #expect(store.filteredDevices.isEmpty)
    }

    @Test("Active cut matches the exact devices counted by activeDeviceCount, excluding offline, sensors, covers, standby, and hidden devices")
    func activeCutMatchesSummaryCountExactly() async throws {
        let lightOn = light("light.on", roomId: "ke_ting", roomName: "客厅", isOn: true)
        let lightOff = light("light.off", roomId: "ke_ting", roomName: "客厅", isOn: false)
        let lightOfflineOn = light("light.offline_on", roomId: "ke_ting", roomName: "客厅", isOn: true, isOnline: false)
        let lightHiddenOn = light("light.hidden_on", roomId: "ke_ting", roomName: "客厅", isOn: true)
        let climateHeat = SmartDevice(
            id: "climate.heat", name: "客厅空调", roomId: "ke_ting", roomName: "客厅",
            model: "lumi.ac", isOnline: true,
            kind: .climate(ClimateSpec(entityId: "climate.heat", isOn: true, hvacMode: "heat", availableModes: ["heat", "off"], targetTemperature: 25))
        )
        let climateModeOff = SmartDevice(
            id: "climate.mode_off", name: "书房空调", roomId: "shu_fang", roomName: "书房",
            model: "lumi.ac", isOnline: true,
            kind: .climate(ClimateSpec(entityId: "climate.mode_off", isOn: true, hvacMode: "off", availableModes: ["heat", "off"], targetTemperature: 25))
        )
        let plugOn = SmartDevice(
            id: "plug.on", name: "台灯插座", roomId: "shu_fang", roomName: "书房",
            model: "cuco.plug.v3", isOnline: true,
            kind: .plug(PlugSpec(switchEntityId: "switch.plug_on", isOn: true))
        )
        let sensorOnline = SmartDevice(
            id: "sensor.env", name: "温湿度计", roomId: "ke_ting", roomName: "客厅",
            model: "miaomiaoc.sensor", isOnline: true,
            kind: .sensor(SensorSpec(temperature: 24.0, humidity: 50.0))
        )
        let fridgeOnline = SmartDevice(
            id: "fridge.main", name: "冰箱", roomId: "ke_ting", roomName: "客厅",
            model: "viomi.fridge", isOnline: true,
            kind: .fridge(FridgeSpec(
                modeEntityId: nil,
                currentMode: "smart",
                availableModes: ["smart"],
                fridgeCurrentTemp: 4,
                fridgeTargetTemp: 4,
                fridgeTargetEntityId: nil,
                freezerCurrentTemp: -18,
                freezerTargetTemp: -18,
                freezerTargetEntityId: nil
            ))
        )
        let openCurtain = SmartDevice(
            id: "cover.open", name: "客厅窗帘", roomId: "ke_ting", roomName: "客厅",
            model: "lumi.curtain", isOnline: true,
            kind: .cover(CoverSpec(entityId: "cover.open", subtype: .curtain, positionPercent: 60))
        )
        let standbyTV = SmartDevice(
            id: "tv.standby", name: "客厅电视", roomId: "ke_ting", roomName: "客厅",
            model: "xiaomi.tv", isOnline: true,
            kind: .tv(TVSpec(mediaEntityId: "media_player.tv", state: "standby", volumePercent: 20))
        )
        let playingSpeaker = SmartDevice(
            id: "speaker.play", name: "小爱音箱", roomId: "shu_fang", roomName: "书房",
            model: "xiaomi.wifispeaker", isOnline: true,
            kind: .speaker(SpeakerSpec(mediaEntityId: "media_player.spk", state: "playing", volumePercent: 40))
        )

        let allDevices = [
            lightOn, lightOff, lightOfflineOn, lightHiddenOn,
            climateHeat, climateModeOff, plugOn, sensorOnline,
            fridgeOnline, openCurtain, standbyTV, playingSpeaker,
        ]
        let snapshot = SynthesizedHome(
            rooms: [
                RoomArea(id: "ke_ting", name: "客厅", sortOrder: 1),
                RoomArea(id: "shu_fang", name: "书房", sortOrder: 2),
            ],
            devices: allDevices
        )
        let suite = "test.listcut.active.\(UUID().uuidString)"
        let store = HomeStore(provider: MockHomeProvider(snapshot: snapshot), defaultsSuiteName: suite)
        defer { store.userDefaults.removePersistentDomain(forName: suite) }
        try await store.waitForTestSnapshot()
        store.hideDevice(lightHiddenOn.id)
        let defaultsBefore = store.userDefaults.persistentDomain(forName: suite)?.keys.sorted()

        let expectedActiveIds: Set<String> = ["light.on", "climate.heat", "plug.on", "speaker.play"]
        #expect(store.activeDeviceCount == expectedActiveIds.count)

        store.toggleActiveFilter()
        #expect(store.listCut == .active)
        #expect(store.selectedRoomId == nil)
        #expect(store.allOffScopeName == nil)
        #expect(Set(store.filteredDevices.map(\.id)) == expectedActiveIds)
        #expect(store.filteredDevices.count == store.activeDeviceCount)
        // Filtering is strictly in-memory; toggling `.active` writes no extra defaults keys.
        #expect(store.userDefaults.persistentDomain(forName: suite)?.keys.sorted() == defaultsBefore)

        // Turning hideOfflineDevices off must never pull offline devices into `.active`.
        store.hideOfflineDevices = false
        #expect(Set(store.filteredDevices.map(\.id)) == expectedActiveIds)
        #expect(store.filteredDevices.count == store.activeDeviceCount)

        // Clicking again returns to `.all`.
        store.toggleActiveFilter()
        #expect(store.listCut == .all)

        // Room, kind, 全部, and Tab all exit `.active` cleanly.
        store.toggleActiveFilter()
        #expect(store.listCut == .active)
        #expect(store.selectRoom("ke_ting"))
        #expect(store.listCut == .room("ke_ting"))

        store.toggleActiveFilter()
        store.selectKind(.light)
        #expect(store.listCut == .kind(.light))

        store.toggleActiveFilter()
        #expect(store.selectRoom(nil))
        #expect(store.listCut == .all)

        store.toggleActiveFilter()
        store.cycleRoom()
        #expect(store.listCut == .room("ke_ting"))
    }

    @Test("Active cut stays selected without auto-jumping when all active devices turn off")
    func activeCutStaysOnEmptyActiveSet() async throws {
        let lightOn = light("light.only", roomId: "ke_ting", roomName: "客厅", isOn: true)
        let snapshot = SynthesizedHome(
            rooms: [RoomArea(id: "ke_ting", name: "客厅", sortOrder: 1)],
            devices: [lightOn]
        )
        let suite = "test.listcut.empty.\(UUID().uuidString)"
        let store = HomeStore(provider: MockHomeProvider(snapshot: snapshot), defaultsSuiteName: suite)
        defer { store.userDefaults.removePersistentDomain(forName: suite) }
        try await store.waitForTestSnapshot()

        store.toggleActiveFilter()
        #expect(store.listCut == .active)
        #expect(store.filteredDevices.map(\.id) == ["light.only"])

        store.turnAllOff()
        #expect(store.activeDeviceCount == 0)
        #expect(store.filteredDevices.isEmpty)
        #expect(store.listCut == .active)

        store.toggleActiveFilter()
        #expect(store.listCut == .all)
        #expect(store.filteredDevices.map(\.id) == ["light.only"])
    }
}
