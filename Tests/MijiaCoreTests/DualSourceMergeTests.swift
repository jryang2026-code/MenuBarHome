import Foundation
import Testing
@testable import MijiaCore

private func makeHome(
    rooms: [RoomArea] = [],
    devices: [SmartDevice],
    identities: [String: DeviceSourceIdentity] = [:],
    facets: [String: [FacetControl]] = [:]
) -> SynthesizedHome {
    var home = SynthesizedHome(rooms: rooms, devices: devices)
    home.deviceIdentities = identities
    home.deviceFacets = facets
    return home
}

private func makeIdentity(
    dids: [String] = [],
    macs: [String] = [],
    uniqueIds: [String] = [],
    model: String,
    name: String,
    roomName: String,
    kind: DeviceKindTag
) -> DeviceSourceIdentity {
    DeviceSourceIdentity(
        dids: dids,
        macAddresses: macs,
        uniqueIds: uniqueIds,
        model: model,
        name: name,
        roomName: roomName,
        kindTag: kind
    )
}

private func makeLight(
    id: String,
    name: String,
    roomId: String,
    roomName: String,
    model: String = "yeelight.light",
    isOnline: Bool = true,
    isOn: Bool = true
) -> SmartDevice {
    SmartDevice(
        id: id,
        name: name,
        roomId: roomId,
        roomName: roomName,
        model: model,
        isOnline: isOnline,
        kind: .light(
            LightSpec(
                entityId: "light.\(id)",
                isOn: isOn,
                brightnessPercent: 80,
                colorTempKelvin: 4000
            )
        )
    )
}

private func makeSpeaker(
    id: String,
    name: String,
    roomId: String,
    roomName: String,
    isOnline: Bool = true,
    tts: Bool = false,
    directive: Bool = false
) -> SmartDevice {
    SmartDevice(
        id: id,
        name: name,
        roomId: roomId,
        roomName: roomName,
        model: "xiaomi.speaker",
        isOnline: isOnline,
        kind: .speaker(
            SpeakerSpec(
                mediaEntityId: "media_player.\(id)",
                state: "idle",
                volumePercent: 30,
                ttsNotifyEntityId: tts ? "notify.\(id)_play_text" : nil,
                directiveNotifyEntityId: directive ? "notify.\(id)_execute_text_directive" : nil
            )
        )
    )
}

struct DualSourceMergeTests {
    @Test("Home Assistant live camera beats Mi cloud camera, and Mi cloud camera never claims live view on dedupe (B3)")
    func haCameraBeatsMiCameraWithoutLiveView() throws {
        func camera(id: String, entity: String, stream: String? = nil) -> SmartDevice {
            SmartDevice(
                id: id, name: "客厅", roomId: "living_room", roomName: "客厅",
                model: "chuangmi.camera.061a01", isOnline: true,
                kind: .camera(CameraSpec(
                    entityId: entity, isOn: true,
                    nightShot: "auto", availableNightShots: ["auto", "on", "off"],
                    motionDetectionEntityId: entity + ".motion", isMotionDetectionOn: false,
                    streamEntityId: stream
                ))
            )
        }
        let haLive = camera(id: "e3a04e355433dbc67a27c82ea6c04d17", entity: "switch.chuangmi_cn_1105610385_061a01_on", stream: "camera.living")
        let miCamera = camera(id: "1105610385", entity: "miot:1105610385:2")

        let result = DeviceDeduplicator.merge(
            homeAssistant: makeHome(devices: [haLive], identities: [haLive.id: makeIdentity(
                dids: DeviceIdentityNormalizer.didCandidates(from: ["xiaomi_home.chuangmi_cn_1105610385_061a01_on_p_2_1"]),
                uniqueIds: ["xiaomi_home.chuangmi_cn_1105610385_061a01_on_p_2_1"],
                model: haLive.model, name: haLive.name, roomName: haLive.roomName, kind: .camera
            )]),
            xiaomiCloud: makeHome(devices: [miCamera], identities: [miCamera.id: makeIdentity(
                dids: ["1105610385"], model: miCamera.model, name: miCamera.name, roomName: miCamera.roomName, kind: .camera
            )])
        )

        #expect(result.home.devices.count == 1)
        let device = try #require(result.home.devices.first)
        #expect(result.routes[device.id]?.backend == .homeAssistant)
        #expect(result.routes[device.id]?.sourceDeviceID == haLive.id)
        #expect(result.haCanonicalIDs[haLive.id] == device.id)
    }

    @Test("Home Assistant deviceFacets survive a dual-source merge and follow the winning route")
    func homeAssistantFacetsFollowWinningRoute() throws {
        let ha = makeLight(id: "ha-light", name: "客厅灯", roomId: "living", roomName: "客厅")
        let mi = makeLight(id: "mi-light", name: "客厅灯", roomId: "living", roomName: "客厅")
        let identity = makeIdentity(
            dids: ["mi-light"], model: ha.model, name: ha.name, roomName: ha.roomName, kind: .light
        )
        func facet(_ id: String, target: FacetTarget) -> FacetControl {
            FacetControl(
                id: id, kind: .toggle, name: id, title: id, serviceName: "switch",
                value: .bool(true), isWritable: true, writesByDefault: true, isHighValue: false,
                target: target
            )
        }
        let haFacet = facet("switch.ha", target: .haProperty(entityId: "switch.ha"))
        let miFacet = facet("3.1", target: .property(entityId: "miot:mi-light:3", piid: 1))
        let haHome = makeHome(devices: [ha], identities: [ha.id: identity], facets: [ha.id: [haFacet]])
        let miHome = makeHome(devices: [mi], identities: [mi.id: identity], facets: [mi.id: [miFacet]])

        let haWins = DeviceDeduplicator.merge(homeAssistant: haHome, xiaomiCloud: miHome)
        let haCard = try #require(haWins.home.devices.first)
        #expect(haWins.routes[haCard.id]?.backend == .homeAssistant)
        #expect(haWins.home.deviceFacets[haCard.id] == [haFacet])

        var offlineHA = ha
        offlineHA.isOnline = false
        let miWins = DeviceDeduplicator.merge(
            homeAssistant: makeHome(
                devices: [offlineHA], identities: [ha.id: identity], facets: [ha.id: [haFacet]]
            ),
            xiaomiCloud: miHome
        )
        let miCard = try #require(miWins.home.devices.first)
        #expect(miWins.routes[miCard.id]?.backend == .xiaomiCloud)
        #expect(miWins.home.deviceFacets[miCard.id] == [miFacet])

        let pureHA = DeviceDeduplicator.merge(homeAssistant: haHome, xiaomiCloud: nil)
        #expect(pureHA.home.deviceFacets[ha.id] == [haFacet])
    }

    @Test("A Home Assistant camera that exposes a stream keeps the normal tie-break")
    func homeAssistantCameraWithStreamKeepsTieBreak() throws {
        let haCamera = SmartDevice(
            id: "ha-cam", name: "门口", roomId: "door", roomName: "门口", model: "chuangmi.camera.061a01", isOnline: true,
            kind: .camera(CameraSpec(entityId: "switch.door_cam", isOn: true, streamEntityId: "camera.door"))
        )
        let miCamera = SmartDevice(
            id: "555", name: "门口", roomId: "mi_door", roomName: "门口", model: "chuangmi.camera.061a01", isOnline: true,
            kind: .camera(CameraSpec(entityId: "miot:555:2", isOn: true, streamEntityId: "miot:555:5"))
        )
        let result = DeviceDeduplicator.merge(
            homeAssistant: makeHome(devices: [haCamera], identities: [haCamera.id: makeIdentity(
                dids: ["555"], model: haCamera.model, name: haCamera.name, roomName: haCamera.roomName, kind: .camera
            )]),
            xiaomiCloud: makeHome(devices: [miCamera], identities: [miCamera.id: makeIdentity(
                dids: ["555"], model: miCamera.model, name: miCamera.name, roomName: miCamera.roomName, kind: .camera
            )])
        )
        let device = try #require(result.home.devices.first)
        #expect(result.routes[device.id]?.backend == .homeAssistant)
    }

    @Test("A Mi cloud camera never claims live view to displace a richer Home Assistant copy (B3)")
    func miCameraNeverDisplacesRicherHomeAssistantCopy() throws {
        // HA's Xiaomi integration: power, night vision and motion, no camera.* entity.
        let haCamera = SmartDevice(
            id: "ha-living-camera", name: "客厅", roomId: "living_room", roomName: "客厅",
            model: "chuangmi.camera.061a01", isOnline: true,
            kind: .camera(CameraSpec(
                entityId: "switch.living_camera_power", isOn: true,
                nightShot: "auto", availableNightShots: ["auto", "on", "off"],
                motionDetectionEntityId: "switch.living_camera_motion", isMotionDetectionOn: false
            ))
        )
        let miCamera = SmartDevice(
            id: "987654321", name: "客厅", roomId: "mi_living", roomName: "客厅",
            model: "chuangmi.camera.061a01", isOnline: true,
            kind: .camera(CameraSpec(entityId: "miot:987654321:2", isOn: true))
        )
        let haIdentity = makeIdentity(
            dids: DeviceIdentityNormalizer.didCandidates(from: ["xiaomi_home_987654321"]),
            uniqueIds: ["xiaomi_home_987654321"],
            model: haCamera.model, name: haCamera.name, roomName: haCamera.roomName, kind: .camera
        )
        let miIdentity = makeIdentity(
            dids: ["987654321"], model: miCamera.model, name: miCamera.name, roomName: miCamera.roomName, kind: .camera
        )
        #expect(DeviceDeduplicator.capabilityScore(haCamera) > DeviceDeduplicator.capabilityScore(miCamera))

        let result = DeviceDeduplicator.merge(
            homeAssistant: makeHome(devices: [haCamera], identities: [haCamera.id: haIdentity]),
            xiaomiCloud: makeHome(devices: [miCamera], identities: [miCamera.id: miIdentity])
        )

        #expect(result.home.devices.count == 1)
        let device = try #require(result.home.devices.first)
        #expect(result.routes[device.id]?.backend == .homeAssistant)
        #expect(result.routes[device.id]?.sourceDeviceID == "ha-living-camera")
        guard case .camera(let spec) = device.kind else {
            Issue.record("merged card is not a camera")
            return
        }
        #expect(!spec.supportsLiveView)
    }

    @Test("A shared did pairs two sources into one card and routes to Home Assistant on a tie")
    func didPairingDedupesAndRoutesToHomeAssistant() throws {
        let haLight = makeLight(id: "ha-living-light", name: "客厅灯", roomId: "living_room", roomName: "客厅")
        let miLight = makeLight(
            id: "123456789",
            name: "书房灯",
            roomId: "mi_room_2",
            roomName: "书房",
            model: "xiaomi.light"
        )
        let haIdentity = makeIdentity(
            dids: DeviceIdentityNormalizer.didCandidates(from: ["xiaomi_home_123456789"]),
            uniqueIds: ["xiaomi_home_123456789"],
            model: haLight.model,
            name: haLight.name,
            roomName: haLight.roomName,
            kind: .light
        )
        let miIdentity = makeIdentity(
            dids: ["123456789"],
            model: miLight.model,
            name: miLight.name,
            roomName: miLight.roomName,
            kind: .light
        )

        let result = DeviceDeduplicator.merge(
            homeAssistant: makeHome(devices: [haLight], identities: [haLight.id: haIdentity]),
            xiaomiCloud: makeHome(devices: [miLight], identities: [miLight.id: miIdentity])
        )

        #expect(result.home.devices.count == 1)
        let device = try #require(result.home.devices.first)
        #expect(device.id == "ha-living-light")
        #expect(result.routes[device.id]?.backend == .homeAssistant)
        #expect(result.routes[device.id]?.sourceDeviceID == "ha-living-light")
        #expect(result.canonical.canonicalID(forKeys: ["pair:ha-living-light|123456789"]) == "ha-living-light")
    }

    @Test("Facets follow a paired Mi card to its canonical Home Assistant id")
    func facetsFollowCanonicalID() throws {
        let haLight = makeLight(id: "ha-living-light", name: "客厅灯", roomId: "living_room", roomName: "客厅")
        let miLight = makeLight(
            id: "123456789",
            name: "书房灯",
            roomId: "mi_room_2",
            roomName: "书房",
            model: "xiaomi.light"
        )
        let haIdentity = makeIdentity(
            dids: DeviceIdentityNormalizer.didCandidates(from: ["xiaomi_home_123456789"]),
            uniqueIds: ["xiaomi_home_123456789"],
            model: haLight.model,
            name: haLight.name,
            roomName: haLight.roomName,
            kind: .light
        )
        let miIdentity = makeIdentity(
            dids: ["123456789"],
            model: miLight.model,
            name: miLight.name,
            roomName: miLight.roomName,
            kind: .light
        )
        var miHome = makeHome(devices: [miLight], identities: [miLight.id: miIdentity])
        miHome.deviceFacets = [miLight.id: [
            FacetControl(
                id: "3.1", kind: .toggle, name: "on", title: "开关",
                serviceName: "fresh-air", value: .bool(true),
                isWritable: true, writesByDefault: false, isHighValue: false
            ),
        ]]

        let result = DeviceDeduplicator.merge(
            homeAssistant: makeHome(devices: [haLight], identities: [haLight.id: haIdentity]),
            xiaomiCloud: miHome
        )

        #expect(result.home.devices.first?.id == "ha-living-light")
        #expect(result.home.deviceFacets["ha-living-light"]?.map(\.id) == ["3.1"])
        #expect(result.home.deviceFacets["123456789"] == nil)
    }

    @Test("Light-group ownership follows canonical ids when both endpoints pair with HA")
    func lightGroupOwnersFollowCanonicalIDs() throws {
        let haGroup = makeLight(id: "ha-living-group", name: "客厅灯组", roomId: "living_room", roomName: "客厅")
        let miGroup = makeLight(
            id: "group.123",
            name: "客厅灯组",
            roomId: "mi_room_1",
            roomName: "客厅",
            model: "xiaomi.light"
        )
        let haMember = makeLight(id: "ha-living-ceiling", name: "客厅吸顶灯", roomId: "living_room", roomName: "客厅")
        let miMember = makeLight(
            id: "456789012",
            name: "客厅吸顶灯",
            roomId: "mi_room_1",
            roomName: "客厅",
            model: "xiaomi.light"
        )
        let haGroupIdentity = makeIdentity(
            dids: DeviceIdentityNormalizer.didCandidates(from: ["xiaomi_home_group.123"]),
            model: haGroup.model,
            name: haGroup.name,
            roomName: haGroup.roomName,
            kind: .light
        )
        let miGroupIdentity = makeIdentity(
            dids: ["group.123"],
            model: miGroup.model,
            name: miGroup.name,
            roomName: miGroup.roomName,
            kind: .light
        )
        let haMemberIdentity = makeIdentity(
            dids: DeviceIdentityNormalizer.didCandidates(from: ["xiaomi_home_456789012"]),
            model: haMember.model,
            name: haMember.name,
            roomName: haMember.roomName,
            kind: .light
        )
        let miMemberIdentity = makeIdentity(
            dids: ["456789012"],
            model: miMember.model,
            name: miMember.name,
            roomName: miMember.roomName,
            kind: .light
        )

        var miHome = makeHome(
            devices: [miGroup, miMember],
            identities: [miGroup.id: miGroupIdentity, miMember.id: miMemberIdentity]
        )
        miHome.lightGroupOwners = ["456789012": "group.123"]

        let result = DeviceDeduplicator.merge(
            homeAssistant: makeHome(
                devices: [haGroup, haMember],
                identities: [haGroup.id: haGroupIdentity, haMember.id: haMemberIdentity]
            ),
            xiaomiCloud: miHome
        )

        #expect(result.home.devices.map(\.id).sorted() == ["ha-living-ceiling", "ha-living-group"])
        #expect(result.home.lightGroupOwners == ["ha-living-ceiling": "ha-living-group"])
    }

    @Test("A normalized MAC address pairs devices that have no did")
    func macPairingDedupesDevicesWithoutDID() throws {
        let haLight = makeLight(id: "ha-desk-light", name: "书桌灯", roomId: "study", roomName: "书房")
        let miLight = makeLight(
            id: "556677889",
            name: "台灯",
            roomId: "mi_room_3",
            roomName: "次卧",
            model: "xiaomi.light"
        )
        let haIdentity = makeIdentity(
            macs: ["AA-BB-CC-DD-EE-FF"],
            model: haLight.model,
            name: haLight.name,
            roomName: haLight.roomName,
            kind: .light
        )
        let miIdentity = makeIdentity(
            macs: ["aa:bb:cc:dd:ee:ff"],
            model: miLight.model,
            name: miLight.name,
            roomName: miLight.roomName,
            kind: .light
        )

        let result = DeviceDeduplicator.merge(
            homeAssistant: makeHome(devices: [haLight], identities: [haLight.id: haIdentity]),
            xiaomiCloud: makeHome(devices: [miLight], identities: [miLight.id: miIdentity])
        )

        #expect(result.home.devices.count == 1)
        let device = try #require(result.home.devices.first)
        #expect(device.id == "ha-desk-light")
        #expect(result.routes[device.id]?.backend == .homeAssistant)
    }

    @Test("A gateway MAC shared by two distinct Mi devices keeps the HA card")
    func sharedGatewayMacAcrossDistinctMiDevicesKeepsHACard() throws {
        let haLight = makeLight(id: "ha-entry-light", name: "玄关灯", roomId: "entry", roomName: "玄关")
        let miHallway = makeLight(id: "111222333", name: "走廊灯", roomId: "hall", roomName: "走廊", model: "xiaomi.light.a")
        let miBalcony = makeLight(id: "444555666", name: "阳台灯", roomId: "balcony", roomName: "阳台", model: "xiaomi.light.b")
        let sharedMAC = "AA-BB-CC-DD-EE-FF"

        let result = DeviceDeduplicator.merge(
            homeAssistant: makeHome(
                devices: [haLight],
                identities: [haLight.id: makeIdentity(
                    macs: [sharedMAC],
                    model: haLight.model,
                    name: haLight.name,
                    roomName: haLight.roomName,
                    kind: .light
                )]
            ),
            xiaomiCloud: makeHome(
                devices: [miHallway, miBalcony],
                identities: [
                    miHallway.id: makeIdentity(
                        dids: [miHallway.id],
                        macs: [sharedMAC],
                        model: miHallway.model,
                        name: miHallway.name,
                        roomName: miHallway.roomName,
                        kind: .light
                    ),
                    miBalcony.id: makeIdentity(
                        dids: [miBalcony.id],
                        macs: [sharedMAC],
                        model: miBalcony.model,
                        name: miBalcony.name,
                        roomName: miBalcony.roomName,
                        kind: .light
                    ),
                ]
            )
        )

        #expect(Set(result.home.devices.map(\.id)) == [haLight.id, miHallway.id, miBalcony.id])
    }

    @Test("A unique same-room same-model same-kind device pairs through the fallback key")
    func uniqueModelFallbackPairsDevices() throws {
        let haLight = makeLight(id: "ha-ceiling", name: "主灯", roomId: "living_room", roomName: "客厅")
        let miLight = makeLight(
            id: "112233445",
            name: "客厅吸顶灯",
            roomId: "mi_room_1",
            roomName: "客厅",
            model: "yeelight.light"
        )
        let haIdentity = makeIdentity(
            model: haLight.model,
            name: haLight.name,
            roomName: haLight.roomName,
            kind: .light
        )
        let miIdentity = makeIdentity(
            model: miLight.model,
            name: miLight.name,
            roomName: miLight.roomName,
            kind: .light
        )

        let result = DeviceDeduplicator.merge(
            homeAssistant: makeHome(devices: [haLight], identities: [haLight.id: haIdentity]),
            xiaomiCloud: makeHome(devices: [miLight], identities: [miLight.id: miIdentity])
        )

        #expect(result.home.devices.count == 1)
        let device = try #require(result.home.devices.first)
        #expect(device.id == "ha-ceiling")
        #expect(result.routes[device.id]?.backend == .homeAssistant)
        #expect(result.rooms.idsByName["客厅"] == "living_room")
    }

    @Test("Two same-model Home Assistant devices and one Mi device stay separate instead of guessing")
    func ambiguousModelFallbackDoesNotPair() throws {
        let firstLight = makeLight(id: "ha-light-one", name: "灯一", roomId: "living_room", roomName: "客厅")
        let secondLight = makeLight(id: "ha-light-two", name: "灯二", roomId: "living_room", roomName: "客厅")
        let miLight = makeLight(
            id: "667788990",
            name: "客厅灯",
            roomId: "mi_room_1",
            roomName: "客厅",
            model: "yeelight.light"
        )
        let identities = [
            firstLight.id: makeIdentity(
                model: firstLight.model,
                name: firstLight.name,
                roomName: firstLight.roomName,
                kind: .light
            ),
            secondLight.id: makeIdentity(
                model: secondLight.model,
                name: secondLight.name,
                roomName: secondLight.roomName,
                kind: .light
            ),
            miLight.id: makeIdentity(
                model: miLight.model,
                name: miLight.name,
                roomName: miLight.roomName,
                kind: .light
            )
        ]

        let result = DeviceDeduplicator.merge(
            homeAssistant: makeHome(devices: [firstLight, secondLight], identities: identities),
            xiaomiCloud: makeHome(devices: [miLight], identities: identities)
        )

        #expect(result.home.devices.count == 3)
        #expect(Set(result.home.devices.map(\.id)) == Set(["ha-light-one", "ha-light-two", "667788990"]))
        #expect(result.routes.count == 3)
    }

    @Test("A unique same-room same-name device pairs when the models differ")
    func sameNameFallbackPairsDevicesWithDifferentModels() throws {
        let haLight = makeLight(
            id: "ha-floor-light",
            name: "落地灯",
            roomId: "study",
            roomName: "书房",
            model: "vendor.floor.light"
        )
        let miLight = makeLight(
            id: "998877665",
            name: "落地灯",
            roomId: "mi_room_study",
            roomName: "书房",
            model: "xiaomi.floor.light"
        )
        let haIdentity = makeIdentity(
            model: haLight.model,
            name: haLight.name,
            roomName: haLight.roomName,
            kind: .light
        )
        let miIdentity = makeIdentity(
            model: miLight.model,
            name: miLight.name,
            roomName: miLight.roomName,
            kind: .light
        )

        let result = DeviceDeduplicator.merge(
            homeAssistant: makeHome(devices: [haLight], identities: [haLight.id: haIdentity]),
            xiaomiCloud: makeHome(devices: [miLight], identities: [miLight.id: miIdentity])
        )

        #expect(result.home.devices.count == 1)
        let device = try #require(result.home.devices.first)
        #expect(device.id == "ha-floor-light")
        #expect(result.routes[device.id]?.backend == .homeAssistant)
    }

    @Test("An online source beats an offline source with a richer capability score")
    func onlineBeatsOfflineWithHigherScore() throws {
        let haSpeaker = makeSpeaker(
            id: "ha-speaker",
            name: "客厅音箱",
            roomId: "living_room",
            roomName: "客厅",
            isOnline: false,
            tts: true,
            directive: true
        )
        let miSpeaker = makeSpeaker(
            id: "135792468",
            name: "小爱音箱",
            roomId: "mi_room_1",
            roomName: "书房",
            isOnline: true
        )
        let haIdentity = makeIdentity(
            dids: DeviceIdentityNormalizer.didCandidates(from: ["xiaomi_home_135792468"]),
            model: haSpeaker.model,
            name: haSpeaker.name,
            roomName: haSpeaker.roomName,
            kind: .speaker
        )
        let miIdentity = makeIdentity(
            dids: ["135792468"],
            model: miSpeaker.model,
            name: miSpeaker.name,
            roomName: miSpeaker.roomName,
            kind: .speaker
        )

        #expect(DeviceDeduplicator.capabilityScore(haSpeaker) > DeviceDeduplicator.capabilityScore(miSpeaker))

        let result = DeviceDeduplicator.merge(
            homeAssistant: makeHome(devices: [haSpeaker], identities: [haSpeaker.id: haIdentity]),
            xiaomiCloud: makeHome(devices: [miSpeaker], identities: [miSpeaker.id: miIdentity])
        )

        #expect(result.home.devices.count == 1)
        let device = try #require(result.home.devices.first)
        #expect(device.isOnline)
        #expect(result.routes[device.id]?.backend == .xiaomiCloud)
        #expect(result.routes[device.id]?.sourceDeviceID == "135792468")
    }

    @Test("A richer capability score wins when both sources are online")
    func richerCapabilityWinsOnlineTie() throws {
        let richHomeAssistant = makeSpeaker(
            id: "ha-rich-speaker",
            name: "客厅音箱",
            roomId: "living_room",
            roomName: "客厅",
            tts: true,
            directive: true
        )
        let basicMi = makeSpeaker(
            id: "111222333",
            name: "小爱音箱",
            roomId: "mi_room_1",
            roomName: "书房"
        )
        let first = DeviceDeduplicator.merge(
            homeAssistant: makeHome(
                devices: [richHomeAssistant],
                identities: [
                    richHomeAssistant.id: makeIdentity(
                        dids: DeviceIdentityNormalizer.didCandidates(from: ["xiaomi_home_111222333"]),
                        model: richHomeAssistant.model,
                        name: richHomeAssistant.name,
                        roomName: richHomeAssistant.roomName,
                        kind: .speaker
                    )
                ]
            ),
            xiaomiCloud: makeHome(
                devices: [basicMi],
                identities: [
                    basicMi.id: makeIdentity(
                        dids: ["111222333"],
                        model: basicMi.model,
                        name: basicMi.name,
                        roomName: basicMi.roomName,
                        kind: .speaker
                    )
                ]
            )
        )
        let firstDevice = try #require(first.home.devices.first)
        #expect(first.home.devices.count == 1)
        #expect(first.routes[firstDevice.id]?.backend == .homeAssistant)

        let basicHomeAssistant = makeSpeaker(
            id: "ha-basic-speaker",
            name: "客厅音箱",
            roomId: "living_room",
            roomName: "客厅"
        )
        let richMi = makeSpeaker(
            id: "444555666",
            name: "小爱音箱",
            roomId: "mi_room_1",
            roomName: "书房",
            tts: true,
            directive: true
        )
        #expect(DeviceDeduplicator.capabilityScore(richMi) > DeviceDeduplicator.capabilityScore(basicHomeAssistant))

        let second = DeviceDeduplicator.merge(
            homeAssistant: makeHome(
                devices: [basicHomeAssistant],
                identities: [
                    basicHomeAssistant.id: makeIdentity(
                        dids: DeviceIdentityNormalizer.didCandidates(from: ["xiaomi_home_444555666"]),
                        model: basicHomeAssistant.model,
                        name: basicHomeAssistant.name,
                        roomName: basicHomeAssistant.roomName,
                        kind: .speaker
                    )
                ]
            ),
            xiaomiCloud: makeHome(
                devices: [richMi],
                identities: [
                    richMi.id: makeIdentity(
                        dids: ["444555666"],
                        model: richMi.model,
                        name: richMi.name,
                        roomName: richMi.roomName,
                        kind: .speaker
                    )
                ]
            )
        )
        let secondDevice = try #require(second.home.devices.first)
        #expect(second.home.devices.count == 1)
        #expect(second.routes[secondDevice.id]?.backend == .xiaomiCloud)
    }

    @Test("A winner without a room borrows the other source's assigned room")
    func emptyWinnerRoomBorrowsTheOtherSourceRoom() throws {
        let haSpeaker = makeSpeaker(
            id: "ha-speaker",
            name: "小爱音箱",
            roomId: "other",
            roomName: "全屋",
            tts: true,
            directive: true
        )
        let miSpeaker = makeSpeaker(
            id: "321654987",
            name: "小爱音箱",
            roomId: "mi_room_1",
            roomName: "客厅",
            isOnline: false
        )
        let result = DeviceDeduplicator.merge(
            homeAssistant: makeHome(
                devices: [haSpeaker],
                identities: [
                    haSpeaker.id: makeIdentity(
                        dids: DeviceIdentityNormalizer.didCandidates(from: ["xiaomi_home_321654987"]),
                        model: haSpeaker.model,
                        name: haSpeaker.name,
                        roomName: haSpeaker.roomName,
                        kind: .speaker
                    )
                ]
            ),
            xiaomiCloud: makeHome(
                devices: [miSpeaker],
                identities: [
                    miSpeaker.id: makeIdentity(
                        dids: ["321654987"],
                        model: miSpeaker.model,
                        name: miSpeaker.name,
                        roomName: miSpeaker.roomName,
                        kind: .speaker
                    )
                ]
            )
        )

        let device = try #require(result.home.devices.first)
        #expect(result.home.devices.count == 1)
        #expect(result.routes[device.id]?.backend == .homeAssistant)
        #expect(device.roomName == "客厅")
        #expect(device.roomId == "mi_room_1")
        #expect(result.rooms.idsByName["客厅"] == "mi_room_1")
    }

    @Test("Same-named rooms from both sources unify on the Home Assistant room id")
    func sameNamedRoomsUnifyOnHomeAssistantRoomID() throws {
        let haLight = makeLight(
            id: "ha-ceiling-light",
            name: "客厅主灯",
            roomId: "living_room",
            roomName: "客厅",
            model: "vendor.ceiling.light"
        )
        let miLight = makeLight(
            id: "555666777",
            name: "落地灯",
            roomId: "mi_room_1",
            roomName: "客厅",
            model: "xiaomi.floor.light"
        )

        let result = DeviceDeduplicator.merge(
            homeAssistant: makeHome(
                rooms: [RoomArea(id: "living_room", name: "客厅")],
                devices: [haLight]
            ),
            xiaomiCloud: makeHome(
                rooms: [RoomArea(id: "mi_room_1", name: "客厅")],
                devices: [miLight]
            )
        )

        #expect(result.home.devices.count == 2)
        #expect(result.rooms.idsByName["客厅"] == "living_room")
        #expect(result.rooms.displayNames["客厅"] == "客厅")
        #expect(result.home.rooms.count == 1)
        #expect(result.home.devices.allSatisfy({ $0.roomId == "living_room" }))
    }

    @Test("The canonical id uses the Mi id when only Mi preferences exist")
    func canonicalIDUsesMiIDWhenOnlyMiPreferencesExist() throws {
        let haLight = makeLight(id: "ha-canonical-light", name: "客厅灯", roomId: "living_room", roomName: "客厅")
        let miLight = makeLight(
            id: "888999000",
            name: "吸顶灯",
            roomId: "mi_room_1",
            roomName: "书房",
            model: "xiaomi.light"
        )

        let result = DeviceDeduplicator.merge(
            homeAssistant: makeHome(
                devices: [haLight],
                identities: [
                    haLight.id: makeIdentity(
                        dids: DeviceIdentityNormalizer.didCandidates(from: ["xiaomi_home_888999000"]),
                        model: haLight.model,
                        name: haLight.name,
                        roomName: haLight.roomName,
                        kind: .light
                    )
                ]
            ),
            xiaomiCloud: makeHome(
                devices: [miLight],
                identities: [
                    miLight.id: makeIdentity(
                        dids: ["888999000"],
                        model: miLight.model,
                        name: miLight.name,
                        roomName: miLight.roomName,
                        kind: .light
                    )
                ]
            ),
            knownPreferenceIDs: [miLight.id]
        )

        let device = try #require(result.home.devices.first)
        #expect(result.home.devices.count == 1)
        #expect(device.id == "888999000")
        #expect(result.routes["888999000"] != nil)
        #expect(result.canonical.canonicalID(forKeys: ["pair:ha-canonical-light|888999000"]) == "888999000")
    }

    @Test("A paired canonical id survives either source disappearing")
    func canonicalIDSurvivesSourceDisappearance() throws {
        let haLight = makeLight(id: "ha-stable-light", name: "客厅灯", roomId: "living_room", roomName: "客厅")
        let miLight = makeLight(
            id: "999000111",
            name: "吸顶灯",
            roomId: "mi_room_1",
            roomName: "书房",
            model: "xiaomi.light"
        )
        let haHome = makeHome(
            devices: [haLight],
            identities: [
                haLight.id: makeIdentity(
                    dids: DeviceIdentityNormalizer.didCandidates(from: ["xiaomi_home_999000111"]),
                    model: haLight.model,
                    name: haLight.name,
                    roomName: haLight.roomName,
                    kind: .light
                )
            ]
        )
        let miHome = makeHome(
            devices: [miLight],
            identities: [
                miLight.id: makeIdentity(
                    dids: ["999000111"],
                    model: miLight.model,
                    name: miLight.name,
                    roomName: miLight.roomName,
                    kind: .light
                )
            ]
        )

        let both = DeviceDeduplicator.merge(homeAssistant: haHome, xiaomiCloud: miHome)
        let canonicalID = try #require(both.home.devices.first?.id)
        #expect(canonicalID == "ha-stable-light")

        let miOnly = DeviceDeduplicator.merge(
            homeAssistant: nil,
            xiaomiCloud: miHome,
            canonical: both.canonical,
            rooms: both.rooms
        )
        #expect(miOnly.home.devices.count == 1)
        #expect(miOnly.home.devices.first?.id == canonicalID)
        #expect(miOnly.routes[canonicalID]?.backend == .xiaomiCloud)
        #expect(miOnly.routes[canonicalID]?.sourceDeviceID == "999000111")

        let haOnly = DeviceDeduplicator.merge(
            homeAssistant: haHome,
            xiaomiCloud: nil,
            canonical: both.canonical,
            rooms: both.rooms
        )
        #expect(haOnly.home.devices.count == 1)
        #expect(haOnly.home.devices.first?.id == canonicalID)
        #expect(haOnly.routes[canonicalID]?.backend == .homeAssistant)
        #expect(haOnly.routes[canonicalID]?.sourceDeviceID == "ha-stable-light")
    }

    @Test("A fallback-only pair keeps its canonical id after a rename during source handoff")
    func fallbackPairCanonicalSurvivesRename() throws {
        let haLight = makeLight(
            id: "ha-renamed-floor-light",
            name: "落地灯",
            roomId: "study",
            roomName: "书房",
            model: "vendor.floor.light"
        )
        let miLight = makeLight(
            id: "777000111",
            name: "落地灯",
            roomId: "mi_room_study",
            roomName: "书房",
            model: "xiaomi.floor.light"
        )
        let haIdentity = makeIdentity(
            model: haLight.model,
            name: haLight.name,
            roomName: haLight.roomName,
            kind: .light
        )
        let miIdentity = makeIdentity(
            model: miLight.model,
            name: miLight.name,
            roomName: miLight.roomName,
            kind: .light
        )
        let both = DeviceDeduplicator.merge(
            homeAssistant: makeHome(devices: [haLight], identities: [haLight.id: haIdentity]),
            xiaomiCloud: makeHome(devices: [miLight], identities: [miLight.id: miIdentity])
        )
        let canonicalID = try #require(both.home.devices.first?.id)
        #expect(canonicalID == "ha-renamed-floor-light")

        let renamedMi = makeLight(
            id: "777000111",
            name: "阳台灯",
            roomId: "mi_room_balcony",
            roomName: "阳台",
            model: "xiaomi.balcony.light"
        )
        let renamedMiIdentity = makeIdentity(
            model: renamedMi.model,
            name: renamedMi.name,
            roomName: renamedMi.roomName,
            kind: .light
        )
        let miOnly = DeviceDeduplicator.merge(
            homeAssistant: nil,
            xiaomiCloud: makeHome(devices: [renamedMi], identities: [renamedMi.id: renamedMiIdentity]),
            canonical: both.canonical,
            rooms: both.rooms
        )
        #expect(miOnly.home.devices.first?.id == canonicalID)
        #expect(miOnly.routes[canonicalID]?.backend == .xiaomiCloud)

        let renamedHA = makeLight(
            id: "ha-renamed-floor-light",
            name: "阳台灯",
            roomId: "balcony",
            roomName: "阳台",
            model: "vendor.balcony.light"
        )
        let renamedHAIdentity = makeIdentity(
            model: renamedHA.model,
            name: renamedHA.name,
            roomName: renamedHA.roomName,
            kind: .light
        )
        let haOnly = DeviceDeduplicator.merge(
            homeAssistant: makeHome(devices: [renamedHA], identities: [renamedHA.id: renamedHAIdentity]),
            xiaomiCloud: nil,
            canonical: both.canonical,
            rooms: both.rooms
        )
        #expect(haOnly.home.devices.first?.id == canonicalID)
        #expect(haOnly.routes[canonicalID]?.backend == .homeAssistant)
    }

    @Test("Same-room same-model sibling does not hijack canonical ID via fallback key")
    func siblingDoesNotHijackCanonicalID() throws {
        let haLightA = makeLight(id: "ha-light-a", name: "筒灯A", roomId: "living_room", roomName: "客厅", model: "yeelink.light.spot1")
        let haLightB = makeLight(id: "ha-light-b", name: "筒灯B", roomId: "living_room", roomName: "客厅", model: "yeelink.light.spot1")
        let miLightA = makeLight(id: "111000111", name: "筒灯A", roomId: "mi_living", roomName: "客厅", model: "yeelink.light.spot1")

        let haHome = makeHome(
            devices: [haLightA, haLightB],
            identities: [
                haLightA.id: makeIdentity(dids: ["111000111"], model: haLightA.model, name: haLightA.name, roomName: "客厅", kind: .light),
                haLightB.id: makeIdentity(dids: ["222000222"], model: haLightB.model, name: haLightB.name, roomName: "客厅", kind: .light),
            ]
        )
        let miHome = makeHome(
            devices: [miLightA],
            identities: [
                miLightA.id: makeIdentity(dids: ["111000111"], model: miLightA.model, name: miLightA.name, roomName: "客厅", kind: .light),
            ]
        )

        let first = DeviceDeduplicator.merge(
            homeAssistant: haHome,
            xiaomiCloud: miHome,
            knownPreferenceIDs: ["ha-light-a"]
        )
        #expect(Set(first.home.devices.map(\.id)) == Set(["ha-light-a", "ha-light-b"]))
        #expect(first.canonical.assignments["fallback-model:客厅|yeelink.light.spot1|light"] == nil)

        // Even if only Light B remains in a later HA-only snapshot, it keeps its own ID and never steals ha-light-a.
        let bOnlyHome = makeHome(
            devices: [haLightB],
            identities: [
                haLightB.id: makeIdentity(dids: ["222000222"], model: haLightB.model, name: haLightB.name, roomName: "客厅", kind: .light),
            ]
        )
        let second = DeviceDeduplicator.merge(
            homeAssistant: bOnlyHome,
            xiaomiCloud: nil,
            canonical: first.canonical
        )
        #expect(second.home.devices.map(\.id) == ["ha-light-b"])
    }

    @Test("DID hardware match pairs before shared gateway MAC address")
    func didPassRunsBeforeSharedGatewayMAC() throws {
        let sharedMAC = "aabbccddeeff"
        let haSubDevice = makeLight(id: "ha-sub-1", name: "子设备灯", roomId: "living_room", roomName: "客厅")
        let miSubDevice1 = makeLight(id: "888000111", name: "子设备灯", roomId: "mi_living", roomName: "客厅")
        let miSubDevice2 = makeLight(id: "888000222", name: "走廊灯", roomId: "mi_hall", roomName: "走廊")

        let haHome = makeHome(
            devices: [haSubDevice],
            identities: [
                haSubDevice.id: makeIdentity(
                    dids: ["888000111"],
                    macs: [sharedMAC],
                    model: haSubDevice.model,
                    name: haSubDevice.name,
                    roomName: "客厅",
                    kind: .light
                )
            ]
        )
        let miHome = makeHome(
            devices: [miSubDevice1, miSubDevice2],
            identities: [
                miSubDevice1.id: makeIdentity(
                    dids: ["888000111"],
                    macs: [sharedMAC],
                    model: miSubDevice1.model,
                    name: miSubDevice1.name,
                    roomName: "客厅",
                    kind: .light
                ),
                miSubDevice2.id: makeIdentity(
                    dids: ["888000222"],
                    macs: [sharedMAC],
                    model: miSubDevice2.model,
                    name: miSubDevice2.name,
                    roomName: "走廊",
                    kind: .light
                ),
            ]
        )

        let result = DeviceDeduplicator.merge(homeAssistant: haHome, xiaomiCloud: miHome)
        #expect(result.home.devices.count == 2)
        #expect(Set(result.home.devices.map(\.id)) == Set(["ha-sub-1", "888000222"]))
    }

    @Test("A source pin overrides the automatic winner while the pinned source is online")
    func pinnedSourceOverridesWinner() throws {
        let haLight = makeLight(id: "ha-pinned-light", name: "客厅灯", roomId: "living_room", roomName: "客厅")
        let miLight = makeLight(id: "555666777", name: "吸顶灯", roomId: "mi_room_1", roomName: "客厅", model: "xiaomi.light")
        let haHome = makeHome(
            devices: [haLight],
            identities: [
                haLight.id: makeIdentity(
                    dids: DeviceIdentityNormalizer.didCandidates(from: ["xiaomi_home_555666777"]),
                    model: haLight.model,
                    name: haLight.name,
                    roomName: haLight.roomName,
                    kind: .light
                )
            ]
        )
        let miHome = makeHome(
            devices: [miLight],
            identities: [
                miLight.id: makeIdentity(
                    dids: ["555666777"],
                    model: miLight.model,
                    name: miLight.name,
                    roomName: miLight.roomName,
                    kind: .light
                )
            ]
        )

        let automatic = DeviceDeduplicator.merge(homeAssistant: haHome, xiaomiCloud: miHome)
        let cardID = try #require(automatic.home.devices.first?.id)
        #expect(automatic.home.deviceBackends[cardID] == .homeAssistant)
        #expect(automatic.home.pairedDeviceIDs.contains(cardID))

        let pinned = DeviceDeduplicator.merge(
            homeAssistant: haHome,
            xiaomiCloud: miHome,
            pinnedBackends: [cardID: .xiaomiCloud]
        )
        #expect(pinned.home.deviceBackends[cardID] == .xiaomiCloud)
        #expect(pinned.routes[cardID]?.sourceDeviceID == miLight.id)
        #expect(pinned.routes[cardID]?.sourceDevice == miLight)
    }

    @Test("A pin falls back to the online source when the pinned source is offline")
    func pinFallsBackWhenPinnedSourceOffline() throws {
        let haLight = makeLight(
            id: "ha-offline-pinned",
            name: "客厅灯",
            roomId: "living_room",
            roomName: "客厅",
            isOnline: false
        )
        let miLight = makeLight(id: "555666778", name: "吸顶灯", roomId: "mi_room_1", roomName: "客厅", model: "xiaomi.light")
        let haHome = makeHome(
            devices: [haLight],
            identities: [
                haLight.id: makeIdentity(
                    dids: DeviceIdentityNormalizer.didCandidates(from: ["xiaomi_home_555666778"]),
                    model: haLight.model,
                    name: haLight.name,
                    roomName: haLight.roomName,
                    kind: .light
                )
            ]
        )
        let miHome = makeHome(
            devices: [miLight],
            identities: [
                miLight.id: makeIdentity(
                    dids: ["555666778"],
                    model: miLight.model,
                    name: miLight.name,
                    roomName: miLight.roomName,
                    kind: .light
                )
            ]
        )

        let automatic = DeviceDeduplicator.merge(homeAssistant: haHome, xiaomiCloud: miHome)
        let cardID = try #require(automatic.home.devices.first?.id)
        #expect(automatic.home.deviceBackends[cardID] == .xiaomiCloud)

        let pinned = DeviceDeduplicator.merge(
            homeAssistant: haHome,
            xiaomiCloud: miHome,
            pinnedBackends: [cardID: .homeAssistant]
        )
        #expect(pinned.home.deviceBackends[cardID] == .xiaomiCloud)
        #expect(pinned.routes[cardID]?.sourceDeviceID == miLight.id)
    }

    @Test("A pin is honored when both sources are offline")
    func pinHonoredWhenBothSourcesOffline() throws {
        let haLight = makeLight(id: "ha-offline-1", name: "客厅灯", roomId: "living_room", roomName: "客厅", isOnline: false, isOn: true)
        let miLight = makeLight(id: "555666779", name: "客厅灯", roomId: "mi_room_1", roomName: "客厅", model: "xiaomi.light", isOnline: false, isOn: false)
        let haHome = makeHome(
            devices: [haLight],
            identities: [
                haLight.id: makeIdentity(
                    dids: DeviceIdentityNormalizer.didCandidates(from: ["xiaomi_home_555666779"]),
                    model: haLight.model, name: haLight.name, roomName: haLight.roomName, kind: .light
                )
            ]
        )
        let miHome = makeHome(
            devices: [miLight],
            identities: [
                miLight.id: makeIdentity(
                    dids: ["555666779"],
                    model: miLight.model, name: miLight.name, roomName: miLight.roomName, kind: .light
                )
            ]
        )

        let automatic = DeviceDeduplicator.merge(homeAssistant: haHome, xiaomiCloud: miHome)
        let cardID = try #require(automatic.home.devices.first?.id)
        #expect(automatic.home.deviceBackends[cardID] == .homeAssistant)

        let pinned = DeviceDeduplicator.merge(
            homeAssistant: haHome,
            xiaomiCloud: miHome,
            pinnedBackends: [cardID: .xiaomiCloud]
        )
        #expect(pinned.home.deviceBackends[cardID] == .xiaomiCloud)
        #expect(pinned.routes[cardID]?.sourceDeviceID == miLight.id)
    }

    @Test("A stale online HA virtual light group becomes offline/off when all members are offline")
    func pairedVirtualLightGroupWithOfflineMembersTurnsOfflineAndOff() throws {
        let haGroup = makeLight(id: "ha-group-1", name: "客厅灯", roomId: "ha-living", roomName: "客厅", model: "mijia.light.group3", isOnline: true, isOn: true)
        let haM1 = makeLight(id: "ha-m1", name: "客厅大吸顶灯", roomId: "ha-living", roomName: "客厅", model: "yeelink.light.ceiling19", isOnline: false, isOn: false)
        let haM2 = makeLight(id: "ha-m2", name: "客厅小吸顶灯", roomId: "ha-living", roomName: "客厅", model: "yeelink.light.ceiling20", isOnline: false, isOn: false)
        let haHome = makeHome(
            devices: [haGroup, haM1, haM2],
            identities: [
                haGroup.id: makeIdentity(dids: DeviceIdentityNormalizer.didCandidates(from: ["cn_group_2039326"]), model: "mijia.light.group3", name: "客厅灯", roomName: "客厅", kind: .light),
                haM1.id: makeIdentity(dids: ["362590071"], model: haM1.model, name: haM1.name, roomName: "客厅", kind: .light),
                haM2.id: makeIdentity(dids: ["556738192"], model: haM2.model, name: haM2.name, roomName: "客厅", kind: .light),
            ]
        )

        let miGroup = makeLight(id: "group.2039326", name: "客厅灯", roomId: "mi-living", roomName: "客厅", model: "mijia.light.group3", isOnline: false, isOn: false)
        let miM1 = makeLight(id: "362590071", name: "客厅大吸顶灯", roomId: "mi-living", roomName: "客厅", model: "yeelink.light.ceiling19", isOnline: false, isOn: false)
        let miM2 = makeLight(id: "556738192", name: "客厅小吸顶灯", roomId: "mi-living", roomName: "客厅", model: "yeelink.light.ceiling20", isOnline: false, isOn: false)
        var miHome = makeHome(
            devices: [miGroup, miM1, miM2],
            identities: [
                miGroup.id: makeIdentity(dids: ["group.2039326"], model: "mijia.light.group3", name: "客厅灯", roomName: "客厅", kind: .light),
                miM1.id: makeIdentity(dids: ["362590071"], model: miM1.model, name: miM1.name, roomName: "客厅", kind: .light),
                miM2.id: makeIdentity(dids: ["556738192"], model: miM2.model, name: miM2.name, roomName: "客厅", kind: .light),
            ]
        )
        miHome.lightGroupOwners = ["362590071": "group.2039326", "556738192": "group.2039326"]

        let automatic = DeviceDeduplicator.merge(homeAssistant: haHome, xiaomiCloud: miHome)
        let groupCard = try #require(automatic.home.devices.first(where: { $0.name == "客厅灯" }))
        #expect(!groupCard.isOnline)
        #expect(!groupCard.isActiveOn)

        let pinned = DeviceDeduplicator.merge(
            homeAssistant: haHome,
            xiaomiCloud: miHome,
            pinnedBackends: [groupCard.id: .xiaomiCloud]
        )
        #expect(pinned.home.deviceBackends[groupCard.id] == .xiaomiCloud)
        #expect(pinned.routes[groupCard.id]?.sourceDeviceID == "group.2039326")
    }

    @Test("A virtual light group clears its on state when all online HA member lights are off")
    func pairedVirtualLightGroupClearsOnWhenOnlineMembersAreOff() throws {
        let haGroup = makeLight(id: "ha-group-2", name: "客厅灯", roomId: "ha-living", roomName: "客厅", model: "mijia.light.group3", isOnline: true, isOn: true)
        let haM1 = makeLight(id: "ha-m1-off", name: "客厅大吸顶灯", roomId: "ha-living", roomName: "客厅", model: "yeelink.light.ceiling19", isOnline: true, isOn: false)
        let haM2 = makeLight(id: "ha-m2-off", name: "客厅小吸顶灯", roomId: "ha-living", roomName: "客厅", model: "yeelink.light.ceiling20", isOnline: true, isOn: false)
        let haHome = makeHome(
            devices: [haGroup, haM1, haM2],
            identities: [
                haGroup.id: makeIdentity(dids: DeviceIdentityNormalizer.didCandidates(from: ["cn_group_999999"]), model: "mijia.light.group3", name: "客厅灯", roomName: "客厅", kind: .light),
                haM1.id: makeIdentity(dids: ["1110001"], model: haM1.model, name: haM1.name, roomName: "客厅", kind: .light),
                haM2.id: makeIdentity(dids: ["1110002"], model: haM2.model, name: haM2.name, roomName: "客厅", kind: .light),
            ]
        )

        let miGroup = makeLight(id: "group.999999", name: "客厅灯", roomId: "mi-living", roomName: "客厅", model: "mijia.light.group3", isOnline: true, isOn: true)
        let miM1 = makeLight(id: "1110001", name: "客厅大吸顶灯", roomId: "mi-living", roomName: "客厅", model: "yeelink.light.ceiling19", isOnline: true, isOn: false)
        let miM2 = makeLight(id: "1110002", name: "客厅小吸顶灯", roomId: "mi-living", roomName: "客厅", model: "yeelink.light.ceiling20", isOnline: true, isOn: false)
        var miHome = makeHome(
            devices: [miGroup, miM1, miM2],
            identities: [
                miGroup.id: makeIdentity(dids: ["group.999999"], model: "mijia.light.group3", name: "客厅灯", roomName: "客厅", kind: .light),
                miM1.id: makeIdentity(dids: ["1110001"], model: miM1.model, name: miM1.name, roomName: "客厅", kind: .light),
                miM2.id: makeIdentity(dids: ["1110002"], model: miM2.model, name: miM2.name, roomName: "客厅", kind: .light),
            ]
        )
        miHome.lightGroupOwners = ["1110001": "group.999999", "1110002": "group.999999"]

        let result = DeviceDeduplicator.merge(homeAssistant: haHome, xiaomiCloud: miHome)
        let groupCard = try #require(result.home.devices.first(where: { $0.name == "客厅灯" }))
        #expect(groupCard.isOnline)
        #expect(!groupCard.isActiveOn)
    }

    @Test("A Home Assistant light group that has lost its members shows offline and off while Mi still shows them on")
    func pairedVirtualLightGroupFollowsItsOwnMembers() throws {
        let haGroup = makeLight(id: "ha-group-3", name: "客厅灯", roomId: "ha-living", roomName: "客厅", model: "mijia.light.group3", isOnline: true, isOn: true)
        let haMember = makeLight(id: "ha-m1-lost", name: "客厅大吸顶灯", roomId: "ha-living", roomName: "客厅", model: "yeelink.light.ceiling19", isOnline: false, isOn: true)
        let haHome = makeHome(
            devices: [haGroup, haMember],
            identities: [
                haGroup.id: makeIdentity(dids: DeviceIdentityNormalizer.didCandidates(from: ["cn_group_777777"]), model: "mijia.light.group3", name: "客厅灯", roomName: "客厅", kind: .light),
                haMember.id: makeIdentity(dids: ["2220001"], model: haMember.model, name: haMember.name, roomName: "客厅", kind: .light),
            ]
        )

        let miGroup = makeLight(id: "group.777777", name: "客厅灯", roomId: "mi-living", roomName: "客厅", model: "mijia.light.group3", isOnline: false, isOn: false)
        let miMember = makeLight(id: "2220001", name: "客厅大吸顶灯", roomId: "mi-living", roomName: "客厅", model: "yeelink.light.ceiling19", isOnline: true, isOn: true)
        var miHome = makeHome(
            devices: [miGroup, miMember],
            identities: [
                miGroup.id: makeIdentity(dids: ["group.777777"], model: "mijia.light.group3", name: "客厅灯", roomName: "客厅", kind: .light),
                miMember.id: makeIdentity(dids: ["2220001"], model: miMember.model, name: miMember.name, roomName: "客厅", kind: .light),
            ]
        )
        miHome.lightGroupOwners = ["2220001": "group.777777"]

        let result = DeviceDeduplicator.merge(homeAssistant: haHome, xiaomiCloud: miHome)
        let groupCard = try #require(result.home.devices.first(where: { $0.name == "客厅灯" }))
        let memberCard = try #require(result.home.devices.first(where: { $0.name == "客厅大吸顶灯" }))
        #expect(result.routes[groupCard.id]?.backend == .homeAssistant)
        #expect(!groupCard.isOnline)
        guard case .light(let group) = groupCard.kind else {
            Issue.record("the group card is not a light")
            return
        }
        #expect(!group.isOn)
        #expect(result.routes[memberCard.id]?.backend == .xiaomiCloud)
        #expect(memberCard.isActiveOn)
    }

    @Test("Two HA entities sharing one DID with a single Mi device keep the unpaired HA entity visible (#25)")
    func sharedDIDWithSingleMiDeviceDoesNotSuppressSecondHAEntity() {
        let haLight1 = makeLight(id: "ha-sub-1", name: "一路灯", roomId: "living", roomName: "客厅", model: "lumi.switch.b2lacn02")
        let haLight2 = makeLight(id: "ha-sub-2", name: "二路灯", roomId: "living", roomName: "客厅", model: "lumi.switch.b2lacn02")
        let miSingle = makeLight(id: "55009911", name: "一路灯", roomId: "mi-living", roomName: "客厅", model: "lumi.switch.b2lacn02")

        let haHome = makeHome(
            devices: [haLight1, haLight2],
            identities: [
                haLight1.id: makeIdentity(dids: ["55009911"], model: haLight1.model, name: haLight1.name, roomName: "客厅", kind: .light),
                haLight2.id: makeIdentity(dids: ["55009911"], model: haLight2.model, name: haLight2.name, roomName: "客厅", kind: .light),
            ]
        )
        let miHome = makeHome(
            devices: [miSingle],
            identities: [
                miSingle.id: makeIdentity(dids: ["55009911"], model: miSingle.model, name: miSingle.name, roomName: "客厅", kind: .light),
            ]
        )

        let merged = DeviceDeduplicator.merge(homeAssistant: haHome, xiaomiCloud: miHome)
        #expect(merged.home.devices.count == 2)
        #expect(merged.home.devices.contains { $0.name == "一路灯" })
        #expect(merged.home.devices.contains { $0.name == "二路灯" })
    }

    @Test("A pinned source with stale telemetry yields to a fresh online source and reclaims routing when fresh again")
    func stalePinnedSourceYieldsToFreshOnlineSource() throws {
        let haLight = makeLight(id: "ha-fresh-light", name: "客厅灯", roomId: "living_room", roomName: "客厅")
        var staleMiLight = makeLight(id: "555666780", name: "客厅灯", roomId: "mi_room_1", roomName: "客厅", model: "xiaomi.light")
        staleMiLight.telemetryStale = true
        let haIdentity = makeIdentity(
            dids: DeviceIdentityNormalizer.didCandidates(from: ["xiaomi_home_555666780"]),
            model: haLight.model,
            name: haLight.name,
            roomName: haLight.roomName,
            kind: .light
        )
        let miIdentity = makeIdentity(
            dids: ["555666780"],
            model: staleMiLight.model,
            name: staleMiLight.name,
            roomName: staleMiLight.roomName,
            kind: .light
        )
        let haHome = makeHome(devices: [haLight], identities: [haLight.id: haIdentity])
        let staleMiHome = makeHome(devices: [staleMiLight], identities: [staleMiLight.id: miIdentity])

        let automatic = DeviceDeduplicator.merge(homeAssistant: haHome, xiaomiCloud: staleMiHome)
        let cardID = try #require(automatic.home.devices.first?.id)

        let whileStale = DeviceDeduplicator.merge(
            homeAssistant: haHome,
            xiaomiCloud: staleMiHome,
            pinnedBackends: [cardID: .xiaomiCloud]
        )
        #expect(whileStale.home.deviceBackends[cardID] == .homeAssistant)
        #expect(whileStale.routes[cardID]?.backend == .homeAssistant)
        #expect(whileStale.routes[cardID]?.sourceDeviceID == haLight.id)
        #expect(whileStale.home.devices.first?.telemetryStale == false)

        var freshMiLight = staleMiLight
        freshMiLight.telemetryStale = false
        let freshMiHome = makeHome(devices: [freshMiLight], identities: [freshMiLight.id: miIdentity])
        let onceFresh = DeviceDeduplicator.merge(
            homeAssistant: haHome,
            xiaomiCloud: freshMiHome,
            pinnedBackends: [cardID: .xiaomiCloud]
        )
        #expect(onceFresh.home.deviceBackends[cardID] == .xiaomiCloud)
        #expect(onceFresh.routes[cardID]?.backend == .xiaomiCloud)
        #expect(onceFresh.routes[cardID]?.sourceDeviceID == freshMiLight.id)
    }

    // MARK: - Cross-source preference adoption (#24)

    private func makePairableHomes(sharedDID: String) -> (ha: SynthesizedHome, mi: SynthesizedHome) {
        let haLight = makeLight(id: "ha-light-a", name: "筒灯", roomId: "living_room", roomName: "客厅")
        let miLight = makeLight(id: "111000111", name: "筒灯", roomId: "mi_living", roomName: "客厅")
        let haHome = makeHome(
            devices: [haLight],
            identities: [haLight.id: makeIdentity(
                dids: [sharedDID], model: haLight.model, name: haLight.name, roomName: haLight.roomName, kind: .light
            )]
        )
        let miHome = makeHome(
            devices: [miLight],
            identities: [miLight.id: makeIdentity(
                dids: [sharedDID], model: miLight.model, name: miLight.name, roomName: miLight.roomName, kind: .light
            )]
        )
        return (haHome, miHome)
    }

    @Test("A pair with preference history on both sides reports the Mi id for adoption (#24)")
    func bothSidesKnownReportsTheOrphanedPreferenceID() throws {
        let (haHome, miHome) = makePairableHomes(sharedDID: "111000111")
        let result = DeviceDeduplicator.merge(
            homeAssistant: haHome,
            xiaomiCloud: miHome,
            knownPreferenceIDs: ["ha-light-a", "111000111"]
        )
        #expect(result.home.devices.map(\.id) == ["ha-light-a"])
        #expect(result.home.preferenceAdoptions == ["ha-light-a": "111000111"])
    }

    @Test("A pair with history on only one side adopts nothing because the canonical id already carries it (#24)")
    func oneSideKnownReportsNoAdoption() throws {
        let (haHome, miHome) = makePairableHomes(sharedDID: "111000111")

        // Mi-only history: the Mi id wins the canonical choice, so nothing is orphaned.
        let miFirst = DeviceDeduplicator.merge(
            homeAssistant: haHome,
            xiaomiCloud: miHome,
            knownPreferenceIDs: ["111000111"]
        )
        #expect(miFirst.home.devices.map(\.id) == ["111000111"])
        #expect(miFirst.home.preferenceAdoptions.isEmpty)

        // HA-only history: the HA id is canonical, so nothing is orphaned either.
        let haFirst = DeviceDeduplicator.merge(
            homeAssistant: haHome,
            xiaomiCloud: miHome,
            knownPreferenceIDs: ["ha-light-a"]
        )
        #expect(haFirst.home.devices.map(\.id) == ["ha-light-a"])
        #expect(haFirst.home.preferenceAdoptions.isEmpty)
    }

    @Test("A canonical registry that already picked the Mi id reports the HA id for adoption (#24)")
    func registryChosenMiIDReportsHAOrphan() throws {
        let (haHome, miHome) = makePairableHomes(sharedDID: "111000111")
        // First merge seeds the registry while only the Mi id holds history.
        let first = DeviceDeduplicator.merge(
            homeAssistant: haHome,
            xiaomiCloud: miHome,
            knownPreferenceIDs: ["111000111"]
        )
        // Later the user also saves HA-side history; the registry keeps the Mi canonical id, so the
        // HA id's preferences become the orphan that must merge onto the card.
        let second = DeviceDeduplicator.merge(
            homeAssistant: haHome,
            xiaomiCloud: miHome,
            canonical: first.canonical,
            knownPreferenceIDs: ["ha-light-a", "111000111"]
        )
        #expect(second.home.devices.map(\.id) == ["111000111"])
        #expect(second.home.preferenceAdoptions == ["111000111": "ha-light-a"])
    }

    @Test("Unpaired cards never report a preference adoption (#24)")
    func unpairedCardsReportNoAdoption() throws {
        let haLight = makeLight(id: "ha-lone", name: "走廊灯", roomId: "hall", roomName: "走廊")
        let haHome = makeHome(
            devices: [haLight],
            identities: [haLight.id: makeIdentity(
                dids: ["777000777"], model: haLight.model, name: haLight.name, roomName: haLight.roomName, kind: .light
            )]
        )
        let result = DeviceDeduplicator.merge(
            homeAssistant: haHome,
            xiaomiCloud: nil,
            knownPreferenceIDs: ["ha-lone", "777000777"]
        )
        #expect(result.home.devices.map(\.id) == ["ha-lone"])
        #expect(result.home.preferenceAdoptions.isEmpty)
    }

    @Test("Dual-source merge preserves source MAC identities under canonical card IDs")
    @MainActor
    func dualSourcePreservesDeviceIdentities() throws {
        let tvSpec = TVSpec(mediaEntityId: "media_player.living_tv", state: "on", volumePercent: 20)
        let haTV = SmartDevice(id: "ha-tv-1", name: "客厅大屏", roomId: "living", roomName: "客厅", model: "xiaomi.tv.e1", isOnline: true, kind: .tv(tvSpec))
        let miTV = SmartDevice(id: "888000888", name: "小米客厅电视", roomId: "mi_living", roomName: "客厅", model: "xiaomi.tv.e1", isOnline: true, kind: .tv(tvSpec))
        let miOnlyTV = SmartDevice(id: "999000999", name: "卧室电视", roomId: "bedroom", roomName: "卧室", model: "xiaomi.tv.s1", isOnline: true, kind: .tv(tvSpec))
        let haHome = makeHome(devices: [haTV], identities: [haTV.id: makeIdentity(dids: ["888000888"], macs: ["AA:BB:CC:DD:EE:01"], model: haTV.model, name: haTV.name, roomName: haTV.roomName, kind: .tv)])
        let miHome = makeHome(devices: [miTV, miOnlyTV], identities: [
            miTV.id: makeIdentity(dids: ["888000888"], macs: ["AA:BB:CC:DD:EE:02"], model: miTV.model, name: miTV.name, roomName: miTV.roomName, kind: .tv),
            miOnlyTV.id: makeIdentity(dids: ["999000999"], macs: ["11:22:33:44:55:66"], model: miOnlyTV.model, name: miOnlyTV.name, roomName: miOnlyTV.roomName, kind: .tv)
        ])
        let result = DeviceDeduplicator.merge(homeAssistant: haHome, xiaomiCloud: miHome)
        #expect(result.home.deviceIdentities["ha-tv-1"]?.macAddresses == ["aabbccddee01", "aabbccddee02"])
        #expect(result.home.deviceIdentities["999000999"]?.macAddresses == ["112233445566"])
    }

    // MARK: - MBH-01: Out-of-scope witnesses prevent cross-home fallback pairing

    private func makeMiLamp(_ did: String, room: String = "客厅", name: String = "客厅灯", model: String = "yeelink.light.ceiling1") -> SmartDevice {
        SmartDevice(
            id: did, name: name, roomId: "mi_\(room)", roomName: room, model: model, isOnline: true,
            kind: .light(LightSpec(entityId: "miot:\(did):2", isOn: true, brightnessPercent: 80))
        )
    }

    private func makeMiWitnessHome(
        visible: SmartDevice,
        witnesses: [DeviceSourceIdentity]
    ) -> SynthesizedHome {
        var home = makeHome(
            devices: [visible],
            identities: [visible.id: makeIdentity(dids: [visible.id], model: visible.model, name: visible.name, roomName: visible.roomName, kind: .light)]
        )
        home.outOfScopeIdentities = witnesses
        return home
    }

    @Test("MBH-01: Two Mi homes with same room/model/kind never cross-home fallback-pair with HA lamp")
    func crossHomeWitnessBlocksFallbackPairingAndIsolatesRoutes() async throws {
        let haLight = makeLight(id: "ha-living-lamp", name: "客厅灯", roomId: "living", roomName: "客厅", model: "yeelink.light.ceiling1")
        let haHome = makeHome(devices: [haLight], identities: [haLight.id: makeIdentity(model: haLight.model, name: haLight.name, roomName: "客厅", kind: .light)])
        let lampA = makeMiLamp("1001001")
        let lampB = makeMiLamp("2002002")
        // Witness kind is `.sensor` (spec not loaded for hidden home) to verify kind-agnostic blocking.
        let witnessA = makeIdentity(dids: [lampA.id], model: lampA.model, name: lampA.name, roomName: "客厅", kind: .sensor)
        let witnessB = makeIdentity(dids: [lampB.id], model: lampB.model, name: lampB.name, roomName: "客厅", kind: .sensor)

        for (selectedMi, expectedMiID) in [
            (makeMiWitnessHome(visible: lampA, witnesses: [witnessB]), lampA.id),
            (makeMiWitnessHome(visible: lampB, witnesses: [witnessA]), lampB.id),
        ] {
            let result = DeviceDeduplicator.merge(homeAssistant: haHome, xiaomiCloud: selectedMi)
            #expect(result.home.devices.count == 2)
            #expect(result.home.pairedDeviceIDs.isEmpty)
            #expect(result.routes[haLight.id]?.backend == .homeAssistant)
            #expect(result.routes[haLight.id]?.sourceDeviceID == haLight.id)
            #expect(result.routes[expectedMiID]?.backend == .xiaomiCloud)
            #expect(result.routes[expectedMiID]?.sourceDeviceID == expectedMiID)
            #expect(result.routes.count == 2 && result.home.rooms.count == 1)

            // Verify a command to the Mi card executes ONLY on Mi and never targets HA.
            let haProvider = WitnessRecordingHomeProvider(snapshot: haHome)
            let miProvider = WitnessRecordingHomeProvider(snapshot: selectedMi)
            let dual = DualSourceHomeProvider(homeAssistant: haProvider, xiaomiCloud: miProvider)
            let stream = dual.events()
            let mergedSnap = try #require(await { () async -> SynthesizedHome? in
                for await event in stream {
                    if case .snapshotUpdated(let snap) = event, snap.devices.count == 2 { return snap }
                }
                return nil
            }())
            let miCard = try #require(mergedSnap.devices.first(where: { $0.id == expectedMiID }))
            guard case .light(let miSpec) = miCard.kind else {
                Issue.record("expected Mi light card"); await dual.shutdown(); return
            }
            try await dual.execute(.setLightPower(entityId: miSpec.entityId, isOn: false))
            #expect(await haProvider.executedCommands.isEmpty)
            #expect(await miProvider.executedCommands == [.setLightPower(entityId: "miot:\(expectedMiID):2", isOn: false)])
            await dual.shutdown()
        }
    }

    @Test("MBH-01: HA lamp sharing DID with hidden home-A device never fallback-pairs with home-B lamp")
    func haSharingDIDWithHiddenWitnessNeverFallbackPairsWithVisibleOtherHome() throws {
        let haFromA = makeLight(id: "ha-lamp-a", name: "客厅灯", roomId: "living", roomName: "客厅", model: "yeelink.light.ceiling1")
        let miFromB = makeMiLamp("2002002")
        let haHome = makeHome(devices: [haFromA], identities: [haFromA.id: makeIdentity(dids: ["1001001"], model: haFromA.model, name: haFromA.name, roomName: "客厅", kind: .light)])
        let miHome = makeMiWitnessHome(visible: miFromB, witnesses: [makeIdentity(dids: ["1001001"], model: "xiaomi.light.other", name: "卧室灯", roomName: "卧室", kind: .sensor)])

        let result = DeviceDeduplicator.merge(homeAssistant: haHome, xiaomiCloud: miHome)
        #expect(result.home.devices.count == 2 && result.home.pairedDeviceIDs.isEmpty)
        #expect(result.routes[haFromA.id]?.backend == .homeAssistant)
        #expect(result.routes[miFromB.id]?.backend == .xiaomiCloud)

        // Rule 4b: once HA-A accounts for the hidden witness by DID, an unpaired HA-B lamp can pair with Mi-B.
        let haFromB = makeLight(id: "ha-lamp-b", name: "客厅灯", roomId: "living", roomName: "客厅", model: "yeelink.light.ceiling1")
        let twoHA = makeHome(devices: [haFromA, haFromB], identities: [
            haFromA.id: makeIdentity(dids: ["1001001"], model: haFromA.model, name: haFromA.name, roomName: "客厅", kind: .light),
            haFromB.id: makeIdentity(model: haFromB.model, name: haFromB.name, roomName: "客厅", kind: .light),
        ])
        let miSameModelWitness = makeMiWitnessHome(visible: miFromB, witnesses: [makeIdentity(dids: ["1001001"], model: "yeelink.light.ceiling1", name: "客厅灯", roomName: "客厅", kind: .sensor)])
        let accounted = DeviceDeduplicator.merge(homeAssistant: twoHA, xiaomiCloud: miSameModelWitness)
        #expect(accounted.home.devices.count == 2)
        #expect(accounted.home.pairedDeviceIDs == [haFromB.id])
        #expect(accounted.miCanonicalIDs[miFromB.id] == haFromB.id && accounted.haCanonicalIDs[haFromA.id] == haFromA.id)
    }

    @Test("MBH-01: Hardware DID pairing, disjoint witnesses, and single/no-selection fallback stay intact")
    func hardwarePairingDisjointWitnessesAndSingleHomeBehavior() throws {
        let haLight = makeLight(id: "ha-living", name: "客厅灯", roomId: "living", roomName: "客厅", model: "yeelink.light.ceiling1")
        // 3) Same DID, different room names, device visible in selected home → hardware pairing still succeeds.
        let miStudy = makeMiLamp("2002002", room: "书房", name: "书房灯")
        let hw = DeviceDeduplicator.merge(
            homeAssistant: makeHome(devices: [haLight], identities: [haLight.id: makeIdentity(dids: ["2002002"], model: haLight.model, name: haLight.name, roomName: "客厅", kind: .light)]),
            xiaomiCloud: makeMiWitnessHome(visible: miStudy, witnesses: [makeIdentity(dids: ["1001001"], model: haLight.model, name: "客厅灯", roomName: "客厅", kind: .sensor)])
        )
        #expect(hw.home.devices.count == 1 && hw.home.pairedDeviceIDs.count == 1)

        // 4) Hidden home A has only a disjoint bedroom device → fallback still pairs living room lamp.
        let haFallbackHome = makeHome(devices: [haLight], identities: [haLight.id: makeIdentity(model: haLight.model, name: haLight.name, roomName: "客厅", kind: .light)])
        let miLiving = makeMiLamp("2002002")
        let disjoint = DeviceDeduplicator.merge(
            homeAssistant: haFallbackHome,
            xiaomiCloud: makeMiWitnessHome(visible: miLiving, witnesses: [makeIdentity(dids: ["1001001"], model: "xiaomi.light.bedside", name: "卧室台灯", roomName: "卧室", kind: .sensor)])
        )
        #expect(disjoint.home.devices.count == 1 && disjoint.home.pairedDeviceIDs.count == 1)

        // 5) Single home / no selection (empty witnesses) → fallback pairs as today.
        let single = DeviceDeduplicator.merge(homeAssistant: haFallbackHome, xiaomiCloud: makeMiWitnessHome(visible: miLiving, witnesses: []))
        #expect(single.home.devices.count == 1 && single.home.pairedDeviceIDs.count == 1)
    }

    @Test("MBH-01: Poisoned registry from old cross-home bug separates both cards with distinct canonical IDs and routes")
    func poisonedRegistrySeparatesCardsAndPreventsFallbackIDInheritance() throws {
        let haLight = makeLight(id: "ha-living-lamp", name: "客厅灯", roomId: "living", roomName: "客厅", model: "yeelink.light.ceiling1")
        let miLightB = makeMiLamp("2002002")
        let haHome = makeHome(devices: [haLight], identities: [haLight.id: makeIdentity(model: haLight.model, name: haLight.name, roomName: "客厅", kind: .light)])
        let miHomeB = makeMiWitnessHome(visible: miLightB, witnesses: [makeIdentity(dids: ["1001001"], model: "yeelink.light.ceiling1", name: "客厅灯", roomName: "客厅", kind: .sensor)])
        let poisoned = CanonicalDeviceRegistry(assignments: [
            "pair:ha-living-lamp|2002002": "ha-living-lamp",
            "ha:ha-living-lamp": "ha-living-lamp",
            "mi:2002002": "ha-living-lamp",
            "fallback-model:客厅|yeelinklightceiling1|light": "ha-living-lamp",
            "fallback-name:客厅|客厅灯|light": "ha-living-lamp",
        ])

        let result = DeviceDeduplicator.merge(homeAssistant: haHome, xiaomiCloud: miHomeB, canonical: poisoned)
        #expect(result.home.devices.count == 2 && result.home.pairedDeviceIDs.isEmpty)
        let haCanonical = try #require(result.haCanonicalIDs[haLight.id])
        let miCanonical = try #require(result.miCanonicalIDs[miLightB.id])
        #expect(haCanonical == haLight.id && miCanonical == miLightB.id && haCanonical != miCanonical)
        #expect(result.routes[haCanonical]?.backend == .homeAssistant && result.routes[haCanonical]?.sourceDeviceID == haLight.id)
        #expect(result.routes[miCanonical]?.backend == .xiaomiCloud && result.routes[miCanonical]?.sourceDeviceID == miLightB.id)

        // Rule 4d: even when HA is absent, home-B lamp never inherits home-A's canonical ID via fallback key.
        let fallbackOnly = CanonicalDeviceRegistry(assignments: [
            "fallback-model:客厅|yeelinklightceiling1|light": "ha-living-lamp",
            "fallback-name:客厅|客厅灯|light": "ha-living-lamp",
        ])
        let miOnly = DeviceDeduplicator.merge(homeAssistant: nil, xiaomiCloud: miHomeB, canonical: fallbackOnly)
        #expect(miOnly.home.devices.map(\.id) == [miLightB.id])
    }

    @Test("MBH-01: MiCloudProvider emits out-of-scope witnesses and MiAccountsProvider drops shared visible dids")
    func providersEmitAndMergeOutOfScopeWitnesses() async throws {
        let lightSpec = MiotDeviceSpec(
            type: "urn:miot-spec-v2:device:light:0000A001:yeelink-ceiling22:1",
            services: [MiotService(iid: 2, type: "urn:miot-spec-v2:service:light:00007802:yeelink-ceiling22:1", properties: [
                MiotProperty(iid: 1, type: "urn:miot-spec-v2:property:on:00000006:yeelink-ceiling22:1", format: "bool", access: ["read", "write"])
            ], actions: [])]
        )
        let specs = WitnessStubSpecSource(specs: ["yeelink.light.ceiling22": lightSpec])
        let sessionA = MiSession(userId: "10001", cUserId: "c1", ssecurity: "c2VjcmV0", serviceToken: "tokA", region: "cn")
        let sessionB = MiSession(userId: "20002", cUserId: "c2", ssecurity: "c2VjcmV0", serviceToken: "tokB", region: "cn")
        let devA = MiDeviceRecord(did: "1001001", name: "吸顶灯", model: "yeelink.light.ceiling22", isOnline: true, mac: "AA:BB:CC:DD:EE:01")
        let devASplit = MiDeviceRecord(did: "1001001.s2", name: "左键", model: "yeelink.light.ceiling22", isOnline: true, splitParentDid: "1001001", splitSiid: 2, mac: "AA:BB:CC:DD:EE:01")
        let devB = MiDeviceRecord(did: "2002002", name: "吸顶灯", model: "yeelink.light.ceiling22", isOnline: true, mac: "AA:BB:CC:DD:EE:02")
        let twoHomeAPI = WitnessStubMiCloudAPI(
            devices: [devA, devASplit, devB],
            rooms: [
                MiRoom(id: "r-a", name: "客厅", dids: ["1001001"], homeId: "home-a", homeName: "A 家"),
                MiRoom(id: "r-b", name: "客厅", dids: ["2002002"], homeId: "home-b", homeName: "B 家"),
            ],
            values: [MiotPropKey(did: "2002002", siid: 2, piid: 1): .bool(true)]
        )

        func snapshotFor(api: WitnessStubMiCloudAPI, selected: String?) async throws -> SynthesizedHome {
            let provider = MiCloudProvider(
                sessionLoader: { sessionA }, apiFactory: { _ in api }, specSource: specs, localClient: nil,
                pollInterval: .seconds(300), closedPollInterval: .seconds(300), selectedHomeLoader: { selected }
            )
            let snap = try #require(await firstSnapshot(from: provider))
            await provider.shutdown()
            return snap
        }

        let selectedB = try await snapshotFor(api: twoHomeAPI, selected: "home-b")
        #expect(selectedB.devices.map(\.id) == ["2002002"] && selectedB.outOfScopeIdentities.count == 2)
        let parentWitness = try #require(selectedB.outOfScopeIdentities.first(where: { $0.dids == ["1001001"] }))
        #expect(parentWitness.macAddresses == ["aabbccddee01"] && parentWitness.roomName == "客厅" && parentWitness.name == "客厅吸顶灯")
        let splitWitness = try #require(selectedB.outOfScopeIdentities.first(where: { $0.dids == ["1001001.s2"] }))
        #expect(splitWitness.macAddresses.isEmpty && splitWitness.roomName == "客厅")
        #expect(try await snapshotFor(api: twoHomeAPI, selected: nil).outOfScopeIdentities.isEmpty)
        let singleAPI = WitnessStubMiCloudAPI(devices: [devB], rooms: [MiRoom(id: "r-b", name: "客厅", dids: ["2002002"], homeId: "home-b", homeName: "B 家")], values: [MiotPropKey(did: "2002002", siid: 2, piid: 1): .bool(true)])
        #expect(try await snapshotFor(api: singleAPI, selected: "home-b").outOfScopeIdentities.isEmpty)

        // MiAccountsProvider drops witnesses whose did is visible through another account and dedupes by did.
        let accountA = MiAccount(session: sessionA)
        let accountB = MiAccount(session: sessionB)
        let sharedDev = MiDeviceRecord(did: "9000001", name: "共享灯", model: "yeelink.light.ceiling22", isOnline: true)
        let hiddenOnlyA = MiDeviceRecord(did: "9000002", name: "客厅灯", model: "yeelink.light.ceiling22", isOnline: true)
        let dupHidden = MiDeviceRecord(did: "9000003", name: "次卧灯", model: "yeelink.light.ceiling22", isOnline: true)
        let visibleOnlyB = MiDeviceRecord(did: "9000004", name: "书房灯", model: "yeelink.light.ceiling22", isOnline: true)
        let apiA = WitnessStubMiCloudAPI(devices: [sharedDev, hiddenOnlyA, dupHidden], rooms: [MiRoom(id: "ra1", name: "客厅", dids: ["9000001", "9000002", "9000003"], homeId: "home-1", homeName: "家1")], values: [:])
        let apiB = WitnessStubMiCloudAPI(
            devices: [sharedDev, visibleOnlyB, dupHidden],
            rooms: [
                MiRoom(id: "rb2", name: "客厅", dids: ["9000001", "9000004"], homeId: "home-2", homeName: "家2"),
                MiRoom(id: "rb3", name: "次卧", dids: ["9000003"], homeId: "home-3", homeName: "家3"),
            ],
            values: [MiotPropKey(did: "9000001", siid: 2, piid: 1): .bool(true), MiotPropKey(did: "9000004", siid: 2, piid: 1): .bool(true)]
        )
        let multi = MiAccountsProvider(
            accounts: [accountA, accountB], apiFactory: { $0.userId == sessionA.userId ? apiA : apiB },
            specSource: specs, localClientFactory: { nil }, pollInterval: .seconds(300), closedPollInterval: .seconds(300),
            selectedHomeLoader: { MiAccountScope.id("home-2", account: accountB.id) }
        )
        let multiStream = multi.events()
        let mergedMulti = try #require(await { () async -> SynthesizedHome? in
            for await event in multiStream {
                if case .snapshotUpdated(let home) = event, home.isInitialLoadComplete,
                   Set(home.devices.map(\.id)) == Set(["9000001", "9000004"]) { return home }
            }
            return nil
        }())
        await multi.shutdown()
        let witnessDids = mergedMulti.outOfScopeIdentities.flatMap(\.dids)
        #expect(!witnessDids.contains("9000001") && !witnessDids.contains("9000004"))
        #expect(witnessDids.contains("9000002") && witnessDids.filter { $0 == "9000003" }.count == 1)
    }
}

private func firstSnapshot(from provider: MiCloudProvider) async -> SynthesizedHome? {
    let stream = provider.events()
    for await event in stream {
        if case .snapshotUpdated(let home) = event { return home }
    }
    return nil
}

private actor WitnessStubMiCloudAPI: MiCloudAPI {
    let devices: [MiDeviceRecord]
    let rooms: [MiRoom]
    let values: [MiotPropKey: JSONValue]
    init(devices: [MiDeviceRecord], rooms: [MiRoom], values: [MiotPropKey: JSONValue]) {
        self.devices = devices; self.rooms = rooms; self.values = values
    }
    func deviceList() async throws -> [MiDeviceRecord] { devices }
    func homeRooms() async throws -> [MiRoom] { rooms }
    func getProps(_ keys: [MiotPropKey]) async throws -> [MiotPropKey: JSONValue] { values.filter { keys.contains($0.key) } }
    func setProps(_ writes: [MiotPropWrite]) async throws {}
    func action(_ call: MiotActionCall) async throws {}
}

private struct WitnessStubSpecSource: MiotSpecSource {
    let specs: [String: MiotDeviceSpec]
    func spec(model: String, specType: String?) async throws -> MiotDeviceSpec? { specs[model] }
}

private actor WitnessRecordingHomeProvider: HomeProvider {
    let snapshot: SynthesizedHome
    private(set) var executedCommands: [DeviceCommand] = []
    init(snapshot: SynthesizedHome) { self.snapshot = snapshot }
    nonisolated func events() -> AsyncStream<HomeProviderEvent> {
        let snap = snapshot
        return AsyncStream { cont in cont.yield(.statusChanged(.connected)); cont.yield(.snapshotUpdated(snap)) }
    }
    func refreshNow() async {}
    func execute(_ command: DeviceCommand) async throws { executedCommands.append(command) }
}
