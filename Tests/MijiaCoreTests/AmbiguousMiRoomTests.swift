import Foundation
import PreferencesTestSupport
import Testing
@testable import MijiaCore

struct AmbiguousMiRoomTests {
    private static let lightModel = "yeelink.light.ceiling22"

    private static let lightSpec = MiotDeviceSpec(
        type: "urn:miot-spec-v2:device:light:0000A001:yeelink-ceiling22:1",
        services: [
            MiotService(
                iid: 2,
                type: "urn:miot-spec-v2:service:light:00007802:yeelink-ceiling22:1",
                properties: [
                    MiotProperty(
                        iid: 1,
                        type: "urn:miot-spec-v2:property:on:00000006:yeelink-ceiling22:1",
                        format: "bool",
                        access: ["read", "write"]
                    ),
                ],
                actions: []
            ),
        ]
    )

    private static func makeMiRecord(_ did: String, name: String) -> MiDeviceRecord {
        MiDeviceRecord(did: did, name: name, model: lightModel, isOnline: true)
    }

    private static func makeLight(
        id: String,
        name: String,
        roomId: String,
        roomName: String,
        entityId: String? = nil,
        model: String = AmbiguousMiRoomTests.lightModel,
        isOn: Bool = true,
        accountId: String? = nil
    ) -> SmartDevice {
        SmartDevice(
            id: id,
            name: name,
            roomId: roomId,
            roomName: roomName,
            model: model,
            isOnline: true,
            kind: .light(LightSpec(entityId: entityId ?? "light.\(id)", isOn: isOn)),
            accountId: accountId
        )
    }

    private static func makeIdentity(
        did: String? = nil,
        name: String,
        roomName: String,
        model: String = AmbiguousMiRoomTests.lightModel
    ) -> DeviceSourceIdentity {
        DeviceSourceIdentity(
            dids: did.map { [$0] } ?? [],
            model: model,
            name: name,
            roomName: roomName,
            kindTag: .light
        )
    }

    private static func makeHome(
        rooms: [RoomArea] = [],
        devices: [SmartDevice],
        identities: [String: DeviceSourceIdentity] = [:]
    ) -> SynthesizedHome {
        var home = SynthesizedHome(rooms: rooms, devices: devices)
        home.deviceIdentities = identities
        return home
    }

    @Test("Two homes with 客厅 keep distinct mi_room ids and room all-off targets only the selected home (#649)")
    @MainActor
    func twoHomesWithLivingRoomKeepDistinctIDsAndScopeRoomActions() async throws {
        let rooms = [
            MiRoom(id: "r1", name: "客厅", dids: ["100001"], homeId: "h1", homeName: "一号家"),
            MiRoom(id: "r3", name: "卧室", dids: ["100002"], homeId: "h1", homeName: "一号家"),
            MiRoom(id: "r2", name: " 客厅 ", dids: ["200001"], homeId: "h2", homeName: "二号家"),
        ]
        let records = [
            Self.makeMiRecord("100001", name: "一号客厅灯"),
            Self.makeMiRecord("100002", name: "一号卧室灯"),
            Self.makeMiRecord("200001", name: "二号客厅灯"),
        ]
        let values: [MiotPropKey: JSONValue] = [
            MiotPropKey(did: "100001", siid: 2, piid: 1): .bool(true),
            MiotPropKey(did: "100002", siid: 2, piid: 1): .bool(true),
            MiotPropKey(did: "200001", siid: 2, piid: 1): .bool(true),
        ]

        let synthesized = MiotSynthesizer.synthesize(
            devices: records,
            rooms: rooms,
            specs: [Self.lightModel: Self.lightSpec],
            values: values
        )
        #expect(synthesized.devices.first(where: { $0.id == "100001" })?.roomId == "mi_room_r1")
        #expect(synthesized.devices.first(where: { $0.id == "200001" })?.roomId == "mi_room_r2")
        #expect(synthesized.devices.first(where: { $0.id == "100002" })?.roomId == "wo_shi")
        #expect(synthesized.rooms.map(\.id) == ["mi_room_r1", "mi_room_r2", "wo_shi"])

        let merged = DeviceDeduplicator.merge(homeAssistant: nil, xiaomiCloud: synthesized)
        #expect(merged.home.devices.first(where: { $0.id == "100001" })?.roomId == "mi_room_r1")
        #expect(merged.home.devices.first(where: { $0.id == "200001" })?.roomId == "mi_room_r2")
        #expect(merged.home.devices.first(where: { $0.id == "100002" })?.roomId == "wo_shi")
        #expect(merged.home.rooms.map(\.id) == ["mi_room_r1", "mi_room_r2", "wo_shi"])
        #expect(merged.rooms.idsByName["客厅"] == nil)
        #expect(merged.rooms.idsByName["卧室"] == "wo_shi")

        // Room filter and room all-off must only reach the selected home's 客厅.
        let mock = MockHomeProvider(snapshot: merged.home)
        let store = HomeStore(provider: mock, defaults: InMemoryUserDefaults())
        try await store.waitForTestSnapshot()
        #expect(store.selectRoom("mi_room_r1"))
        #expect(store.filteredDevices.map(\.id) == ["100001"])
        #expect(store.allOffTargets.map(\.id) == ["100001"])

        let offTask = store.turnAllOff()
        store.pauseUndoBannerCountdown()
        let outcome = await offTask?.value
        #expect(outcome == .completed)
        let sent = await mock.executedCommands
        #expect(sent == [.setLightPower(entityId: "miot:100001:2", isOn: false)])

        // Voice/text room intent refuses cross-home ambiguity without panelRoom, and scopes with panelRoom.
        #expect(LocalIntentParser.parse("关闭客厅灯", devices: merged.home.devices, scenes: [], panelRoom: nil) == nil)
        let scopedPlan = try #require(
            LocalIntentParser.parse(
                "关闭客厅灯",
                devices: merged.home.devices,
                scenes: [],
                panelRoom: BareCategoryCommand.Room(id: "mi_room_r2", name: "客厅")
            )
        )
        #expect(scopedPlan.intents.map(\.targetId) == ["200001"])
    }

    @Test("Single home, empty second room, unassigned rooms, and single-home HA unification stay intact (#649)")
    func singleHomeEmptySecondRoomAndHAUnificationStayUnchanged() throws {
        let singleHome = MiotSynthesizer.synthesize(
            devices: [Self.makeMiRecord("100001", name: "客厅灯")],
            rooms: [MiRoom(id: "r1", name: "客厅", dids: ["100001"], homeId: "h1", homeName: "一号家")],
            specs: [Self.lightModel: Self.lightSpec],
            values: [MiotPropKey(did: "100001", siid: 2, piid: 1): .bool(true)]
        )
        #expect(singleHome.devices.first?.roomId == "ke_ting")
        #expect(singleHome.rooms.map(\.id) == ["ke_ting"])

        // An empty default 客厅 room in a second home must not strip ke_ting from the sole visible 客厅.
        let withEmptySecondRoom = MiotSynthesizer.synthesize(
            devices: [Self.makeMiRecord("100001", name: "客厅灯")],
            rooms: [
                MiRoom(id: "r1", name: "客厅", dids: ["100001"], homeId: "h1", homeName: "一号家"),
                MiRoom(id: "r2", name: "客厅", dids: [], homeId: "h2", homeName: "二号家"),
            ],
            specs: [Self.lightModel: Self.lightSpec],
            values: [MiotPropKey(did: "100001", siid: 2, piid: 1): .bool(true)]
        )
        #expect(withEmptySecondRoom.devices.first?.roomId == "ke_ting")
        #expect(withEmptySecondRoom.rooms.map(\.id) == ["ke_ting"])

        // Single-home Mi 客厅 + HA area 客厅 still unify onto HA's area id; unassigned rooms stay unified.
        let haPaired = Self.makeLight(id: "ha-paired", name: "客厅灯", roomId: "ha_living", roomName: "客厅")
        let haOnly = Self.makeLight(id: "ha-only", name: "HA灯", roomId: "ha_living", roomName: "客厅", model: "hue.light")
        let miUnassigned1 = Self.makeLight(id: "100098", name: "未分配1", roomId: "mi_room_home_h1", roomName: "全屋", entityId: "miot:100098:2")
        let miUnassigned2 = Self.makeLight(id: "100099", name: "未分配2", roomId: "mi_room_home_h2", roomName: "默认房间", entityId: "miot:100099:2")
        var miWithUnassigned = singleHome
        miWithUnassigned.devices += [miUnassigned1, miUnassigned2]

        let unified = DeviceDeduplicator.merge(
            homeAssistant: Self.makeHome(
                rooms: [RoomArea(id: "ha_living", name: "客厅")],
                devices: [haPaired, haOnly],
                identities: [
                    haPaired.id: Self.makeIdentity(did: "100001", name: "客厅灯", roomName: "客厅"),
                    haOnly.id: Self.makeIdentity(name: "HA灯", roomName: "客厅", model: "hue.light"),
                ]
            ),
            xiaomiCloud: miWithUnassigned
        )
        #expect(unified.home.devices.first(where: { $0.id == "ha-paired" })?.roomId == "ha_living")
        #expect(unified.home.devices.first(where: { $0.id == "ha-only" })?.roomId == "ha_living")
        #expect(unified.home.rooms.filter { $0.name == "客厅" }.map(\.id) == ["ha_living"])
        #expect(unified.rooms.idsByName["客厅"] == "ha_living")
        let u1 = try #require(unified.home.devices.first(where: { $0.id == "100098" }))
        let u2 = try #require(unified.home.devices.first(where: { $0.id == "100099" }))
        #expect(u1.roomId == u2.roomId)
    }

    @Test("Paired HA+Mi cards in an ambiguous room use Mi room id whichever wins, while non-ambiguous Mi room keeps HA winner (#649)")
    func pairedCardsInAmbiguousRoomFollowADR0008Rule() throws {
        let mi1 = Self.makeLight(id: "100001", name: "一号客厅灯", roomId: "mi_room_r1", roomName: "客厅", entityId: "miot:100001:2")
        let mi2 = Self.makeLight(id: "200001", name: "二号客厅灯", roomId: "mi_room_r2", roomName: "客厅", entityId: "miot:200001:2")
        let haPaired = Self.makeLight(id: "ha-paired", name: "一号客厅灯", roomId: "ha_living", roomName: " 客厅 ")
        let haOnly = Self.makeLight(id: "ha-only", name: "纯HA客厅灯", roomId: "ha_living", roomName: "客厅", model: "hue.light")

        let miHome = Self.makeHome(
            rooms: [RoomArea(id: "mi_room_r1", name: "客厅"), RoomArea(id: "mi_room_r2", name: "客厅")],
            devices: [mi1, mi2],
            identities: [
                mi1.id: Self.makeIdentity(did: "100001", name: mi1.name, roomName: "客厅"),
                mi2.id: Self.makeIdentity(did: "200001", name: mi2.name, roomName: "客厅"),
            ]
        )

        // HA wins paired card + HA-only card present → paired card takes Mi room id, HA-only stays on ha_living.
        let haWins = DeviceDeduplicator.merge(
            homeAssistant: Self.makeHome(
                rooms: [RoomArea(id: "ha_living", name: "客厅")],
                devices: [haPaired, haOnly],
                identities: [
                    haPaired.id: Self.makeIdentity(did: "100001", name: haPaired.name, roomName: "客厅"),
                    haOnly.id: Self.makeIdentity(name: haOnly.name, roomName: "客厅", model: "hue.light"),
                ]
            ),
            xiaomiCloud: miHome
        )
        #expect(haWins.routes["ha-paired"]?.backend == .homeAssistant)
        #expect(haWins.home.devices.first(where: { $0.id == "ha-paired" })?.roomId == "mi_room_r1")
        #expect(haWins.home.devices.first(where: { $0.id == "ha-paired" })?.roomName == "客厅")
        #expect(haWins.home.devices.first(where: { $0.id == "200001" })?.roomId == "mi_room_r2")
        #expect(haWins.home.devices.first(where: { $0.id == "ha-only" })?.roomId == "ha_living")
        #expect(haWins.home.rooms.map(\.id) == ["ha_living", "mi_room_r1", "mi_room_r2"])
        #expect(haWins.rooms.idsByName["客厅"] == nil)

        // Mi wins paired card (pinned) with no HA-only device → no empty ha_living room appears.
        let miWins = DeviceDeduplicator.merge(
            homeAssistant: Self.makeHome(
                rooms: [RoomArea(id: "ha_living", name: "客厅")],
                devices: [haPaired],
                identities: [haPaired.id: Self.makeIdentity(did: "100001", name: haPaired.name, roomName: "客厅")]
            ),
            xiaomiCloud: miHome,
            pinnedBackends: ["ha-paired": .xiaomiCloud]
        )
        #expect(miWins.routes["ha-paired"]?.backend == .xiaomiCloud)
        #expect(miWins.home.devices.first(where: { $0.id == "ha-paired" })?.roomId == "mi_room_r1")
        #expect(miWins.home.rooms.map(\.id) == ["mi_room_r1", "mi_room_r2"])

        // Paired card in HA 客厅 whose Mi room is 书房 (non-ambiguous) keeps winning HA room instead of duplicating 书房.
        let haStudy = Self.makeLight(id: "ha-study", name: "书房灯", roomId: "ha_study", roomName: "书房")
        let haPairedInLiving = Self.makeLight(id: "ha-cross", name: "跨房灯", roomId: "ha_living", roomName: "客厅")
        let miStudy = Self.makeLight(id: "100002", name: "跨房灯", roomId: "shu_fang", roomName: "书房", entityId: "miot:100002:2")
        let crossRoom = DeviceDeduplicator.merge(
            homeAssistant: Self.makeHome(
                rooms: [RoomArea(id: "ha_study", name: "书房"), RoomArea(id: "ha_living", name: "客厅")],
                devices: [haStudy, haPairedInLiving],
                identities: [
                    haStudy.id: Self.makeIdentity(did: "900001", name: haStudy.name, roomName: "书房"),
                    haPairedInLiving.id: Self.makeIdentity(did: "100002", name: haPairedInLiving.name, roomName: "客厅"),
                ]
            ),
            xiaomiCloud: Self.makeHome(
                rooms: [
                    RoomArea(id: "mi_room_r1", name: "客厅"),
                    RoomArea(id: "mi_room_r2", name: "客厅"),
                    RoomArea(id: "shu_fang", name: "书房"),
                ],
                devices: [mi1, mi2, miStudy],
                identities: [
                    mi1.id: Self.makeIdentity(did: "100001", name: mi1.name, roomName: "客厅"),
                    mi2.id: Self.makeIdentity(did: "200001", name: mi2.name, roomName: "客厅"),
                    miStudy.id: Self.makeIdentity(did: "100002", name: miStudy.name, roomName: "书房"),
                ]
            )
        )
        #expect(crossRoom.routes["ha-cross"]?.backend == .homeAssistant)
        #expect(crossRoom.home.devices.first(where: { $0.id == "ha-cross" })?.roomId == "ha_living")
        #expect(crossRoom.home.rooms.filter { $0.name == "书房" }.map(\.id) == ["ha_study"])
    }

    @Test("HA winner in a differently named room still takes the ambiguous Mi room (#649 Codex P2)")
    func haWinnerWithDifferentRoomNameUsesAmbiguousMiRoom() {
        let mi1 = Self.makeLight(id: "100001", name: "一号客厅灯", roomId: "mi_room_r1", roomName: "客厅", entityId: "miot:100001:2")
        let mi2 = Self.makeLight(id: "200001", name: "二号客厅灯", roomId: "mi_room_r2", roomName: "客厅", entityId: "miot:200001:2")
        let ha1 = Self.makeLight(id: "ha-1", name: "一号客厅灯", roomId: "ha_living", roomName: "Living Room")
        let ha2 = Self.makeLight(id: "ha-2", name: "二号客厅灯", roomId: "ha_living", roomName: "Living Room")
        let result = DeviceDeduplicator.merge(
            homeAssistant: Self.makeHome(
                rooms: [RoomArea(id: "ha_living", name: "Living Room")],
                devices: [ha1, ha2],
                identities: [
                    ha1.id: Self.makeIdentity(did: "100001", name: ha1.name, roomName: "Living Room"),
                    ha2.id: Self.makeIdentity(did: "200001", name: ha2.name, roomName: "Living Room"),
                ]
            ),
            xiaomiCloud: Self.makeHome(
                rooms: [RoomArea(id: "mi_room_r1", name: "客厅"), RoomArea(id: "mi_room_r2", name: "客厅")],
                devices: [mi1, mi2],
                identities: [
                    mi1.id: Self.makeIdentity(did: "100001", name: mi1.name, roomName: "客厅"),
                    mi2.id: Self.makeIdentity(did: "200001", name: mi2.name, roomName: "客厅"),
                ]
            )
        )
        #expect(result.routes["ha-1"]?.backend == .homeAssistant)
        #expect(result.home.devices.first(where: { $0.id == "ha-1" })?.roomId == "mi_room_r1")
        #expect(result.home.devices.first(where: { $0.id == "ha-2" })?.roomId == "mi_room_r2")
        #expect(result.home.devices.first(where: { $0.id == "ha-1" })?.roomName == "客厅")
    }

    @Test("Persisted registry entries stay untouched during ambiguity and reversed/switched inputs are deterministic (#649)")
    func registryPreservedReversedInputAndHomeSwitchesStayStable() throws {
        let mi1 = Self.makeLight(id: "100001", name: "一号客厅灯", roomId: "mi_room_r1", roomName: "客厅", entityId: "miot:100001:2")
        let mi2 = Self.makeLight(id: "200001", name: "二号客厅灯", roomId: "mi_room_r2", roomName: "客厅", entityId: "miot:200001:2")
        let haPaired = Self.makeLight(id: "ha-paired", name: "一号客厅灯", roomId: "ha_living", roomName: "客厅")
        let haOnly = Self.makeLight(id: "ha-only", name: "HA灯", roomId: "ha_living", roomName: "客厅", model: "hue.light")
        let haHome = Self.makeHome(
            rooms: [RoomArea(id: "ha_living", name: "客厅")],
            devices: [haPaired, haOnly],
            identities: [
                haPaired.id: Self.makeIdentity(did: "100001", name: haPaired.name, roomName: "客厅"),
                haOnly.id: Self.makeIdentity(name: haOnly.name, roomName: "客厅", model: "hue.light"),
            ]
        )
        let miIDs = [
            mi1.id: Self.makeIdentity(did: "100001", name: mi1.name, roomName: "客厅"),
            mi2.id: Self.makeIdentity(did: "200001", name: mi2.name, roomName: "客厅"),
        ]
        let staleRegistry = RoomIdentityRegistry(
            idsByName: ["客厅": "legacy_living"],
            displayNames: ["客厅": "Legacy客厅"]
        )

        let forward = DeviceDeduplicator.merge(
            homeAssistant: haHome,
            xiaomiCloud: Self.makeHome(
                rooms: [RoomArea(id: "mi_room_r1", name: "客厅"), RoomArea(id: "mi_room_r2", name: "客厅")],
                devices: [mi1, mi2],
                identities: miIDs
            ),
            rooms: staleRegistry
        )
        let reversed = DeviceDeduplicator.merge(
            homeAssistant: haHome,
            xiaomiCloud: Self.makeHome(
                rooms: [RoomArea(id: "mi_room_r2", name: "客厅"), RoomArea(id: "mi_room_r1", name: "客厅")],
                devices: [mi2, mi1],
                identities: miIDs
            ),
            rooms: staleRegistry
        )
        let roomMap: (DeviceMergeResult) -> [String: String] = {
            Dictionary(uniqueKeysWithValues: $0.home.devices.map { ($0.id, $0.roomId) })
        }
        #expect(roomMap(forward) == ["ha-paired": "mi_room_r1", "ha-only": "ha_living", "200001": "mi_room_r2"])
        #expect(roomMap(forward) == roomMap(reversed))
        #expect(forward.home.rooms.map(\.id) == reversed.home.rooms.map(\.id))
        #expect(forward.home.devices.allSatisfy { $0.roomName == "客厅" })
        #expect(forward.rooms.idsByName["客厅"] == "legacy_living")
        #expect(forward.rooms.displayNames["客厅"] == "Legacy客厅")

        // Switch: all homes (fresh registry) -> home 1 only -> back to all homes.
        let initialAll = DeviceDeduplicator.merge(
            homeAssistant: haHome,
            xiaomiCloud: Self.makeHome(
                rooms: [RoomArea(id: "mi_room_r1", name: "客厅"), RoomArea(id: "mi_room_r2", name: "客厅")],
                devices: [mi1, mi2],
                identities: miIDs
            )
        )
        #expect(initialAll.rooms.idsByName["客厅"] == nil)

        var oneHomeMi = Self.makeHome(
            rooms: [RoomArea(id: "ke_ting", name: "客厅")],
            devices: [Self.makeLight(id: "100001", name: "一号客厅灯", roomId: "ke_ting", roomName: "客厅", entityId: "miot:100001:2")],
            identities: [mi1.id: Self.makeIdentity(did: "100001", name: mi1.name, roomName: "客厅")]
        )
        oneHomeMi.outOfScopeIdentities = [Self.makeIdentity(did: "200001", name: mi2.name, roomName: "客厅")]
        let oneHome = DeviceDeduplicator.merge(
            homeAssistant: haHome,
            xiaomiCloud: oneHomeMi,
            rooms: initialAll.rooms
        )
        #expect(oneHome.home.devices.first(where: { $0.id == "ha-paired" })?.roomId == "ha_living")
        #expect(oneHome.home.devices.first(where: { $0.id == "ha-only" })?.roomId == "ha_living")
        #expect(oneHome.rooms.idsByName["客厅"] == "ha_living")

        let backToAll = DeviceDeduplicator.merge(
            homeAssistant: haHome,
            xiaomiCloud: Self.makeHome(
                rooms: [RoomArea(id: "mi_room_r1", name: "客厅"), RoomArea(id: "mi_room_r2", name: "客厅")],
                devices: [mi1, mi2],
                identities: miIDs
            ),
            rooms: oneHome.rooms
        )
        #expect(roomMap(backToAll) == ["ha-paired": "mi_room_r1", "ha-only": "ha_living", "200001": "mi_room_r2"])
        #expect(backToAll.rooms.idsByName["客厅"] == "ha_living")
    }

    @Test("Non-fixed duplicate room names (儿童房) and multi-account scoping obey ADR-0008 (#649)")
    func nonFixedDuplicateRoomAndMultiAccountScoping() throws {
        // Two homes each with 儿童房: already distinct mi_room ids in synthesis AND kept distinct through merge.
        let kidsSynth = MiotSynthesizer.synthesize(
            devices: [Self.makeMiRecord("100001", name: "一号儿童房灯"), Self.makeMiRecord("200001", name: "二号儿童房灯")],
            rooms: [
                MiRoom(id: "k1", name: "儿童房", dids: ["100001"], homeId: "h1", homeName: "一号家"),
                MiRoom(id: "k2", name: "儿童房", dids: ["200001"], homeId: "h2", homeName: "二号家"),
            ],
            specs: [Self.lightModel: Self.lightSpec],
            values: [
                MiotPropKey(did: "100001", siid: 2, piid: 1): .bool(true),
                MiotPropKey(did: "200001", siid: 2, piid: 1): .bool(true),
            ]
        )
        #expect(kidsSynth.devices.first(where: { $0.id == "100001" })?.roomId == "mi_room_k1")
        #expect(kidsSynth.devices.first(where: { $0.id == "200001" })?.roomId == "mi_room_k2")
        let kidsMerged = DeviceDeduplicator.merge(homeAssistant: nil, xiaomiCloud: kidsSynth)
        #expect(kidsMerged.home.devices.first(where: { $0.id == "100001" })?.roomId == "mi_room_k1")
        #expect(kidsMerged.home.devices.first(where: { $0.id == "200001" })?.roomId == "mi_room_k2")
        #expect(kidsMerged.home.rooms.map(\.id) == ["mi_room_k1", "mi_room_k2"])
        #expect(kidsMerged.rooms.idsByName["儿童房"] == nil)

        // Two distinct accounts, one 客厅 each → NOT ambiguous; cross-account room separation stays as today.
        let accA1 = Self.makeLight(id: "300001", name: "A家客厅灯", roomId: "cn:100/ke_ting", roomName: "客厅", entityId: "miot:300001:2", accountId: "cn:100")
        let accB1 = Self.makeLight(id: "400001", name: "B家客厅灯", roomId: "sg:200/ke_ting", roomName: "客厅", entityId: "miot:400001:2", accountId: "sg:200")
        let twoAccounts = DeviceDeduplicator.merge(
            homeAssistant: nil,
            xiaomiCloud: Self.makeHome(
                rooms: [RoomArea(id: "cn:100/ke_ting", name: "客厅"), RoomArea(id: "sg:200/ke_ting", name: "客厅")],
                devices: [accA1, accB1]
            )
        )
        #expect(twoAccounts.home.devices.first(where: { $0.id == "300001" })?.roomId == "cn:100/ke_ting")
        #expect(twoAccounts.home.devices.first(where: { $0.id == "400001" })?.roomId == "sg:200/ke_ting")
        #expect(twoAccounts.rooms.idsByName["客厅"] == "cn:100/ke_ting")

        // Account A has two homes with 客厅 while Account B has one → ambiguous within cn:100 scope.
        let accAR1 = Self.makeLight(id: "300001", name: "A1客厅灯", roomId: "cn:100/mi_room_a1", roomName: "客厅", entityId: "miot:300001:2", accountId: "cn:100")
        let accAR2 = Self.makeLight(id: "300002", name: "A2客厅灯", roomId: "cn:100/mi_room_a2", roomName: "客厅", entityId: "miot:300002:2", accountId: "cn:100")
        let multiAmbiguous = DeviceDeduplicator.merge(
            homeAssistant: nil,
            xiaomiCloud: Self.makeHome(
                rooms: [
                    RoomArea(id: "cn:100/mi_room_a1", name: "客厅"),
                    RoomArea(id: "cn:100/mi_room_a2", name: "客厅"),
                    RoomArea(id: "sg:200/ke_ting", name: "客厅"),
                ],
                devices: [accAR1, accAR2, accB1]
            )
        )
        #expect(multiAmbiguous.home.devices.first(where: { $0.id == "300001" })?.roomId == "cn:100/mi_room_a1")
        #expect(multiAmbiguous.home.devices.first(where: { $0.id == "300002" })?.roomId == "cn:100/mi_room_a2")
        #expect(multiAmbiguous.home.devices.first(where: { $0.id == "400001" })?.roomId == "sg:200/ke_ting")
        #expect(multiAmbiguous.rooms.idsByName["客厅"] == nil)
    }

    @Test("MiCloudProvider emits distinct mi_room ids for all-homes and fixed ke_ting when narrowed to one home (#649)")
    func miCloudProviderScopesAmbiguityByHomeSelection() async throws {
        let session = MiSession(userId: "10001", cUserId: "c1", ssecurity: "c2VjcmV0", serviceToken: "tok", region: "cn")
        let api = AmbiguousRoomStubMiCloudAPI(
            devices: [
                Self.makeMiRecord("100001", name: "一号客厅灯"),
                Self.makeMiRecord("200001", name: "二号客厅灯"),
            ],
            rooms: [
                MiRoom(id: "r1", name: "客厅", dids: ["100001"], homeId: "h1", homeName: "一号家"),
                MiRoom(id: "r2", name: "客厅", dids: ["200001"], homeId: "h2", homeName: "二号家"),
            ],
            values: [
                MiotPropKey(did: "100001", siid: 2, piid: 1): .bool(true),
                MiotPropKey(did: "200001", siid: 2, piid: 1): .bool(true),
            ]
        )
        let specs = AmbiguousRoomStubSpecSource(specs: [Self.lightModel: Self.lightSpec])

        func firstSnapshot(selectedHome: String?) async throws -> SynthesizedHome {
            let provider = MiCloudProvider(
                sessionLoader: { session },
                apiFactory: { _ in api },
                specSource: specs,
                localClient: nil,
                pollInterval: .seconds(300),
                closedPollInterval: .seconds(300),
                selectedHomeLoader: { selectedHome }
            )
            let stream = provider.events()
            var received: SynthesizedHome?
            for await event in stream {
                if case .snapshotUpdated(let home) = event {
                    received = home
                    break
                }
            }
            await provider.shutdown()
            return try #require(received)
        }

        let allHomes = try await firstSnapshot(selectedHome: nil)
        #expect(allHomes.rooms.map(\.id) == ["mi_room_r1", "mi_room_r2"])
        #expect(allHomes.devices.first(where: { $0.id == "100001" })?.roomId == "mi_room_r1")
        #expect(allHomes.devices.first(where: { $0.id == "200001" })?.roomId == "mi_room_r2")

        let homeOneOnly = try await firstSnapshot(selectedHome: "h1")
        #expect(homeOneOnly.rooms.map(\.id) == ["ke_ting"])
        #expect(homeOneOnly.devices.map(\.roomId) == ["ke_ting"])
    }
}

private actor AmbiguousRoomStubMiCloudAPI: MiCloudAPI {
    let devices: [MiDeviceRecord]
    let rooms: [MiRoom]
    let values: [MiotPropKey: JSONValue]

    init(devices: [MiDeviceRecord], rooms: [MiRoom], values: [MiotPropKey: JSONValue]) {
        self.devices = devices
        self.rooms = rooms
        self.values = values
    }

    func deviceList() async throws -> [MiDeviceRecord] { devices }
    func homeRooms() async throws -> [MiRoom] { rooms }
    func getProps(_ keys: [MiotPropKey]) async throws -> [MiotPropKey: JSONValue] {
        values.filter { keys.contains($0.key) }
    }
    func setProps(_ writes: [MiotPropWrite]) async throws {}
    func action(_ call: MiotActionCall) async throws {}
}

private struct AmbiguousRoomStubSpecSource: MiotSpecSource {
    let specs: [String: MiotDeviceSpec]
    func spec(model: String, specType: String?) async throws -> MiotDeviceSpec? { specs[model] }
}
