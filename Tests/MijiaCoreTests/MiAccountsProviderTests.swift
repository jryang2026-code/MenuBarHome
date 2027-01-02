import Foundation
import Testing
@testable import MijiaCore

struct MiAccountsProviderTests {
    private static let cn = MiAccount(session: MiSession(
        userId: "10010001", cUserId: "c-cn", ssecurity: "ssec", serviceToken: "tok-cn", region: "cn"
    ))
    private static let de = MiAccount(session: MiSession(
        userId: "20020002", cUserId: "c-de", ssecurity: "ssec", serviceToken: "tok-de", region: "de"
    ))

    private static func makeProvider(
        _ accounts: [MiAccount],
        cnAPI: StubMiCloudAPI,
        deAPI: StubMiCloudAPI,
        selectedHomeLoader: @escaping @Sendable () -> String? = { nil }
    ) -> MiAccountsProvider {
        let factory: MiCloudProvider.APIFactory = { session in
            if session.region == "de" { return deAPI }
            return cnAPI
        }
        return MiAccountsProvider(
            accounts: accounts,
            apiFactory: factory,
            specSource: StubSpecSource(),
            pollInterval: .seconds(60),
            followUpDelay: .milliseconds(10),
            selectedHomeLoader: selectedHomeLoader
        )
    }

    @Test("Two accounts in different regions list their devices and homes independently")
    func twoAccountsListIndependently() async throws {
        let cnApi = StubMiCloudAPI(
            devices: [MiDeviceRecord(did: "cn-light", name: "客厅灯", model: "yeelink.light.ceiling22", isOnline: true)],
            rooms: [MiRoom(id: "r-cn", name: "客厅", dids: ["cn-light"], homeId: "home-cn", homeName: "国内家")],
            values: [
                MiotFixtures.key("cn-light", 2, 1): .bool(true),
                MiotFixtures.key("cn-light", 2, 2): .number(60),
            ]
        )
        let deApi = StubMiCloudAPI(
            devices: [MiDeviceRecord(did: "de-plug", name: "卧室插座", model: "cuco.plug.v3", isOnline: true)],
            rooms: [MiRoom(id: "r-de", name: "卧室", dids: ["de-plug"], homeId: "home-de", homeName: "海外家")],
            values: [MiotFixtures.key("de-plug", 2, 1): .bool(false)]
        )
        let provider = Self.makeProvider([Self.cn, Self.de], cnAPI: cnApi, deAPI: deApi)
        let (log, task) = consume(provider)
        defer { task.cancel() }

        let merged = await log.wait { events in await events.snapshots.contains { $0.devices.count == 2 } }
        #expect(merged)
        let snapshots = await log.snapshots
        let snapshot = try #require(snapshots.first { $0.devices.count == 2 })
        let devices = Dictionary(uniqueKeysWithValues: snapshot.devices.map { ($0.id, $0) })
        #expect(devices["cn-light"]?.accountId == Self.cn.id)
        #expect(devices["cn-light"]?.accountLabel == Self.cn.maskedUserId)
        #expect(devices["de-plug"]?.accountId == Self.de.id)
        #expect(devices["de-plug"]?.accountLabel == Self.de.maskedUserId)
        #expect(snapshot.homes.map(\.id) == [Self.cn.id + "/home-cn", Self.de.id + "/home-de"])
        let roomIds = Set(snapshot.rooms.map(\.id))
        #expect(roomIds.count == 2)
        let prefixedRooms = roomIds.allSatisfy { $0.hasPrefix(Self.cn.id + "/") || $0.hasPrefix(Self.de.id + "/") }
        let roomsCoverDevices = snapshot.devices.allSatisfy { roomIds.contains($0.roomId) }
        #expect(prefixedRooms)
        #expect(roomsCoverDevices)
        #expect(await cnApi.deviceListCalls > 0)
        #expect(await deApi.deviceListCalls > 0)
        await provider.shutdown()
    }

    @Test("A command routes to the account that owns the device")
    func commandRoutesToOwningAccount() async throws {
        let cnApi = StubMiCloudAPI(
            devices: [MiDeviceRecord(did: "cn-light", name: "客厅灯", model: "yeelink.light.ceiling22", isOnline: true)],
            rooms: [MiRoom(id: "r-cn", name: "客厅", dids: ["cn-light"], homeId: "home-cn", homeName: "国内家")],
            values: [MiotFixtures.key("cn-light", 2, 1): .bool(true)]
        )
        let deApi = StubMiCloudAPI(
            devices: [MiDeviceRecord(did: "de-plug", name: "卧室插座", model: "cuco.plug.v3", isOnline: true)],
            rooms: [MiRoom(id: "r-de", name: "卧室", dids: ["de-plug"], homeId: "home-de", homeName: "海外家")],
            values: [MiotFixtures.key("de-plug", 2, 1): .bool(false)]
        )
        let provider = Self.makeProvider([Self.cn, Self.de], cnAPI: cnApi, deAPI: deApi)
        let (log, task) = consume(provider)
        defer { task.cancel() }

        let merged = await log.wait { events in await events.snapshots.contains { $0.devices.count == 2 } }
        #expect(merged)
        try await provider.execute(.setSwitch(entityId: "miot:de-plug:2", isOn: true))
        #expect(await deApi.setPropsCalls == [
            [MiotPropWrite(did: "de-plug", siid: 2, piid: 1, value: .bool(true))],
        ])
        #expect(await cnApi.setPropsCalls.isEmpty)
        await provider.shutdown()
    }

    @Test("An account expired at startup still lets the merged snapshot close the away gap")
    func startupExpiredAccountClosesAwayGap() async throws {
        var expired = Self.de
        expired.session.expiresAt = .distantPast
        let cnApi = StubMiCloudAPI(devices: [MiotFixtures.lightRecord], rooms: [], values: MiotFixtures.lightValues)
        let deApi = StubMiCloudAPI(devices: [], rooms: [], values: [:])
        let provider = Self.makeProvider([Self.cn, expired], cnAPI: cnApi, deAPI: deApi)
        let (log, task) = consume(provider)
        defer { task.cancel() }
        #expect(await log.wait { events in
            await events.snapshots.contains { $0.devices.map(\.id) == ["123"] && $0.closesAwayGap }
        })
        #expect(await deApi.deviceListCalls == 0)
        await provider.shutdown()
    }

    @Test("An account whose session already expired is never reported as fresh")
    func startupExpiredAccountIsNotFresh() async throws {
        var expired = Self.de
        expired.session.expiresAt = .distantPast
        let cnApi = StubMiCloudAPI(devices: [MiotFixtures.lightRecord], rooms: [], values: MiotFixtures.lightValues)
        let deApi = StubMiCloudAPI(devices: [], rooms: [], values: [:])
        let provider = Self.makeProvider([Self.cn, expired], cnAPI: cnApi, deAPI: deApi)
        let (log, task) = consume(provider)
        defer { task.cancel() }

        #expect(await log.wait { events in await events.snapshots.contains { $0.devices.map(\.id) == ["123"] } })
        let snapshots = await log.snapshots
        // A disconnected account that emits an empty snapshot must not look like a fresh poll: the
        // host treats freshness as proof that its targets really are gone (H3).
        #expect(snapshots.contains { $0.freshAccountIds.contains(Self.cn.id) })
        #expect(snapshots.allSatisfy { !$0.freshAccountIds.contains(expired.id) })
        await provider.shutdown()
    }

    @Test("Expiry of the selected account resets its home and restores the other account")
    func selectedAccountExpiryRestoresAvailableHomes() async throws {
        let suite = "test.mi.selected-expiry.\(UUID().uuidString)"
        nonisolated(unsafe) let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(Self.de.id + "/home-de", forKey: MiCloudProvider.selectedHomeKey)
        let cnApi = StubMiCloudAPI(devices: [MiotFixtures.lightRecord], rooms: [], values: MiotFixtures.lightValues)
        let deApi = StubMiCloudAPI(devices: [MiDeviceRecord(did: "de-plug", name: "Plug", model: "cuco.plug.v3", isOnline: true)],
            rooms: [MiRoom(id: "r-de", name: "Bedroom", dids: ["de-plug"], homeId: "home-de", homeName: "Home")],
            values: [MiotFixtures.key("de-plug", 2, 1): .bool(false)])
        let provider = MiAccountsProvider(accounts: [Self.cn, Self.de],
            apiFactory: { $0.region == "de" ? deApi : cnApi }, specSource: StubSpecSource(),
            pollInterval: .seconds(60),
            selectedHomeLoader: { defaults.string(forKey: MiCloudProvider.selectedHomeKey) },
            clearSelectedHome: { defaults.removeObject(forKey: MiCloudProvider.selectedHomeKey) })
        let (log, task) = consume(provider)
        defer { task.cancel() }
        #expect(await log.wait { events in await events.snapshots.contains { $0.devices.map(\.id) == ["de-plug"] } })
        await deApi.setGetPropsFailure(.sessionExpired)
        await provider.setPollingContext(PollingContext(panelVisible: true))
        await provider.refreshNow()
        #expect(await log.wait { events in
            guard defaults.string(forKey: MiCloudProvider.selectedHomeKey) == nil else { return false }
            return await events.snapshots.last?.devices.map(\.id) == ["123"]
        })
        #expect(defaults.string(forKey: MiCloudProvider.selectedHomeKey) == nil)
        await provider.shutdown()
    }

    @Test("A merged snapshot waits for every account's first snapshot before it is complete")
    func initialSnapshotWaitsForEveryAccount() async throws {
        let cnApi = StubMiCloudAPI(devices: [MiotFixtures.lightRecord], rooms: [], values: MiotFixtures.lightValues)
        let deApi = StubMiCloudAPI(
            devices: [MiDeviceRecord(did: "de-light", name: "Light", model: "yeelink.light.ceiling22", isOnline: true)],
            rooms: [],
            values: [MiotFixtures.key("de-light", 2, 1): .bool(false)]
        )
        let (deGate, deCont) = AsyncStream<Void>.makeStream()
        await deApi.setGetPropsHook {
            var iterator = deGate.makeAsyncIterator()
            _ = await iterator.next()
        }
        let provider = Self.makeProvider([Self.cn, Self.de], cnAPI: cnApi, deAPI: deApi)
        let (log, task) = consume(provider)
        defer { task.cancel() }
        #expect(await log.wait { events in
            await events.snapshots.contains { !$0.isInitialLoadComplete }
        })
        await deApi.setGetPropsHook(nil)
        deCont.yield(())
        deCont.finish()
        #expect(await log.wait { events in
            await events.snapshots.last?.isInitialLoadComplete == true
        })
        await provider.shutdown()
    }

    @Test("One expired account does not stop the other")
    func expiredAccountDoesNotStopTheOther() async throws {
        let cnApi = StubMiCloudAPI(
            devices: [MiDeviceRecord(did: "cn-light", name: "客厅灯", model: "yeelink.light.ceiling22", isOnline: true)],
            rooms: [MiRoom(id: "r-cn", name: "客厅", dids: ["cn-light"], homeId: "home-cn", homeName: "国内家")],
            values: [MiotFixtures.key("cn-light", 2, 1): .bool(true)]
        )
        let deApi = StubMiCloudAPI(
            devices: [MiDeviceRecord(did: "de-plug", name: "卧室插座", model: "cuco.plug.v3", isOnline: true)],
            rooms: [MiRoom(id: "r-de", name: "卧室", dids: ["de-plug"], homeId: "home-de", homeName: "海外家")],
            values: [:],
            failure: .sessionExpired
        )
        let provider = Self.makeProvider([Self.cn, Self.de], cnAPI: cnApi, deAPI: deApi)
        let (log, task) = consume(provider)
        defer { task.cancel() }

        let droppedExpired = await log.wait { events in
            guard await deApi.deviceListCalls > 0 else { return false }
            guard let latest = await events.snapshots.last else { return false }
            let ids = latest.devices.map(\.id)
            return ids.contains("cn-light") && !ids.contains("de-plug")
        }
        #expect(droppedExpired)
        #expect(await cnApi.deviceListCalls > 0)
        #expect(await deApi.deviceListCalls > 0)
        let connected = await log.wait { events in await events.statuses.contains(.connected) }
        #expect(connected)
        await provider.shutdown()
    }

    @Test("The same did from two accounts appears once")
    func duplicateDidAppearsOnce() async throws {
        let values: [MiotPropKey: JSONValue] = [MiotFixtures.key("shared", 2, 1): .bool(true)]
        let cnApi = StubMiCloudAPI(
            devices: [MiDeviceRecord(did: "shared", name: "客厅灯", model: "yeelink.light.ceiling22", isOnline: true, isShared: false)],
            rooms: [MiRoom(id: "r-cn", name: "客厅", dids: ["shared"], homeId: "home-cn", homeName: "国内家")],
            values: values
        )
        let deApi = StubMiCloudAPI(
            devices: [MiDeviceRecord(did: "shared", name: "客厅灯", model: "yeelink.light.ceiling22", isOnline: true, isShared: false)],
            rooms: [MiRoom(id: "r-de", name: "客厅", dids: ["shared"], homeId: "home-de", homeName: "海外家")],
            values: values
        )
        let provider = Self.makeProvider([Self.cn, Self.de], cnAPI: cnApi, deAPI: deApi)
        let (log, task) = consume(provider)
        defer { task.cancel() }

        // Two stamped homes mean both accounts have reported, so the merge is final for this assertion.
        let merged = await log.wait { events in await events.snapshots.contains { $0.homes.count == 2 } }
        #expect(merged)
        let snapshots = await log.snapshots
        let snapshot = try #require(snapshots.last { $0.homes.count == 2 })
        #expect(snapshot.devices.count == 1)
        #expect(snapshot.devices.first?.id == "shared")
        #expect(snapshot.devices.first?.accountId == Self.cn.id)

        try await provider.execute(.setSwitch(entityId: "miot:shared:2", isOn: false))
        #expect(await cnApi.setPropsCalls.count == 1)
        #expect(await deApi.setPropsCalls.isEmpty)
        await provider.shutdown()
    }

    @Test("Shared accounts can write and only explicit cloud denials enable fallback", arguments: [
        nil,
        MiCloudError.deviceError(code: -704012904, message: "Device unauthorized"),
        MiCloudError.deviceError(code: -704083036, message: "Operation timeout"),
    ] as [MiCloudError?])
    func sharedAccountWrites(failure: MiCloudError?) async throws {
        let record = MiDeviceRecord(did: "shared", name: "客厅灯", model: "yeelink.light.ceiling22", isOnline: true, isShared: true)
        let room = MiRoom(id: "r1", name: "客厅", dids: [record.did], homeId: "h1")
        let values = [MiotFixtures.key(record.did, 2, 1): JSONValue.bool(true)]
        let cnAPI = StubMiCloudAPI(devices: [record], rooms: [room], values: values)
        let deAPI = StubMiCloudAPI(devices: [record], rooms: [room], values: values)
        await cnAPI.setSetPropsFailure(failure)
        let provider = Self.makeProvider([Self.cn, Self.de], cnAPI: cnAPI, deAPI: deAPI)
        let (log, task) = consume(provider)
        defer { task.cancel() }
        let ready = await log.wait { events in await events.snapshots.last?.homes.count == 2 }
        try #require(ready)

        let command = DeviceCommand.setSwitch(entityId: "miot:shared:2", isOn: false)
        let expectedWrite = [[MiotPropWrite(did: record.did, siid: 2, piid: 1, value: .bool(false))]]
        if case .deviceError(-704083036, _) = failure {
            let timeout = try #require(failure)
            await #expect(throws: timeout) { try await provider.execute(command) }
        } else {
            try await provider.execute(command)
        }
        #expect(await cnAPI.setPropsCalls == expectedWrite)
        let expectedFallback = failure == .deviceError(code: -704012904, message: "Device unauthorized")
        #expect(await deAPI.setPropsCalls == (expectedFallback ? expectedWrite : []))
        await provider.shutdown()
    }

    @Test("Two cached accounts can write before either completes live topology refresh")
    func cachedAccountsCanWrite() async throws {
        let cache = MiTopologyCache(directory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        defer { cache.removeAll() }
        let tokenHex = "00112233445566778899aabbccddeeff"
        let token = try #require(MiIOPacket.validateToken(tokenHex))
        let record = MiDeviceRecord(
            did: "101", name: "客厅灯", model: "yeelink.light.ceiling22", isOnline: true,
            localIp: "192.168.1.40", token: tokenHex, isShared: false
        )
        let room = MiRoom(id: "r1", name: "客厅", dids: [record.did], homeId: "h1")
        let topology = CachedMiTopology(savedAt: Date(), devices: [record], rooms: [room])
        cache.save(topology, for: Self.cn.session)
        cache.save(topology, for: Self.de.session)

        let api = StubMiCloudAPI(devices: [], rooms: [], values: [:], failure: .http(502))
        let transport = MockUDPTransport { packet, _, _ in
            if packet == MiIOPacket.helloPacket { return makeHelloResponse(deviceId: 101, stamp: 10) }
            let (header, plaintext) = try MiIOPacket.decode(packet, token: token)
            let request = try JSONDecoder().decode(JSONValue.self, from: plaintext)
            if request["method"]?.stringValue == "set_properties" { throw MiIOError.transportUnavailable }
            let reply = #"{"id":\#(request["id"]?.intValue ?? 0),"result":[{"did":"101","siid":2,"piid":1,"value":true,"code":0}]}"#
            return try MiIOPacket.encode(deviceId: header.deviceId, stamp: header.stamp, token: token, payload: Data(reply.utf8))
        }
        let provider = MiAccountsProvider(
            accounts: [Self.cn, Self.de],
            apiFactory: { _ in api },
            specSource: StubSpecSource(),
            localClientFactory: { LocalMiIOClient(transport: transport, maxRetries: 0) },
            topologyCache: cache,
            pollInterval: .seconds(3600),
            closedPollInterval: .seconds(3600),
            selectedHomeLoader: { nil }
        )
        let (log, task) = consume(provider)
        defer { task.cancel() }
        let ready = await log.wait { events in await events.snapshots.last?.homes.count == 2 }
        try #require(ready)
        try await provider.execute(.setSwitch(entityId: "miot:101:2", isOn: false))
        #expect(await api.setPropsCalls == [[MiotPropWrite(did: record.did, siid: 2, piid: 1, value: .bool(false))]])
        await provider.shutdown()
    }

    @Test("Selected home filters inside the right account")
    func selectedHomeFiltersInsideAccount() async throws {
        let cnApi = StubMiCloudAPI(
            devices: [MiDeviceRecord(did: "cn-light", name: "客厅灯", model: "yeelink.light.ceiling22", isOnline: true)],
            rooms: [MiRoom(id: "r-cn", name: "客厅", dids: ["cn-light"], homeId: "home-cn", homeName: "国内家")],
            values: [MiotFixtures.key("cn-light", 2, 1): .bool(true)]
        )
        let deApi = StubMiCloudAPI(
            devices: [
                MiDeviceRecord(did: "de-in", name: "卧室灯", model: "yeelink.light.ceiling22", isOnline: true),
                MiDeviceRecord(did: "de-out", name: "厨房灯", model: "yeelink.light.ceiling22", isOnline: true),
            ],
            rooms: [
                MiRoom(id: "r-de-1", name: "卧室", dids: ["de-in"], homeId: "home-de", homeName: "海外家"),
                MiRoom(id: "r-de-2", name: "厨房", dids: ["de-out"], homeId: "home-other", homeName: "度假屋"),
            ],
            values: [
                MiotFixtures.key("de-in", 2, 1): .bool(true),
                MiotFixtures.key("de-out", 2, 1): .bool(true),
            ]
        )
        let provider = Self.makeProvider(
            [Self.cn, Self.de],
            cnAPI: cnApi,
            deAPI: deApi,
            selectedHomeLoader: { Self.de.id + "/home-de" }
        )
        let (log, task) = consume(provider)
        defer { task.cancel() }

        let filtered = await log.wait { events in
            guard await cnApi.deviceListCalls > 0, await deApi.deviceListCalls > 0 else { return false }
            guard let latest = await events.snapshots.last else { return false }
            let ids = latest.devices.map(\.id)
            return latest.homes.count == 3 && ids == ["de-in"]
        }
        #expect(filtered)
        let snapshots = await log.snapshots
        let snapshot = try #require(snapshots.last)
        #expect(snapshot.devices.map(\.id) == ["de-in"])
        #expect(snapshot.rooms.map(\.id) == [Self.de.id + "/wo_shi"])
        #expect(snapshot.homes.map(\.id) == [
            Self.cn.id + "/home-cn",
            Self.de.id + "/home-de",
            Self.de.id + "/home-other",
        ])
        await provider.shutdown()
    }

    @Test("Split-key switch command routes by parent did to the owning account")
    func splitKeyCommandRoutesToOwningAccount() async throws {
        let cnApi = StubMiCloudAPI(
            devices: [MiDeviceRecord(did: "cn-light", name: "客厅灯", model: "yeelink.light.ceiling22", isOnline: true)],
            rooms: [MiRoom(id: "r-cn", name: "客厅", dids: ["cn-light"], homeId: "home-cn", homeName: "国内家")],
            values: [MiotFixtures.key("cn-light", 2, 1): .bool(true)]
        )
        let deApi = StubMiCloudAPI(
            devices: [
                MiDeviceRecord(did: "100", name: "双键开关", model: "lemesh.switch.sw2f12", isOnline: true),
                MiDeviceRecord(
                    did: "100.s2",
                    name: "筒灯",
                    model: "lemesh.switch.sw2f12",
                    isOnline: true,
                    splitParentDid: "100",
                    splitSiid: 2
                ),
                MiDeviceRecord(
                    did: "100.s3",
                    name: "氛围灯",
                    model: "lemesh.switch.sw2f12",
                    isOnline: true,
                    splitParentDid: "100",
                    splitSiid: 3
                ),
            ],
            rooms: [MiRoom(id: "r-de", name: "卧室", dids: ["100", "100.s2", "100.s3"], homeId: "home-de", homeName: "海外家")],
            values: [
                MiotFixtures.key("100", 2, 1): .bool(false),
                MiotFixtures.key("100", 3, 1): .bool(true),
            ]
        )
        let provider = Self.makeProvider([Self.cn, Self.de], cnAPI: cnApi, deAPI: deApi)
        let (log, task) = consume(provider)
        defer { task.cancel() }

        let merged = await log.wait { events in
            await events.snapshots.contains { snap in
                let ids = Set(snap.devices.map(\.id))
                return ids.contains("100.s2") && ids.contains("100.s3") && !ids.contains("100")
            }
        }
        #expect(merged)

        try await provider.execute(.setSwitch(entityId: "miot:100:3", isOn: false))
        #expect(await deApi.setPropsCalls == [
            [MiotPropWrite(did: "100", siid: 3, piid: 1, value: .bool(false))],
        ])
        #expect(await cnApi.setPropsCalls.isEmpty)
        await provider.shutdown()
    }

    @Test("Waking from sleep keeps closesAwayGap false until every active account polls")
    func wakeFromSleepWaitsForAllAccountsBeforeClosingAwayGap() async throws {
        let cnApi = StubMiCloudAPI(
            devices: [MiDeviceRecord(did: "cn-light", name: "客厅灯", model: "yeelink.light.ceiling22", isOnline: true)],
            rooms: [MiRoom(id: "r-cn", name: "客厅", dids: ["cn-light"], homeId: "home-cn", homeName: "国内家")],
            values: [MiotFixtures.key("cn-light", 2, 1): .bool(true)]
        )
        let deApi = StubMiCloudAPI(
            devices: [MiDeviceRecord(did: "de-plug", name: "卧室插座", model: "cuco.plug.v3", isOnline: true)],
            rooms: [MiRoom(id: "r-de", name: "卧室", dids: ["de-plug"], homeId: "home-de", homeName: "海外家")],
            values: [MiotFixtures.key("de-plug", 2, 1): .bool(false)]
        )
        let provider = Self.makeProvider([Self.cn, Self.de], cnAPI: cnApi, deAPI: deApi)
        let (log, task) = consume(provider)
        defer { task.cancel() }

        let initialReady = await log.wait { events in
            await events.snapshots.contains { $0.devices.count == 2 && $0.closesAwayGap }
        }
        #expect(initialReady)

        // Pause polling (Mac sleeps), then hold DE's wake poll until CN has already reported.
        await provider.setPollingContext(PollingContext(panelVisible: false, systemActive: false, lowPower: false))
        let (deStream, deCont) = AsyncStream<Void>.makeStream()
        await deApi.setGetPropsHook {
            var iter = deStream.makeAsyncIterator()
            _ = await iter.next()
        }
        let cnCallsBeforeWake = await cnApi.getPropsCalls.count
        await provider.setPollingContext(PollingContext(panelVisible: true, systemActive: true, lowPower: false))

        let cnReportedAfterWake = await log.wait { _ in
            await cnApi.getPropsCalls.count > cnCallsBeforeWake
        }
        #expect(cnReportedAfterWake)
        // Give the merged snapshot from CN's wake poll a turn to arrive; DE is still blocked.
        let partialWakeSnapshot = await log.wait { events in
            guard let latest = await events.snapshots.last else { return false }
            return !latest.closesAwayGap
        }
        #expect(partialWakeSnapshot)

        await deApi.setGetPropsHook(nil)
        deCont.yield(())
        deCont.finish()

        let bothReportedAfterWake = await log.wait { events in
            guard let latest = await events.snapshots.last else { return false }
            return latest.closesAwayGap
        }
        #expect(bothReportedAfterWake)
        await provider.shutdown()
    }

    @Test("A member read-back restores group power and carries capture-only changes through accounts")
    func groupReadBack() async throws {
        let member = MiotFixtures.lightRecord
        var group = member
        group.did = "group.cn"
        let power = MiotFixtures.key(member.did, 2, 1)
        let cn = StubMiCloudAPI(devices: [group, member], rooms: [], values: [
            power: .bool(false), MiotFixtures.key(group.did, 2, 1): .bool(true)
        ])
        await cn.setGroupMembers([group.did: [member.did]])
        let de = StubMiCloudAPI(devices: [member], rooms: [], values: [power: .bool(true)])
        let provider = Self.makeProvider([Self.cn, Self.de], cnAPI: cn, deAPI: de)
        let (log, task) = consume(provider)
        defer { task.cancel() }
        #expect(await log.wait { await $0.snapshots.last?.freshAccountIds.count == 2 })
        let first = try #require(await log.snapshots.last)
        #expect(first.devices.count == 2)
        #expect(first.devices.allSatisfy { !$0.isActiveOn })
        await cn.setValue(power, .bool(true))
        _ = await provider.readBack(deviceId: member.did)
        #expect(await log.wait { await $0.snapshots.last?.devices.allSatisfy(\.isActiveOn) == true })
        let second = try #require(await log.snapshots.last)
        let captured = second.devicePollCapturedEpochs[member.did]
        #expect(second.devicePollCapturedEpochs[group.did] == first.devicePollCapturedEpochs[group.did])
        _ = await provider.readBack(deviceId: member.did)
        #expect(await log.wait { await $0.snapshots.last?.devicePollCapturedEpochs[member.did] != captured })
        let third = try #require(await log.snapshots.last)
        let changes = try #require(third.revision.changes(since: second.revision))
        #expect(changes.devices.isEmpty)
        #expect(changes.captures.map { third.devices[$0].id } == [member.did])
        #expect(third.revision.changes(since: first.revision) == nil)
        await provider.shutdown()
    }

    @Test("Light-group owners merge across accounts only for cards that survived the merge")
    func groupOwnersMergeAcrossAccounts() async throws {
        let cnApi = StubMiCloudAPI(
            devices: [
                MiDeviceRecord(did: "group.cn", name: "客厅灯组", model: "yeelink.light.ceiling22", isOnline: true),
                MiDeviceRecord(did: "cn-light", name: "客厅灯", model: "yeelink.light.ceiling22", isOnline: true),
            ],
            rooms: [],
            values: [MiotFixtures.key("cn-light", 2, 1): .bool(true)]
        )
        let deApi = StubMiCloudAPI(
            devices: [
                MiDeviceRecord(did: "group.de", name: "卧室灯组", model: "yeelink.light.ceiling22", isOnline: true),
                MiDeviceRecord(did: "de-light", name: "卧室灯", model: "yeelink.light.ceiling22", isOnline: true),
            ],
            rooms: [],
            values: [MiotFixtures.key("de-light", 2, 1): .bool(true)]
        )
        await cnApi.setGroupMembers(["group.cn": ["cn-light", "dropped-light"]])
        await deApi.setGroupMembers(["group.de": ["de-light"]])

        let provider = Self.makeProvider([Self.cn, Self.de], cnAPI: cnApi, deAPI: deApi)
        let (log, task) = consume(provider)
        defer { task.cancel() }

        let mapped = await log.wait { events in
            await events.snapshots.last?.lightGroupOwners == ["cn-light": "group.cn", "de-light": "group.de"]
        }
        #expect(mapped)
        await provider.shutdown()
    }

    @Test("Removing the selected home's account resets selection and immediately refreshes retained accounts (#160)")
    func removingSelectedAccountResetsSelectionAndRefreshesRetainedChild() async throws {
        let suite = "test.mi.remove-selected.\(UUID().uuidString)"
        nonisolated(unsafe) let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(Self.cn.id + "/home-cn", forKey: MiCloudProvider.selectedHomeKey)

        let cnApi = StubMiCloudAPI(
            devices: [MiDeviceRecord(did: "cn-light", name: "客厅灯", model: "yeelink.light.ceiling22", isOnline: true)],
            rooms: [MiRoom(id: "r-cn", name: "客厅", dids: ["cn-light"], homeId: "home-cn", homeName: "国内家")],
            values: [MiotFixtures.key("cn-light", 2, 1): .bool(true)]
        )
        let deApi = StubMiCloudAPI(
            devices: [MiDeviceRecord(did: "de-plug", name: "卧室插座", model: "cuco.plug.v3", isOnline: true)],
            rooms: [MiRoom(id: "r-de", name: "卧室", dids: ["de-plug"], homeId: "home-de", homeName: "海外家")],
            values: [MiotFixtures.key("de-plug", 2, 1): .bool(true)]
        )
        let provider = MiAccountsProvider(
            accounts: [Self.cn, Self.de],
            apiFactory: { $0.region == "de" ? deApi : cnApi },
            specSource: StubSpecSource(),
            pollInterval: .seconds(3600),
            closedPollInterval: .seconds(3600),
            selectedHomeLoader: { defaults.string(forKey: MiCloudProvider.selectedHomeKey) },
            clearSelectedHome: { defaults.removeObject(forKey: MiCloudProvider.selectedHomeKey) }
        )
        let (log, task) = consume(provider)
        defer { task.cancel() }

        let initialFiltered = await log.wait { events in
            guard let latest = await events.snapshots.last else { return false }
            return latest.isInitialLoadComplete && latest.homes.count == 2 && latest.devices.map(\.id) == ["cn-light"]
        }
        #expect(initialFiltered)
        let deIdentity = try #require(await provider.childProviderIdentityForTesting(accountId: Self.de.id))
        let snapshotsBefore = await log.snapshots.count

        await provider.updateAccounts([Self.de])
        #expect(defaults.string(forKey: MiCloudProvider.selectedHomeKey) == nil)
        #expect(await provider.childProviderIdentityForTesting(accountId: Self.de.id) == deIdentity)

        let restored = await log.wait { events in
            await events.snapshots.dropFirst(snapshotsBefore).contains {
                $0.isInitialLoadComplete && $0.devices.map(\.id) == ["de-plug"]
            }
        }
        #expect(restored)
        let postUpdateSnapshots = Array((await log.snapshots).dropFirst(snapshotsBefore))
        #expect(!postUpdateSnapshots.contains { $0.isInitialLoadComplete && $0.devices.isEmpty })
        await provider.shutdown()
    }

    @Test("Removing the selected home's account after caller clears selection still refreshes retained accounts (#160)")
    func callerClearedSelectionBeforeRemovingAccountStillRefreshesRetainedChild() async throws {
        let suite = "test.mi.caller-clear-remove.\(UUID().uuidString)"
        nonisolated(unsafe) let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(Self.cn.id + "/home-cn", forKey: MiCloudProvider.selectedHomeKey)

        let cnApi = StubMiCloudAPI(
            devices: [MiDeviceRecord(did: "cn-light", name: "客厅灯", model: "yeelink.light.ceiling22", isOnline: true)],
            rooms: [MiRoom(id: "r-cn", name: "客厅", dids: ["cn-light"], homeId: "home-cn", homeName: "国内家")],
            values: [MiotFixtures.key("cn-light", 2, 1): .bool(true)]
        )
        let deApi = StubMiCloudAPI(
            devices: [MiDeviceRecord(did: "de-plug", name: "卧室插座", model: "cuco.plug.v3", isOnline: true)],
            rooms: [MiRoom(id: "r-de", name: "卧室", dids: ["de-plug"], homeId: "home-de", homeName: "海外家")],
            values: [MiotFixtures.key("de-plug", 2, 1): .bool(true)]
        )
        let provider = MiAccountsProvider(
            accounts: [Self.cn, Self.de],
            apiFactory: { $0.region == "de" ? deApi : cnApi },
            specSource: StubSpecSource(),
            pollInterval: .seconds(3600),
            closedPollInterval: .seconds(3600),
            selectedHomeLoader: { defaults.string(forKey: MiCloudProvider.selectedHomeKey) },
            clearSelectedHome: { defaults.removeObject(forKey: MiCloudProvider.selectedHomeKey) }
        )
        let (log, task) = consume(provider)
        defer { task.cancel() }

        #expect(await log.wait { events in
            guard let latest = await events.snapshots.last else { return false }
            return latest.isInitialLoadComplete && latest.homes.count == 2 && latest.devices.map(\.id) == ["cn-light"]
        })
        let snapshotsBefore = await log.snapshots.count

        // Mirrors HomeStore.logoutMiAccount(id:), which clears UserDefaults before updateAccounts runs.
        defaults.removeObject(forKey: MiCloudProvider.selectedHomeKey)
        await provider.updateAccounts([Self.de])

        #expect(await log.wait { events in
            await events.snapshots.dropFirst(snapshotsBefore).contains {
                $0.isInitialLoadComplete && $0.devices.map(\.id) == ["de-plug"]
            }
        })
        await provider.shutdown()
    }

    @Test("Expiring the selected home's account in updateAccounts resets selection and refreshes retained accounts (#160)")
    func expiringSelectedAccountInUpdateAccountsRefreshesRetainedChild() async throws {
        let suite = "test.mi.update-expire-selected.\(UUID().uuidString)"
        nonisolated(unsafe) let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(Self.cn.id + "/home-cn", forKey: MiCloudProvider.selectedHomeKey)

        let cnApi = StubMiCloudAPI(
            devices: [MiDeviceRecord(did: "cn-light", name: "客厅灯", model: "yeelink.light.ceiling22", isOnline: true)],
            rooms: [MiRoom(id: "r-cn", name: "客厅", dids: ["cn-light"], homeId: "home-cn", homeName: "国内家")],
            values: [MiotFixtures.key("cn-light", 2, 1): .bool(true)]
        )
        let deApi = StubMiCloudAPI(
            devices: [MiDeviceRecord(did: "de-plug", name: "卧室插座", model: "cuco.plug.v3", isOnline: true)],
            rooms: [MiRoom(id: "r-de", name: "卧室", dids: ["de-plug"], homeId: "home-de", homeName: "海外家")],
            values: [MiotFixtures.key("de-plug", 2, 1): .bool(true)]
        )
        let provider = MiAccountsProvider(
            accounts: [Self.cn, Self.de],
            apiFactory: { $0.region == "de" ? deApi : cnApi },
            specSource: StubSpecSource(),
            pollInterval: .seconds(3600),
            closedPollInterval: .seconds(3600),
            selectedHomeLoader: { defaults.string(forKey: MiCloudProvider.selectedHomeKey) },
            clearSelectedHome: { defaults.removeObject(forKey: MiCloudProvider.selectedHomeKey) }
        )
        let (log, task) = consume(provider)
        defer { task.cancel() }

        #expect(await log.wait { events in
            guard let latest = await events.snapshots.last else { return false }
            return latest.isInitialLoadComplete && latest.homes.count == 2 && latest.devices.map(\.id) == ["cn-light"]
        })
        let deIdentity = try #require(await provider.childProviderIdentityForTesting(accountId: Self.de.id))
        let snapshotsBefore = await log.snapshots.count

        var expiredCn = Self.cn
        expiredCn.session.expiresAt = .distantPast
        await provider.updateAccounts([expiredCn, Self.de])
        #expect(defaults.string(forKey: MiCloudProvider.selectedHomeKey) == nil)
        #expect(await provider.childProviderIdentityForTesting(accountId: Self.de.id) == deIdentity)

        let restored = await log.wait { events in
            await events.snapshots.dropFirst(snapshotsBefore).contains {
                $0.isInitialLoadComplete && $0.devices.map(\.id) == ["de-plug"]
            }
        }
        #expect(restored)
        let postUpdateSnapshots = Array((await log.snapshots).dropFirst(snapshotsBefore))
        #expect(!postUpdateSnapshots.contains { $0.isInitialLoadComplete && $0.devices.isEmpty })
        await provider.shutdown()
    }

    @Test("Legacy un-prefixed home selection refreshes retained accounts on first-account reorder and 2-to-1 removal (#160)")
    func legacyUnprefixedSelectionRefreshesRetainedAccountsOnOwnerShift() async throws {
        let suite = "test.mi.legacy-owner-shift.\(UUID().uuidString)"
        nonisolated(unsafe) let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set("home-1", forKey: MiCloudProvider.selectedHomeKey)

        let cnApi = StubMiCloudAPI(
            devices: [
                MiDeviceRecord(did: "cn-1", name: "客厅灯", model: "yeelink.light.ceiling22", isOnline: true),
                MiDeviceRecord(did: "cn-2", name: "书房灯", model: "yeelink.light.ceiling22", isOnline: true),
            ],
            rooms: [
                MiRoom(id: "r-cn-1", name: "客厅", dids: ["cn-1"], homeId: "home-1", homeName: "一宅"),
                MiRoom(id: "r-cn-2", name: "书房", dids: ["cn-2"], homeId: "home-2", homeName: "二宅"),
            ],
            values: [
                MiotFixtures.key("cn-1", 2, 1): .bool(true),
                MiotFixtures.key("cn-2", 2, 1): .bool(true),
            ]
        )
        let deApi = StubMiCloudAPI(
            devices: [
                MiDeviceRecord(did: "de-1", name: "卧室插座", model: "cuco.plug.v3", isOnline: true),
                MiDeviceRecord(did: "de-2", name: "厨房插座", model: "cuco.plug.v3", isOnline: true),
            ],
            rooms: [
                MiRoom(id: "r-de-1", name: "卧室", dids: ["de-1"], homeId: "home-1", homeName: "海外一宅"),
                MiRoom(id: "r-de-2", name: "厨房", dids: ["de-2"], homeId: "home-2", homeName: "海外二宅"),
            ],
            values: [
                MiotFixtures.key("de-1", 2, 1): .bool(true),
                MiotFixtures.key("de-2", 2, 1): .bool(false),
            ]
        )
        let provider = MiAccountsProvider(
            accounts: [Self.cn, Self.de],
            apiFactory: { $0.region == "de" ? deApi : cnApi },
            specSource: StubSpecSource(),
            pollInterval: .seconds(3600),
            closedPollInterval: .seconds(3600),
            selectedHomeLoader: { defaults.string(forKey: MiCloudProvider.selectedHomeKey) },
            clearSelectedHome: { defaults.removeObject(forKey: MiCloudProvider.selectedHomeKey) }
        )
        let (log, task) = consume(provider)
        defer { task.cancel() }

        #expect(await log.wait { events in
            guard let latest = await events.snapshots.last else { return false }
            return latest.isInitialLoadComplete && latest.homes.count == 4 && latest.devices.map(\.id) == ["cn-1"]
        })
        let cnIdentity = try #require(await provider.childProviderIdentityForTesting(accountId: Self.cn.id))
        let deIdentity = try #require(await provider.childProviderIdentityForTesting(accountId: Self.de.id))

        let beforeReorder = await log.snapshots.count
        await provider.updateAccounts([Self.de, Self.cn])
        #expect(defaults.string(forKey: MiCloudProvider.selectedHomeKey) == "home-1")
        #expect(await provider.childProviderIdentityForTesting(accountId: Self.cn.id) == cnIdentity)
        #expect(await provider.childProviderIdentityForTesting(accountId: Self.de.id) == deIdentity)
        #expect(await log.wait { events in
            guard let latest = await events.snapshots.dropFirst(beforeReorder).last else { return false }
            return latest.isInitialLoadComplete && latest.devices.map(\.id) == ["de-1"]
        })

        let beforeRemove = await log.snapshots.count
        await provider.updateAccounts([Self.cn])
        #expect(defaults.string(forKey: MiCloudProvider.selectedHomeKey) == nil)
        #expect(await provider.childProviderIdentityForTesting(accountId: Self.cn.id) == cnIdentity)
        #expect(await log.wait { events in
            guard let latest = await events.snapshots.dropFirst(beforeRemove).last else { return false }
            return latest.isInitialLoadComplete && Set(latest.devices.map(\.id)) == ["cn-1", "cn-2"]
        })
        await provider.shutdown()
    }

    @Test("Disabling an account after eligibility checks pass prevents sending setProps to its stale child")
    func disablingAccountAfterEligibilityCheckSkipsStaleWriteCandidate() async throws {
        let values: [MiotPropKey: JSONValue] = [MiotFixtures.key("shared", 2, 1): .bool(true)]
        let cnApi = StubMiCloudAPI(
            devices: [MiDeviceRecord(did: "shared", name: "客厅灯", model: "yeelink.light.ceiling22", isOnline: true, isShared: false)],
            rooms: [MiRoom(id: "r-cn", name: "客厅", dids: ["shared"], homeId: "home-cn", homeName: "国内家")],
            values: values
        )
        let deApi = StubMiCloudAPI(
            devices: [MiDeviceRecord(did: "shared", name: "客厅灯", model: "yeelink.light.ceiling22", isOnline: true, isShared: false)],
            rooms: [MiRoom(id: "r-de", name: "客厅", dids: ["shared"], homeId: "home-de", homeName: "海外家")],
            values: values
        )
        let provider = Self.makeProvider([Self.cn, Self.de], cnAPI: cnApi, deAPI: deApi)
        let (log, task) = consume(provider)
        defer { task.cancel() }

        let merged = await log.wait { events in
            await events.snapshots.contains { $0.isInitialLoadComplete && $0.homes.count == 2 }
        }
        #expect(merged)

        // Pause inside the first candidate's setProps (after eligibility checks already passed for
        // both cn and de), then disable `de` before letting `cn` fail with a fallback-eligible 502.
        let (enteredStream, enteredCont) = AsyncStream<Void>.makeStream()
        let (releaseStream, releaseCont) = AsyncStream<Void>.makeStream()
        await cnApi.setSetPropsFailure(.http(502))
        await cnApi.setSetPropsHook {
            enteredCont.yield(())
            enteredCont.finish()
            var iter = releaseStream.makeAsyncIterator()
            _ = await iter.next()
        }

        let execTask = Task {
            try await provider.execute(.setSwitch(entityId: "miot:shared:2", isOn: false))
        }

        var enteredIter = enteredStream.makeAsyncIterator()
        let entered = await enteredIter.next() != nil
        #expect(entered)

        provider.markAccountDisabled(Self.de.id)
        releaseCont.yield(())
        releaseCont.finish()

        await #expect(throws: MiCloudError.http(502)) {
            try await execTask.value
        }
        #expect(await cnApi.setPropsCalls.count == 1)
        #expect(await deApi.setPropsCalls.isEmpty, "Disabled account must receive 0 setProps after eligibility pause")

        await cnApi.setSetPropsHook(nil)
        await provider.shutdown()
    }

    @Test("A single account marked disconnected still receives commands via fallback routing")
    func singleDisconnectedAccountStillReceivesCommand() async throws {
        let cnApi = StubMiCloudAPI(
            devices: [MiDeviceRecord(did: "cn-light", name: "客厅灯", model: "yeelink.light.ceiling22", isOnline: true)],
            rooms: [MiRoom(id: "r-cn", name: "客厅", dids: ["cn-light"], homeId: "home-cn", homeName: "国内家")],
            values: [MiotFixtures.key("cn-light", 2, 1): .bool(true)]
        )
        let deApi = StubMiCloudAPI(devices: [], rooms: [], values: [:])
        let provider = Self.makeProvider([Self.cn], cnAPI: cnApi, deAPI: deApi)
        let (log, task) = consume(provider)
        defer { task.cancel() }

        let connected = await log.wait { events in
            guard let latest = await events.snapshots.last else { return false }
            return latest.devices.map(\.id) == ["cn-light"]
                && latest.accountStatuses[Self.cn.id] == .connected
        }
        #expect(connected)

        await cnApi.setGetPropsFailure(.http(502))
        await provider.refreshNow()
        let disconnected = await log.wait { events in
            guard let status = await events.snapshots.last?.accountStatuses[Self.cn.id] else { return false }
            if case .disconnected = status { return true }
            return false
        }
        #expect(disconnected)

        try await provider.execute(.setSwitch(entityId: "miot:cn-light:2", isOn: false))
        #expect(await cnApi.setPropsCalls == [
            [MiotPropWrite(did: "cn-light", siid: 2, piid: 1, value: .bool(false))],
        ])
        await provider.shutdown()
    }

    @Test("When only disabled accounts remain, execute throws noWritableSession with zero writes")
    func onlyDisabledAccountThrowsNoWritableSessionWithZeroWrites() async throws {
        let cnApi = StubMiCloudAPI(
            devices: [MiDeviceRecord(did: "cn-light", name: "客厅灯", model: "yeelink.light.ceiling22", isOnline: true)],
            rooms: [MiRoom(id: "r-cn", name: "客厅", dids: ["cn-light"], homeId: "home-cn", homeName: "国内家")],
            values: [MiotFixtures.key("cn-light", 2, 1): .bool(true)]
        )
        let deApi = StubMiCloudAPI(devices: [], rooms: [], values: [:])
        let provider = Self.makeProvider([Self.cn], cnAPI: cnApi, deAPI: deApi)
        let (log, task) = consume(provider)
        defer { task.cancel() }

        let ready = await log.wait { events in
            await events.snapshots.contains { $0.devices.map(\.id) == ["cn-light"] }
        }
        #expect(ready)

        provider.markAccountDisabled(Self.cn.id)
        await #expect(throws: MiotCommandError.noWritableSession("cn-light")) {
            try await provider.execute(.setSwitch(entityId: "miot:cn-light:2", isOn: false))
        }
        #expect(await cnApi.setPropsCalls.isEmpty)
        await provider.shutdown()
    }
}
