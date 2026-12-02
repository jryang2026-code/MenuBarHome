import Foundation
import PreferencesTestSupport
import StateTestSupport
import Testing
@testable import MijiaCore

@Suite("Core Perf, SWR Cold-Start, HA WS Execute & Suspension", .timeLimit(.minutes(1)))
struct CorePerfWakeupTests {
    private static let sampleSession = MiSession(
        userId: "42001", cUserId: "c42001",
        ssecurity: Data((1...16).map(UInt8.init)).base64EncodedString(),
        serviceToken: "svc-tok", region: "cn"
    )

    @Test("startsWithJSONObjectByte skips whitespace, accepts plain JSON objects, and skips Base64 RC4")
    func jsonObjectByteGuardAndDecodeResponse() throws {
        #expect(MiCloudClient.startsWithJSONObjectByte(Data("  \r\n\t{\"code\":0}".utf8)))
        #expect(MiCloudClient.startsWithJSONObjectByte(Data([0xEF, 0xBB, 0xBF]) + Data(" {\"code\":-1}".utf8)))
        #expect(!MiCloudClient.startsWithJSONObjectByte(Data("aGVsbG8gd29ybGQ=".utf8)))
        #expect(!MiCloudClient.startsWithJSONObjectByte(Data("   ".utf8)))

        let nonce = MiCloudCrypto.makeNonce()
        let signed = try MiCloudCrypto.signedNonce(ssecurity: Self.sampleSession.ssecurity, nonce: nonce)
        let encrypted = try MiCloudCrypto.encrypt(#"{"code":0,"result":{"ok":true}}"#, signedNonce: signed)
        let decoded = try MiCloudClient.decodeResponse(Data(encrypted.utf8), statusCode: 200, signedNonce: signed)
        #expect(decoded["ok"]?.boolValue == true)
        #expect(throws: MiCloudError.sessionExpired) {
            _ = try MiCloudClient.decodeResponse(Data(" \n {\"message\":\"token expired\"}".utf8), statusCode: 200, signedNonce: signed)
        }
        #expect(throws: MiCloudError.sessionExpired) {
            _ = try MiCloudClient.decodeResponse(Data([0xEF, 0xBB, 0xBF]) + Data("{\"message\":\"token expired\"}".utf8), statusCode: 200, signedNonce: signed)
        }
    }

    @Test("MiCloudClient.getProps parallelizes 100-prop chunks with max concurrency 3 and deterministic merge")
    func parallelGetPropsChunkingBoundedConcurrency() async throws {
        let tracker = ConcurrencyGate(target: 3)
        let session = Self.sampleSession
        let transport = AsyncMiHTTPTransport { req in
            await tracker.enter()
            defer { tracker.leave() }
            let form = String(decoding: req.httpBody ?? Data(), as: UTF8.self)
            let params = Dictionary(uniqueKeysWithValues: form.split(separator: "&").compactMap { pair -> (String, String)? in
                let p = pair.split(separator: "=", maxSplits: 1)
                return p.count == 2 ? (String(p[0]), String(p[1]).removingPercentEncoding ?? String(p[1])) : nil
            })
            let signed = try MiCloudCrypto.signedNonce(ssecurity: session.ssecurity, nonce: params["_nonce"] ?? "")
            let bodyJSON = try JSONDecoder().decode(JSONValue.self, from: try MiCloudCrypto.decryptResponse(params["data"] ?? "", signedNonce: signed))
            let items: [[String: Any]] = (bodyJSON["params"]?.arrayValue ?? []).map {
                ["did": $0["did"]?.stringValue ?? "", "siid": 2, "piid": $0["piid"]?.intValue ?? 0, "code": 0, "value": $0["piid"]?.intValue ?? 0]
            }
            let replyData = try JSONSerialization.data(withJSONObject: ["code": 0, "result": items])
            let encrypted = try MiCloudCrypto.encrypt(String(decoding: replyData, as: UTF8.self), signedNonce: signed)
            return (Data(encrypted.utf8), HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }
        let client = MiCloudClient(session: session, transport: transport, rateLimiter: MiCloudRateLimiter())
        let values = try await client.getProps((1...350).map { MiotPropKey(did: "d\($0)", siid: 2, piid: $0) })
        #expect(values.count == 350 && tracker.calls == 4 && tracker.maxInFlight == 3)
        #expect(values[MiotPropKey(did: "d350", siid: 2, piid: 350)]?.intValue == 350)
    }

    @Test("MiCloudProvider emits stale cached SWR snapshot before cloud discovery completes")
    func swrColdStartEmitsCachedSnapshotBeforeCloud() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("SWR-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let cache = MiTopologyCache(directory: dir)
        let record = MiDeviceRecord(did: "101", name: "书房灯", model: "yeelink.light.ceiling22", isOnline: true, localIp: "192.168.1.40", token: "00112233445566778899aabbccddeeff")
        let room = MiRoom(id: "r1", name: "书房", dids: ["101"], homeId: "h1", homeName: "我家")
        cache.save(CachedMiTopology(savedAt: Date(), devices: [record], rooms: [room], discoveredLANIPsByDid: ["101": "192.168.1.88"]), for: Self.sampleSession)

        let gate = AsyncGate()
        let api = GatedRoomsMiCloudAPI(devices: [record], rooms: [room], values: [MiotFixtures.key("101", 2, 1): .bool(true), MiotFixtures.key("101", 2, 2): .number(66)], gate: gate)
        let provider = MiCloudProvider(sessionLoader: { Self.sampleSession }, apiFactory: { _ in api }, specSource: StubSpecSource(), topologyCache: cache, pollInterval: .seconds(3600), closedPollInterval: .seconds(3600), selectedHomeLoader: { nil })
        var iterator = provider.events().makeAsyncIterator()
        var firstSnap: SynthesizedHome?
        while let event = await iterator.next() {
            if case .snapshotUpdated(let home) = event { firstSnap = home; break }
        }
        let swr = try #require(firstSnap)
        #expect(swr.devices.map(\.id) == ["101"] && swr.closesAwayGap == false && swr.devices.first?.telemetryStale == true)
        #expect(await provider.lanTransportState(for: "101").effectiveIP == "192.168.1.88")

        await gate.open()
        var liveSnap: SynthesizedHome?
        while let event = await iterator.next() {
            if case .snapshotUpdated(let home) = event, home.closesAwayGap { liveSnap = home; break }
        }
        #expect(liveSnap?.devices.first?.telemetryStale == false)
        await provider.shutdown()
    }

    @Test("HAWebSocketProvider executes via WS call_service, falls back to REST, and closes/reconnects across suspension")
    func haWebSocketExecuteFallbackAndSuspension() async throws {
        let restCounter = CounterBox(), socketCounter = CounterBox()
        let firstSocket = ServiceCallTestSocket(), secondSocket = ServiceCallTestSocket()
        let provider = HAWebSocketProvider(baseURLString: "http://192.168.1.20:8123", token: "ha-tok", rediscover: { _ in [] }, allowsToken: { _ in true })
        await provider.setTestSeams(
            connectOverride: nil, reconnectSleep: { _ in },
            webSocketFactory: { _ in socketCounter.next() == 1 ? firstSocket : secondSocket },
            transportSleep: { _ in try await Task.sleep(for: .seconds(3600)) },
            restRequestOverride: { req in
                _ = restCounter.next()
                return (Data("[]".utf8), HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
            }
        )
        var iter = provider.events().makeAsyncIterator()
        while let ev = await iter.next() { if case .statusChanged(.connected) = ev { break } }

        try await provider.execute(.setLightPower(entityId: "light.desk", isOn: true))
        let wsCalls = await firstSocket.callServiceCommands.count
        #expect(restCounter.value == 0 && wsCalls == 1)

        await firstSocket.setNextMode(.reject(code: "invalid_format", message: "bad target"))
        await #expect(throws: HomeProviderError.serviceCallFailed(400, "bad target")) {
            try await provider.execute(.setSwitch(entityId: "switch.fan", isOn: false))
        }
        #expect(restCounter.value == 0)

        await firstSocket.setNextMode(.throwTransport)
        await #expect(throws: HomeProviderError.self) {
            try await provider.execute(.setSwitch(entityId: "switch.fan", isOn: true))
        }
        #expect(restCounter.value == 0)

        var suspended = PollingContext(panelVisible: false, systemActive: false)
        suspended.haTransportSuspended = true
        await provider.setPollingContext(suspended)
        let activeAfterSuspend = await provider.hasActiveWebSocketForTesting
        #expect(!activeAfterSuspend && firstSocket.isCancelled)

        try await provider.execute(.setLightPower(entityId: "light.desk", isOn: false))
        #expect(restCounter.value == 1)

        await provider.setPollingContext(PollingContext(panelVisible: false, systemActive: true))
        while let ev = await iter.next() { if case .statusChanged(.connected) = ev { break } }
        let activeAfterWake = await provider.hasActiveWebSocketForTesting
        #expect(socketCounter.value == 2 && activeAfterWake)
        await provider.shutdown()
    }

    @Test("HAWebSocketProvider never falls back to REST after post-send timeout or mid-flight suspend, and isolates reused reqIds across reconnects")
    func haWebSocketPostSendNoDuplicateRestAndReqIdIsolation() async throws {
        let restCounter = CounterBox(), socketCounter = CounterBox()
        let firstSocket = ServiceCallTestSocket(), secondSocket = ServiceCallTestSocket()
        let staleTimeoutGate = AsyncGate()
        let timeoutCalls = CounterBox()
        let provider = HAWebSocketProvider(baseURLString: "http://192.168.1.20:8123", token: "ha-tok", rediscover: { _ in [] }, allowsToken: { _ in true })
        await provider.setTestSeams(
            connectOverride: nil, reconnectSleep: { _ in },
            webSocketFactory: { _ in socketCounter.next() == 1 ? firstSocket : secondSocket },
            transportSleep: { _ in try await Task.sleep(for: .seconds(3600)) },
            serviceCallTimeout: {
                if timeoutCalls.next() == 1 {
                    await staleTimeoutGate.wait()
                } else {
                    try? await Task.sleep(for: .seconds(3600))
                }
            },
            restRequestOverride: { req in
                _ = restCounter.next()
                return (Data("[]".utf8), HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
            }
        )
        var iter = provider.events().makeAsyncIterator()
        while let ev = await iter.next() { if case .statusChanged(.connected) = ev { break } }

        await firstSocket.setNextMode(.dropReply)
        let inFlight = Task { try await provider.execute(.setSwitch(entityId: "button.bell", isOn: true)) }
        await firstSocket.waitUntilCallServiceSent(count: 1)

        var suspended = PollingContext(panelVisible: false, systemActive: false)
        suspended.haTransportSuspended = true
        await provider.setPollingContext(suspended)
        await #expect(throws: HomeProviderError.self) { try await inFlight.value }
        #expect(restCounter.value == 0)

        await provider.setPollingContext(PollingContext(panelVisible: false, systemActive: true))
        while let ev = await iter.next() { if case .statusChanged(.connected) = ev { break } }

        let secondReplyGate = AsyncGate()
        await secondSocket.setNextMode(.delayReply(secondReplyGate))
        let secondCall = Task { try await provider.execute(.setSwitch(entityId: "switch.desk", isOn: true)) }
        await secondSocket.waitUntilCallServiceSent(count: 1)
        await staleTimeoutGate.open()
        await secondReplyGate.open()
        try await secondCall.value
        #expect(restCounter.value == 0)

        await secondSocket.setNextMode(.dropReply)
        await provider.setTestSeams(
            connectOverride: nil, reconnectSleep: { _ in },
            webSocketFactory: { _ in secondSocket },
            transportSleep: { _ in try await Task.sleep(for: .seconds(3600)) },
            serviceCallTimeout: {},
            restRequestOverride: { req in
                _ = restCounter.next()
                return (Data("[]".utf8), HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
            }
        )
        await #expect(throws: HomeProviderError.self) {
            try await provider.execute(.setSwitch(entityId: "button.bell", isOn: true))
        }
        #expect(restCounter.value == 0)
        await provider.shutdown()
    }

    @Test("HAWebSocketProvider stretches ping interval when closed, idle, or in Low Power Mode")
    func haWebSocketPingIntervalStretches() {
        let base = Date(timeIntervalSince1970: 1_000_000)
        #expect(HAWebSocketProvider.pingInterval(for: PollingContext(panelVisible: true), now: base) == .seconds(25))
        #expect(HAWebSocketProvider.pingInterval(for: PollingContext(panelVisible: false, lastPanelInteractionAt: base), now: base.addingTimeInterval(60)) == .seconds(60))
        #expect(HAWebSocketProvider.pingInterval(for: PollingContext(panelVisible: false, lowPower: true), now: base) == .seconds(120))
        #expect(HAWebSocketProvider.pingInterval(for: PollingContext(panelVisible: false, lastPanelInteractionAt: base), now: base.addingTimeInterval(31 * 60)) == .seconds(120))
    }

    @Test("UpdateSystemDriver.runProcess waits via terminationHandler and cancels long-running child cleanly")
    func updateCheckerNonBusyProcessWait() async throws {
        let output = try await UpdateSystemDriver.runProcess(executable: "/bin/echo", arguments: ["hello-update"])
        #expect(output.exitCode == 0 && String(decoding: output.stdout, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines) == "hello-update")
        let task = Task { try await UpdateSystemDriver.runProcess(executable: "/bin/sleep", arguments: ["30"]) }
        task.cancel()
        await #expect(throws: CancellationError.self) { _ = try await task.value }
    }

    @Test("MiotSpecStore evicts typeByModel and bounds translationsByType")
    func miotSpecStoreMemoryBounds() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("MiotBound-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let specBody = #"{"type":"urn:miot-spec-v2:device:light:0000A001:acme:1","services":[{"iid":2,"type":"urn:miot-spec-v2:service:light:00007802:acme:1","properties":[{"iid":1,"type":"urn:miot-spec-v2:property:on:00000006:acme:1","format":"bool","access":["read","write"]}]}]}"#
        let indexCalls = CounterBox()
        let transport = ScriptedTransport { req in
            let url = req.url!.absoluteString
            if url.contains("instances?status=all") {
                _ = indexCalls.next()
                return (200, [:], #"{"instances":[{"model":"acme.light.v1","version":1,"status":"released","type":"urn:miot-spec-v2:device:light:0000A001:acme:1"}]}"#)
            }
            if url.contains("/instance?type=") { return (200, [:], specBody) }
            if url.contains("/instance/v2/multiLanguage?urn=") { return (200, [:], #"{"data":{"zh_cn":{"service:002":"灯"}}}"#) }
            return (404, [:], "")
        }
        let store = MiotSpecStore(transport: transport, cacheDirectory: dir, indexRetentionDuration: .zero, maxCachedTranslations: 2)
        _ = try await store.spec(model: "acme.light.v1", specType: nil)
        #expect(await store.hasRetainedTypeIndexForTesting == false)
        _ = try await store.spec(model: "acme.light.v1", specType: nil)
        #expect(indexCalls.value == 1)
        let retainedStore = MiotSpecStore(transport: transport, cacheDirectory: dir, indexRetentionDuration: .seconds(60), maxCachedTranslations: 2)
        _ = try await retainedStore.spec(model: "acme.light.v1", specType: nil)
        #expect(await retainedStore.hasRetainedTypeIndexForTesting == true)
        await retainedStore.clearRetainedTypeIndex(token: UUID())
        #expect(await retainedStore.hasRetainedTypeIndexForTesting == true)

        let staleDir = FileManager.default.temporaryDirectory.appendingPathComponent("MiotStale-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: staleDir) }
        try FileManager.default.createDirectory(at: staleDir, withIntermediateDirectories: true)
        let staleIndexFile = staleDir.appendingPathComponent(MiotSpecStore.indexCacheFileName)
        let v1Urn = "urn:miot-spec-v2:device:light:0000A001:stale:1"
        let v2Urn = "urn:miot-spec-v2:device:light:0000A001:stale:2"
        try Data(#"{"instances":[{"model":"stale.light.v1","version":1,"status":"released","type":"\#(v1Urn)"}]}"#.utf8).write(to: staleIndexFile)
        try FileManager.default.setAttributes([.modificationDate: Date.distantPast], ofItemAtPath: staleIndexFile.path)
        let staleAttempts = CounterBox()
        let staleTransport = ScriptedTransport { req in
            let url = req.url!.absoluteString
            if url.contains("instances?status=") {
                if staleAttempts.next() <= 4 { throw URLError(.notConnectedToInternet) }
                return (200, [:], #"{"instances":[{"model":"stale.light.v1","version":2,"status":"released","type":"\#(v2Urn)"}]}"#)
            }
            if url.contains(v1Urn) { return (200, [:], specBody.replacingOccurrences(of: "acme:1", with: "stale:1")) }
            if url.contains(v2Urn) { return (200, [:], specBody.replacingOccurrences(of: "acme:1", with: "stale:2")) }
            return (404, [:], "")
        }
        let staleStore = MiotSpecStore(transport: staleTransport, cacheDirectory: staleDir)
        let firstResolved = try await staleStore.spec(model: "stale.light.v1", specType: nil)
        #expect(firstResolved?.type == v1Urn)
        let refreshedResolved = try await staleStore.spec(model: "stale.light.v1", specType: nil)
        #expect(refreshedResolved?.type == v2Urn)

        for i in 1...4 {
            let urn = "urn:miot-spec-v2:device:light:0000A001:acme:\(i)"
            _ = try await store.spec(model: "acme.light.v\(i)", specType: urn)
            await store.waitForMultiLanguageRefresh(type: urn)
        }
        #expect(await store.cachedTranslationCountForTesting <= 2)
    }

    @MainActor
    @Test("HomeStore preserves safety polling on SWR stale or offline sensors and unlocks decay without safety sensors")
    func pollingDecayUnlocksWithoutSafetySensors() async throws {
        var staleLight = SmartDevice(id: "l1", name: "台灯", roomId: "r1", roomName: "书房", model: "yeelink.light.color4", isOnline: true, kind: .light(LightSpec(entityId: "light.l1", isOn: false)))
        staleLight.telemetryStale = true
        let light = SmartDevice(id: "l1", name: "台灯", roomId: "r1", roomName: "书房", model: "yeelink.light.color4", isOnline: true, kind: .light(LightSpec(entityId: "light.l1", isOn: false)))
        let tempSensor = SmartDevice(id: "t1", name: "温湿度", roomId: "r1", roomName: "书房", model: "lumi.sensor_ht.v1", isOnline: true, kind: .sensor(SensorSpec(temperature: 23.5, humidity: 50)))
        let offlineSensor = SmartDevice(id: "s0", name: "水浸", roomId: "r1", roomName: "厨房", model: "lumi.sensor_wleak.aq1", isOnline: false, kind: .sensor(SensorSpec()))
        let leak = SmartDevice(id: "s1", name: "水浸", roomId: "r1", roomName: "厨房", model: "lumi.sensor_wleak.aq1", isOnline: true, kind: .sensor(SensorSpec(observations: [SensorObservation(sourceId: "s1:leak", kind: .leak, alarming: false)])))

        let provider = MockHomeProvider(snapshot: SynthesizedHome(rooms: [RoomArea(id: "r1", name: "书房")], devices: [staleLight], scenes: []))
        let store = HomeStore(provider: provider, defaults: InMemoryUserDefaults())
        try await store.waitForTestSnapshot()
        #expect(store.safetyAlertsRelyOnPolling && store.pollingContext.safetyAlertsRelyOnPolling)

        await provider.updateSnapshot(SynthesizedHome(rooms: [RoomArea(id: "r1", name: "书房")], devices: [light, tempSensor], scenes: []))
        try await awaitState { store.devices.count == 2 }
        #expect(store.enableSafetyAlerts && !store.safetyAlertsRelyOnPolling && !store.pollingContext.safetyAlertsRelyOnPolling)

        await provider.updateSnapshot(SynthesizedHome(rooms: [RoomArea(id: "r1", name: "书房")], devices: [light, offlineSensor], scenes: []))
        try await awaitState { store.devices.contains { $0.id == "s0" } }
        #expect(store.safetyAlertsRelyOnPolling && store.pollingContext.safetyAlertsRelyOnPolling)

        await provider.updateSnapshot(SynthesizedHome(rooms: [RoomArea(id: "r1", name: "书房")], devices: [light, leak], scenes: []))
        try await awaitState { store.devices.contains { $0.id == "s1" } }
        #expect(store.safetyAlertsRelyOnPolling && store.pollingContext.safetyAlertsRelyOnPolling)
        await store.shutdown()
    }
}

private final class CounterBox: @unchecked Sendable {
    private let lock = NSLock(); private var count = 0
    var value: Int { lock.withLock { count } }
    func next() -> Int { lock.withLock { count += 1; return count } }
}

private final class ConcurrencyGate: @unchecked Sendable {
    private let lock = NSLock(); private let target: Int
    private var inFlight = 0, released = false, _maxInFlight = 0, _calls = 0
    private var waiters: [CheckedContinuation<Void, Never>] = []
    var maxInFlight: Int { lock.withLock { _maxInFlight } }
    var calls: Int { lock.withLock { _calls } }
    init(target: Int) { self.target = target }
    func enter() async {
        let toResume: [CheckedContinuation<Void, Never>]? = lock.withLock {
            inFlight += 1; _calls += 1; _maxInFlight = max(_maxInFlight, inFlight)
            if inFlight == target { released = true; let p = waiters; waiters.removeAll(); return p }
            return released ? [] : nil
        }
        if let toResume { toResume.forEach { $0.resume() }; return }
        await withCheckedContinuation { c in
            if lock.withLock({ if released { return true }; waiters.append(c); return false }) { c.resume() }
        }
    }
    func leave() { lock.withLock { inFlight -= 1 } }
}

private actor AsyncGate {
    private var isOpen = false; private var waiters: [CheckedContinuation<Void, Never>] = []
    func wait() async { if !isOpen { await withCheckedContinuation { waiters.append($0) } } }
    func open() { isOpen = true; let p = waiters; waiters.removeAll(); p.forEach { $0.resume() } }
}

private struct AsyncMiHTTPTransport: MiHTTPTransport {
    let handler: @Sendable (URLRequest) async throws -> (Data, HTTPURLResponse)
    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) { try await handler(request) }
}

private struct GatedRoomsMiCloudAPI: MiCloudAPI {
    let devices: [MiDeviceRecord]; let rooms: [MiRoom]; let values: [MiotPropKey: JSONValue]; let gate: AsyncGate
    func deviceList() async throws -> [MiDeviceRecord] { devices }
    func homeRooms() async throws -> [MiRoom] { await gate.wait(); return rooms }
    func getProps(_ keys: [MiotPropKey]) async throws -> [MiotPropKey: JSONValue] { values }
    func setProps(_ writes: [MiotPropWrite]) async throws {}
    func action(_ call: MiotActionCall) async throws {}
}

private actor ServiceCallTestSocket: HAWebSocketConnection {
    enum Mode { case succeed, reject(code: String, message: String), throwTransport, dropReply, delayReply(AsyncGate) }
    private var frames: [Data] = [Data(#"{"type":"auth_required"}"#.utf8), Data(#"{"type":"auth_ok"}"#.utf8)]
    private var waiter: CheckedContinuation<Data, Error>?; private var nextMode: Mode = .succeed
    private(set) var callServiceCommands: [String] = []
    private var sendWaiters: [(Int, CheckedContinuation<Void, Never>)] = []
    private let cancelBox = CounterBox()
    nonisolated var isCancelled: Bool { cancelBox.value > 0 }
    func setNextMode(_ mode: Mode) { nextMode = mode }
    func waitUntilCallServiceSent(count: Int) async {
        if callServiceCommands.count >= count { return }
        await withCheckedContinuation { sendWaiters.append((count, $0)) }
    }
    nonisolated func resume() {}
    nonisolated func cancel() { _ = cancelBox.next(); Task { await self.finishCancel() } }

    func send(_ text: String) async throws {
        guard !isCancelled else { throw CancellationError() }
        guard let obj = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any],
              let id = obj["id"] as? Int else { return }
        if (1...5).contains(id) {
            enqueue(Data(#"{"id":\#(id),"type":"result","success":true,"result":\#(id == 5 ? "null" : "[]")}"#.utf8))
        } else if obj["type"] as? String == "call_service" {
            callServiceCommands.append(text)
            let remaining = sendWaiters.filter { item in
                if callServiceCommands.count >= item.0 { item.1.resume(); return false }
                return true
            }
            sendWaiters = remaining
            let mode = nextMode; nextMode = .succeed
            switch mode {
            case .succeed: enqueue(Data(#"{"id":\#(id),"type":"result","success":true,"result":{}}"#.utf8))
            case .reject(let c, let m): enqueue(Data(#"{"id":\#(id),"type":"result","success":false,"error":{"code":"\#(c)","message":"\#(m)"}}"#.utf8))
            case .throwTransport: throw URLError(.networkConnectionLost)
            case .dropReply: break
            case .delayReply(let gate):
                Task {
                    await gate.wait()
                    self.enqueue(Data(#"{"id":\#(id),"type":"result","success":true,"result":{}}"#.utf8))
                }
            }
        }
    }

    func receive() async throws -> Data {
        guard !isCancelled else { throw CancellationError() }
        if !frames.isEmpty { return frames.removeFirst() }
        return try await withCheckedThrowingContinuation { c in
            if isCancelled { c.resume(throwing: CancellationError()) } else { waiter = c }
        }
    }
    private func enqueue(_ data: Data) { if let w = waiter { waiter = nil; w.resume(returning: data) } else { frames.append(data) } }
    private func finishCancel() { waiter?.resume(throwing: CancellationError()); waiter = nil }
}
