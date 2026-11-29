import Foundation
import KeychainTestSupport
import PreferencesTestSupport
import Testing
@testable import MijiaCore

private actor HomeSwitchGate {
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var entryWaiters: [CheckedContinuation<Void, Never>] = []
    private var enterCount = 0
    private var released = false

    func enter() async {
        enterCount += 1
        let pending = entryWaiters
        entryWaiters.removeAll()
        for waiter in pending { waiter.resume() }
        if released { return }
        await withTaskCancellationHandler {
            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                if released {
                    cont.resume()
                } else {
                    waiters.append(cont)
                }
            }
        } onCancel: {
            Task { await self.release() }
        }
    }

    func waitUntilEntered(count: Int = 1) async {
        while enterCount < count, !Task.isCancelled {
            await withTaskCancellationHandler {
                await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                    if enterCount >= count || Task.isCancelled {
                        cont.resume()
                    } else {
                        entryWaiters.append(cont)
                    }
                }
            } onCancel: {
                Task { await self.resumeEntryWaiters() }
            }
        }
    }

    private func resumeEntryWaiters() {
        let pending = entryWaiters
        entryWaiters.removeAll()
        for waiter in pending { waiter.resume() }
    }

    func release() {
        released = true
        let pending = waiters
        waiters.removeAll()
        for waiter in pending { waiter.resume() }
    }

    var entries: Int { enterCount }
}

private actor GatedMiCloudAPI: MiCloudAPI {
    let devices: [MiDeviceRecord]
    let rooms: [MiRoom]
    var values: [MiotPropKey: JSONValue]
    private var propGatesByDid: [String: HomeSwitchGate] = [:]
    private var deviceListGate: HomeSwitchGate?
    private(set) var deviceListCalls = 0
    private(set) var getPropsDids: [[String]] = []

    init(devices: [MiDeviceRecord], rooms: [MiRoom], values: [MiotPropKey: JSONValue]) {
        self.devices = devices
        self.rooms = rooms
        self.values = values
    }

    func setPropGate(_ gate: HomeSwitchGate?, forDid did: String) {
        propGatesByDid[did] = gate
    }

    func setDeviceListGate(_ gate: HomeSwitchGate?) {
        deviceListGate = gate
    }

    func setValue(_ key: MiotPropKey, _ value: JSONValue) {
        values[key] = value
    }

    func deviceList() async throws -> [MiDeviceRecord] {
        deviceListCalls += 1
        if let gate = deviceListGate {
            await gate.enter()
            try Task.checkCancellation()
        }
        return devices
    }

    func homeRooms() async throws -> [MiRoom] { rooms }

    func getProps(_ keys: [MiotPropKey]) async throws -> [MiotPropKey: JSONValue] {
        let dids = Array(Set(keys.map(\.did))).sorted()
        getPropsDids.append(dids)
        for did in dids {
            if let gate = propGatesByDid[did] {
                await gate.enter()
            }
        }
        return values.filter { keys.contains($0.key) }
    }

    func setProps(_ writes: [MiotPropWrite]) async throws {}
    func action(_ call: MiotActionCall) async throws {}
}

private actor RejectingMiCloudAPI: MiCloudAPI {
    private(set) var homeRoomsCalls = 0
    private(set) var deviceListCalls = 0

    func deviceList() async throws -> [MiDeviceRecord] {
        deviceListCalls += 1
        throw MiCloudError.sessionExpired
    }

    func homeRooms() async throws -> [MiRoom] {
        homeRoomsCalls += 1
        throw MiCloudError.sessionExpired
    }

    func getProps(_ keys: [MiotPropKey]) async throws -> [MiotPropKey: JSONValue] {
        throw MiCloudError.sessionExpired
    }

    func setProps(_ writes: [MiotPropWrite]) async throws {
        throw MiCloudError.sessionExpired
    }

    func action(_ call: MiotActionCall) async throws {
        throw MiCloudError.sessionExpired
    }
}

private struct HomeSwitchSpecSource: MiotSpecSource {
    let specs: [String: MiotDeviceSpec]
    func spec(model: String, specType: String?) async throws -> MiotDeviceSpec? {
        specs[model]
    }
}

private actor ControlledHomeSwitchProvider: HomeProvider {
    private let eventStreamTokens = EventStreamTokenGenerator()
    private var activeEventStreamToken: UInt64 = 0
    private var continuation: AsyncStream<HomeProviderEvent>.Continuation?
    private var attachWaiters: [CheckedContinuation<Void, Never>] = []
    private(set) var switchedGenerations: [UInt64] = []

    nonisolated func events() -> AsyncStream<HomeProviderEvent> {
        let token = eventStreamTokens.next()
        return AsyncStream { cont in
            Task { await self.setContinuation(cont, token: token) }
        }
    }

    private func setContinuation(_ cont: AsyncStream<HomeProviderEvent>.Continuation, token: UInt64) {
        guard token > activeEventStreamToken else {
            cont.finish()
            return
        }
        activeEventStreamToken = token
        let previous = continuation
        continuation = cont
        previous?.finish()
        let waiters = attachWaiters
        attachWaiters.removeAll()
        for waiter in waiters { waiter.resume() }
    }

    func waitUntilAttached() async {
        guard continuation == nil else { return }
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            if continuation != nil {
                cont.resume()
            } else {
                attachWaiters.append(cont)
            }
        }
    }

    func emit(_ event: HomeProviderEvent) {
        continuation?.yield(event)
    }

    func switchMiHome(generation: UInt64) async {
        switchedGenerations.append(generation)
    }

    func refreshNow() async {}
    func execute(_ command: DeviceCommand) async throws {}
    func shutdown() async { continuation?.finish() }
}

@MainActor
private func waitForMainActor(
    _ label: String,
    // Under the full parallel CI run a 0.05s test here has taken 28s; the suite's 2-minute limit still bounds a real hang.
    timeout: Duration = .seconds(90),
    condition: @MainActor () -> Bool
) async -> Bool {
    let deadline = ContinuousClock.now.advanced(by: timeout)
    while !Task.isCancelled && ContinuousClock.now < deadline {
        if condition() { return true }
        try? await Task.sleep(for: .milliseconds(10))
    }
    return condition()
}

@Suite(.serialized, .timeLimit(.minutes(2)))
struct HomeSwitchLagTests {
    private static let sessionA = MiSession(
        userId: "1001",
        cUserId: "c1001",
        ssecurity: "c2VjcmV0",
        serviceToken: "tokA",
        region: "cn"
    )
    private static let sessionB = MiSession(
        userId: "2002",
        cUserId: "c2002",
        ssecurity: "c2VjcmV0",
        serviceToken: "tokB",
        region: "de"
    )
    private static let devA = MiDeviceRecord(did: "dev-a", name: "A 灯", model: "yeelink.light.ceiling22", isOnline: true)
    private static let devB = MiDeviceRecord(did: "dev-b", name: "B 灯", model: "yeelink.light.ceiling22", isOnline: true)
    private static let twoHomeRooms = [
        MiRoom(id: "room-a", name: "客厅", dids: ["dev-a"], homeId: "home-a", homeName: "A 家"),
        MiRoom(id: "room-b", name: "卧室", dids: ["dev-b"], homeId: "home-b", homeName: "B 家"),
    ]
    private static let twoHomeValues: [MiotPropKey: JSONValue] = [
        MiotPropKey(did: "dev-a", siid: 2, piid: 1): .bool(true),
        MiotPropKey(did: "dev-a", siid: 2, piid: 2): .number(60),
        MiotPropKey(did: "dev-b", siid: 2, piid: 1): .bool(true),
        MiotPropKey(did: "dev-b", siid: 2, piid: 2): .number(88),
    ]

    @MainActor
    private func makeSingleAccountStore(
        api: GatedMiCloudAPI,
        initialHomeId: String = "home-a"
    ) -> (HomeStore, MiCloudProvider, InMemoryUserDefaults) {
        let defaults = InMemoryUserDefaults()
        defaults.set(HomeBackend.xiaomiCloud.rawValue, forKey: "home_backend")
        let defaultsBox = UncheckedUserDefaults(defaults)
        let provider = MiCloudProvider(
            sessionLoader: { Self.sessionA },
            apiFactory: { _ in api },
            specSource: StubSpecSource(),
            localClient: nil,
            pollInterval: .seconds(300),
            closedPollInterval: .seconds(300),
            selectedHomeLoader: { defaultsBox.defaults.string(forKey: MiCloudProvider.selectedHomeKey) ?? initialHomeId }
        )
        // `HomeStore.init(provider:defaults:)` already invokes `startListening()` once; stamp the
        // bare test home id synchronously on MainActor before returning so the initial poll only
        // reads `initialHomeId` and never warms another home's properties.
        let store = HomeStore(provider: provider, defaults: defaults)
        defaults.set(initialHomeId, forKey: MiCloudProvider.selectedHomeKey)
        store.selectedMiHomeId = initialHomeId
        return (store, provider, defaults)
    }

    @Test("Switching home cancels in-flight old-home poll, clears old devices immediately, starts new fetch at once, and drops stale old-home results")
    @MainActor
    func switchCancelsInFlightOldPollAndDropsStaleResults() async {
        let api = GatedMiCloudAPI(devices: [Self.devA, Self.devB], rooms: Self.twoHomeRooms, values: Self.twoHomeValues)
        let (store, provider, _) = makeSingleAccountStore(api: api)
        defer { Task { await provider.shutdown() } }

        #expect(await waitForMainActor("initial home-a") { store.devices.map(\.id) == ["dev-a"] })
        let listCallsBeforeSwitch = await api.deviceListCalls

        // Park an in-flight refresh for home-a inside getProps.
        let homeAGate = HomeSwitchGate()
        await api.setPropGate(homeAGate, forDid: "dev-a")
        let inFlightOldPoll = Task { await provider.refreshNow() }
        await homeAGate.waitUntilEntered()

        // Switch to home-b while home-a's poll is blocked.
        store.selectMiHome("home-b")

        // Synchronously: old devices are gone, loading flag is on, empty-home warning is suppressed.
        #expect(store.devices.isEmpty)
        #expect(store.isSwitchingMiHome)
        #expect(store.otherMiHomesDeviceCountWhenSelectedEmpty == nil)

        // Without releasing homeAGate, home-b fetches immediately and appears.
        #expect(await waitForMainActor("home-b loaded while home-a still parked") {
            store.devices.map(\.id) == ["dev-b"] && !store.isSwitchingMiHome
        })
        #expect(await api.deviceListCalls > listCallsBeforeSwitch)

        // Now let the old home-a getProps finish late — it must be discarded.
        await api.setPropGate(nil, forDid: "dev-a")
        await homeAGate.release()
        await inFlightOldPoll.value
        try? await Task.sleep(for: .milliseconds(30))

        #expect(store.devices.map(\.id) == ["dev-b"])
        #expect(store.selectedMiHomeId == "home-b")
        await provider.shutdown()
    }

    @Test("New home device list is published before slower property fetches complete")
    @MainActor
    func publishesNewHomeListBeforePropertiesFinish() async {
        let api = GatedMiCloudAPI(devices: [Self.devA, Self.devB], rooms: Self.twoHomeRooms, values: Self.twoHomeValues)
        let (store, provider, _) = makeSingleAccountStore(api: api)
        defer { Task { await provider.shutdown() } }

        #expect(await waitForMainActor("initial home-a") { store.devices.map(\.id) == ["dev-a"] })

        // Park home-b's property fetch so we can inspect the panel mid-switch.
        let homeBPropsGate = HomeSwitchGate()
        await api.setPropGate(homeBPropsGate, forDid: "dev-b")

        store.selectMiHome("home-b")
        #expect(store.devices.isEmpty)
        #expect(store.isSwitchingMiHome)

        await homeBPropsGate.waitUntilEntered()

        // Stage-1 device list must already be visible while getProps for dev-b is still parked.
        #expect(await waitForMainActor("stage-1 home-b list") {
            store.devices.map(\.id) == ["dev-b"] && !store.isSwitchingMiHome
        })
        if case .light(let state)? = store.devices.first?.kind {
            #expect(state.isOn == false, "stage-1 device list arrives before live prop values")
        } else {
            Issue.record("expected dev-b light card in stage-1 snapshot")
        }

        // Release getProps and verify live values arrive seamlessly.
        await api.setPropGate(nil, forDid: "dev-b")
        await homeBPropsGate.release()
        #expect(await waitForMainActor("stage-2 home-b live props") {
            if case .light(let state)? = store.devices.first?.kind {
                return state.isOn && state.brightnessPercent == 88
            }
            return false
        })
        await provider.shutdown()
    }

    @Test("Switching back to a previously visited home restores cached snapshot immediately while refreshing")
    @MainActor
    func cachedHomeRestoresSynchronouslyThenRefreshes() async {
        let api = GatedMiCloudAPI(devices: [Self.devA, Self.devB], rooms: Self.twoHomeRooms, values: Self.twoHomeValues)
        let (store, provider, _) = makeSingleAccountStore(api: api)
        defer { Task { await provider.shutdown() } }

        #expect(await waitForMainActor("initial home-a") { store.devices.map(\.id) == ["dev-a"] })

        store.selectMiHome("home-b")
        #expect(await waitForMainActor("home-b full load") {
            if case .light(let state)? = store.devices.first?.kind {
                return store.devices.map(\.id) == ["dev-b"] && state.isOn && state.brightnessPercent == 88
            }
            return false
        })

        // Update dev-a's brightness in the cloud and park its getProps before switching back.
        await api.setValue(MiotPropKey(did: "dev-a", siid: 2, piid: 2), .number(95))
        let homeAPropsGate = HomeSwitchGate()
        await api.setPropGate(homeAPropsGate, forDid: "dev-a")

        store.selectMiHome("home-a")

        // Synchronously restored from cache without flashing empty or loading.
        #expect(store.devices.map(\.id) == ["dev-a"])
        #expect(!store.isSwitchingMiHome)
        if case .light(let state)? = store.devices.first?.kind {
            #expect(state.brightnessPercent == 60)
        }

        // Background refresh still runs immediately and updates brightness to 95.
        await homeAPropsGate.waitUntilEntered()
        await api.setPropGate(nil, forDid: "dev-a")
        await homeAPropsGate.release()
        #expect(await waitForMainActor("home-a refreshed brightness") {
            if case .light(let state)? = store.devices.first?.kind {
                return state.brightnessPercent == 95
            }
            return false
        })
        await provider.shutdown()
    }

    @Test("HomeStore discards buffered old-generation snapshots after a home switch")
    @MainActor
    func homeStoreDropsStaleGenerationSnapshot() async {
        let defaults = InMemoryUserDefaults()
        defaults.set(HomeBackend.xiaomiCloud.rawValue, forKey: "home_backend")
        let provider = ControlledHomeSwitchProvider()
        let store = HomeStore(provider: provider, defaults: defaults)
        defaults.set("home-a", forKey: MiCloudProvider.selectedHomeKey)
        store.selectedMiHomeId = "home-a"
        defer { Task { await provider.shutdown() } }
        await provider.waitUntilAttached()

        let homes = [
            HomeOption(id: "home-a", name: "A 家", deviceCount: 1),
            HomeOption(id: "home-b", name: "B 家", deviceCount: 1),
        ]
        var homeASnap = SynthesizedHome(
            rooms: [RoomArea(id: "room-a", name: "客厅")],
            devices: [SmartDevice(id: "dev-a", name: "A 灯", roomId: "room-a", roomName: "客厅", model: "m", isOnline: true, kind: .light(.init(entityId: "miot:dev-a:2", isOn: true)))]
        )
        homeASnap.homes = homes
        homeASnap.miHomeGeneration = 0
        await provider.emit(.snapshotUpdated(homeASnap))
        #expect(await waitForMainActor("initial gen 0") { store.devices.map(\.id) == ["dev-a"] })

        store.selectMiHome("home-b")
        #expect(store.devices.isEmpty)
        #expect(store.isSwitchingMiHome)

        // Emit a late gen-0 snapshot from home-a — must be discarded.
        await provider.emit(.snapshotUpdated(homeASnap))
        try? await Task.sleep(for: .milliseconds(30))
        #expect(store.devices.isEmpty)
        #expect(store.isSwitchingMiHome)

        // Emit gen-1 snapshot for home-b — must be accepted.
        var homeBSnap = SynthesizedHome(
            rooms: [RoomArea(id: "room-b", name: "卧室")],
            devices: [SmartDevice(id: "dev-b", name: "B 灯", roomId: "room-b", roomName: "卧室", model: "m", isOnline: true, kind: .light(.init(entityId: "miot:dev-b:2", isOn: false)))]
        )
        homeBSnap.homes = homes
        homeBSnap.miHomeGeneration = 1
        await provider.emit(.snapshotUpdated(homeBSnap))
        #expect(await waitForMainActor("gen 1 accepted") {
            store.devices.map(\.id) == ["dev-b"] && !store.isSwitchingMiHome
        })
        #expect(await provider.switchedGenerations == [1])

        // If refresh is blocked (e.g. identity uncertain), switching must not stay stuck in loading state.
        store.identityMigrationDiagnostic = "Keychain unavailable"
        store.selectMiHome("home-a")
        #expect(!store.isSwitchingMiHome)
        #expect(await provider.switchedGenerations == [1])
        await provider.shutdown()
    }

    @Test("Multi-account cross-account home switch clears old devices immediately and publishes new list before properties finish")
    @MainActor
    func multiAccountCrossAccountSwitchFastPath() async {
        let accA = MiAccount(session: Self.sessionA)
        let accB = MiAccount(session: Self.sessionB)
        let apiA = GatedMiCloudAPI(
            devices: [Self.devA],
            rooms: [MiRoom(id: "room-a", name: "客厅", dids: ["dev-a"], homeId: "home-a", homeName: "A 家")],
            values: [
                MiotPropKey(did: "dev-a", siid: 2, piid: 1): .bool(true),
                MiotPropKey(did: "dev-a", siid: 2, piid: 2): .number(50),
            ]
        )
        let apiB = GatedMiCloudAPI(
            devices: [Self.devB],
            rooms: [MiRoom(id: "room-b", name: "卧室", dids: ["dev-b"], homeId: "home-b", homeName: "B 家")],
            values: [
                MiotPropKey(did: "dev-b", siid: 2, piid: 1): .bool(true),
                MiotPropKey(did: "dev-b", siid: 2, piid: 2): .number(77),
            ]
        )
        let defaults = InMemoryUserDefaults()
        let defaultsBox = UncheckedUserDefaults(defaults)
        defaults.set(HomeBackend.xiaomiCloud.rawValue, forKey: "home_backend")
        defaults.set(MiAccountScope.id("home-a", account: accA.id), forKey: MiCloudProvider.selectedHomeKey)

        let provider = MiAccountsProvider(
            accounts: [accA, accB],
            apiFactory: { $0.region == "de" ? apiB : apiA },
            specSource: StubSpecSource(),
            localClientFactory: { nil },
            pollInterval: .seconds(300),
            closedPollInterval: .seconds(300),
            selectedHomeLoader: { defaultsBox.defaults.string(forKey: MiCloudProvider.selectedHomeKey) },
            clearSelectedHome: { defaultsBox.defaults.removeObject(forKey: MiCloudProvider.selectedHomeKey) }
        )
        let store = HomeStore(provider: provider, defaults: defaults)
        defer { Task { await provider.shutdown() } }

        #expect(await waitForMainActor("initial accA home-a") { store.devices.map(\.id) == ["dev-a"] })

        let accBPropsGate = HomeSwitchGate()
        await apiB.setPropGate(accBPropsGate, forDid: "dev-b")

        store.selectMiHome(MiAccountScope.id("home-b", account: accB.id))
        #expect(store.devices.isEmpty)
        #expect(store.isSwitchingMiHome)

        await accBPropsGate.waitUntilEntered()
        // New account's device list appears before its property batch completes, and accA's device never leaks.
        #expect(await waitForMainActor("stage-1 accB dev-b") {
            store.devices.map(\.id) == ["dev-b"] && !store.isSwitchingMiHome
        })

        await apiB.setPropGate(nil, forDid: "dev-b")
        await accBPropsGate.release()
        #expect(await waitForMainActor("stage-2 accB live props") {
            if case .light(let state)? = store.devices.first?.kind {
                return state.isOn && state.brightnessPercent == 77
            }
            return false
        })
        await provider.shutdown()
    }

    private func waitForStreamEvent(
        _ stream: AsyncStream<HomeProviderEvent>,
        timeout: Duration = .seconds(3),
        matching predicate: @escaping @Sendable (HomeProviderEvent) -> Bool
    ) async -> Bool {
        await withTaskGroup(of: Bool.self) { group in
            group.addTask {
                for await event in stream {
                    if predicate(event) { return true }
                }
                return false
            }
            group.addTask {
                try? await Task.sleep(for: timeout)
                return false
            }
            let first = await group.next() ?? false
            group.cancelAll()
            return first
        }
    }

    private func waitForStreamFinish(
        _ stream: AsyncStream<HomeProviderEvent>,
        timeout: Duration = .seconds(3)
    ) async -> Bool {
        await withTaskGroup(of: Bool.self) { group in
            group.addTask {
                for await _ in stream {
                    if Task.isCancelled { return false }
                }
                return !Task.isCancelled
            }
            group.addTask {
                try? await Task.sleep(for: timeout)
                return false
            }
            let first = await group.next() ?? false
            group.cancelAll()
            return first
        }
    }

    private func waitForGate(
        _ gate: HomeSwitchGate,
        timeout: Duration = .seconds(5)
    ) async -> Bool {
        await withTaskGroup(of: Bool.self) { group in
            group.addTask {
                await gate.enter()
                return !Task.isCancelled
            }
            group.addTask {
                try? await Task.sleep(for: timeout)
                return false
            }
            let first = await group.next() ?? false
            group.cancelAll()
            return first
        }
    }

    private func waitUntilGateEntered(
        _ gate: HomeSwitchGate,
        count: Int = 1,
        timeout: Duration = .seconds(5)
    ) async -> Bool {
        await withTaskGroup(of: Bool.self) { group in
            group.addTask {
                await gate.waitUntilEntered(count: count)
                return !Task.isCancelled
            }
            group.addTask {
                try? await Task.sleep(for: timeout)
                return false
            }
            let first = await group.next() ?? false
            group.cancelAll()
            return first
        }
    }

    private func collectStreamEvents(
        _ stream: AsyncStream<HomeProviderEvent>,
        timeout: Duration = .seconds(5),
        until stop: @escaping @Sendable (HomeProviderEvent) -> Bool
    ) async -> (events: [HomeProviderEvent], matched: Bool) {
        await withTaskGroup(of: (events: [HomeProviderEvent], matched: Bool)?.self) { group in
            group.addTask {
                var collected: [HomeProviderEvent] = []
                for await event in stream {
                    collected.append(event)
                    if stop(event) {
                        return (collected, true)
                    }
                }
                return (collected, false)
            }
            group.addTask {
                try? await Task.sleep(for: timeout)
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first ?? ([], false)
        }
    }

    private func drainStreamEvents(
        _ stream: AsyncStream<HomeProviderEvent>,
        timeout: Duration = .seconds(5)
    ) async -> (events: [HomeProviderEvent], finished: Bool) {
        await withTaskGroup(of: (events: [HomeProviderEvent], finished: Bool)?.self) { group in
            group.addTask {
                var collected: [HomeProviderEvent] = []
                for await event in stream {
                    if Task.isCancelled { return nil }
                    collected.append(event)
                }
                return Task.isCancelled ? nil : (collected, true)
            }
            group.addTask {
                try? await Task.sleep(for: timeout)
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first ?? ([], false)
        }
    }

    private func waitForTask(
        _ task: Task<Void, Never>,
        timeout: Duration = .seconds(3)
    ) async -> Bool {
        await withTaskGroup(of: Bool.self) { group in
            group.addTask {
                await withTaskCancellationHandler {
                    await task.value
                    return !Task.isCancelled
                } onCancel: {
                    task.cancel()
                }
            }
            group.addTask {
                try? await Task.sleep(for: timeout)
                return false
            }
            let first = await group.next() ?? false
            group.cancelAll()
            return first
        }
    }

    @Test("Re-attaching MiAccountsProvider.events() finishes the superseded stream and replays the cached snapshot")
    func reattachingMiAccountsEventsReplaysSnapshotAndFinishesPreviousStream() async throws {
        let accA = MiAccount(session: Self.sessionA)
        let accB = MiAccount(session: Self.sessionB)
        let apiA = GatedMiCloudAPI(
            devices: [Self.devA],
            rooms: [MiRoom(id: "room-a", name: "客厅", dids: ["dev-a"], homeId: "home-a", homeName: "A 家")],
            values: [
                MiotPropKey(did: "dev-a", siid: 2, piid: 1): .bool(true),
                MiotPropKey(did: "dev-a", siid: 2, piid: 2): .number(50),
            ]
        )
        let apiB = GatedMiCloudAPI(
            devices: [Self.devB],
            rooms: [MiRoom(id: "room-b", name: "卧室", dids: ["dev-b"], homeId: "home-b", homeName: "B 家")],
            values: [
                MiotPropKey(did: "dev-b", siid: 2, piid: 1): .bool(true),
                MiotPropKey(did: "dev-b", siid: 2, piid: 2): .number(77),
            ]
        )
        let scopedHomeA = MiAccountScope.id("home-a", account: accA.id)
        let provider = MiAccountsProvider(
            accounts: [accA, accB],
            apiFactory: { $0.region == "de" ? apiB : apiA },
            specSource: StubSpecSource(),
            localClientFactory: { nil },
            pollInterval: .seconds(300),
            closedPollInterval: .seconds(300),
            selectedHomeLoader: { scopedHomeA },
            clearSelectedHome: {}
        )
        defer { Task { await provider.shutdown() } }

        let initialReceived = HomeSwitchGate()
        let stream1 = provider.events()
        let stream1Drain = Task {
            for await event in stream1 {
                if case .snapshotUpdated(let home) = event, home.devices.map(\.id) == ["dev-a"] {
                    await initialReceived.release()
                }
            }
        }
        defer { stream1Drain.cancel() }
        let receivedInitial = await waitForGate(initialReceived, timeout: .seconds(5))
        try #require(receivedInitial, "expected initial MiAccountsProvider snapshot before re-attach")

        // Re-subscribe after the initial snapshot already landed and children are sleeping for 300s.
        let stream2 = provider.events()
        let replayedToStream2 = await waitForStreamEvent(stream2, timeout: .seconds(5)) { event in
            if case .snapshotUpdated(let home) = event {
                return home.devices.map(\.id) == ["dev-a"]
            }
            return false
        }
        #expect(replayedToStream2)
        #expect(await waitForTask(stream1Drain, timeout: .seconds(5)))
        await provider.shutdown()
    }

    @Test("Out-of-order attach finishes the stale stream and preserves the newer stream across all HomeProvider actors")
    func outOfOrderAttachFinishesStaleStreamAndPreservesNewerStream() async {
        // 1. MiCloudProvider: allocate token 1 then token 2, attach token 2 first, then stale token 1.
        let miAPI = GatedMiCloudAPI(devices: [Self.devA, Self.devB], rooms: Self.twoHomeRooms, values: Self.twoHomeValues)
        let miProvider = MiCloudProvider(
            sessionLoader: { Self.sessionA },
            apiFactory: { _ in miAPI },
            specSource: StubSpecSource(),
            localClient: nil,
            pollInterval: .seconds(300),
            closedPollInterval: .seconds(300),
            selectedHomeLoader: { "home-a" }
        )
        defer { Task { await miProvider.shutdown() } }
        let miFirst = miProvider.makeDeferredEventStreamForTesting()
        let miSecond = miProvider.makeDeferredEventStreamForTesting()
        await miSecond.attach()
        await miFirst.attach()
        #expect(await waitForStreamFinish(miFirst.stream, timeout: .seconds(5)))
        #expect(await waitForStreamEvent(miSecond.stream, timeout: .seconds(5)) { event in
            if case .snapshotUpdated(let home) = event {
                return home.devices.map(\.id) == ["dev-a"]
            }
            return false
        })
        await miProvider.shutdown()

        // 2. MiAccountsProvider: reverse-order attach keeps token 2 active and drops stale token 1.
        let accA = MiAccount(session: Self.sessionA)
        let multiAPI = GatedMiCloudAPI(
            devices: [Self.devA],
            rooms: [Self.twoHomeRooms[0]],
            values: Self.twoHomeValues
        )
        let scopedHomeA = MiAccountScope.id("home-a", account: accA.id)
        let multiProvider = MiAccountsProvider(
            accounts: [accA],
            apiFactory: { _ in multiAPI },
            specSource: StubSpecSource(),
            localClientFactory: { nil },
            pollInterval: .seconds(300),
            closedPollInterval: .seconds(300),
            selectedHomeLoader: { scopedHomeA },
            clearSelectedHome: {}
        )
        defer { Task { await multiProvider.shutdown() } }
        let multiFirst = multiProvider.makeDeferredEventStreamForTesting()
        let multiSecond = multiProvider.makeDeferredEventStreamForTesting()
        await multiSecond.attach()
        await multiFirst.attach()
        #expect(await waitForStreamFinish(multiFirst.stream, timeout: .seconds(5)))
        #expect(await waitForStreamEvent(multiSecond.stream, timeout: .seconds(5)) { event in
            if case .snapshotUpdated(let home) = event {
                return home.devices.map(\.id) == ["dev-a"]
            }
            return false
        })
        await multiProvider.shutdown()

        // 3. DualSourceHomeProvider
        let haLight = SmartDevice(
            id: "ha-light-ooo", name: "HA 灯", roomId: "ha-room", roomName: "书房",
            model: "ha.light", isOnline: true, kind: .light(.init(entityId: "light.ha_ooo", isOn: true))
        )
        let dualHA = MockHomeProvider(snapshot: SynthesizedHome(rooms: [RoomArea(id: "ha-room", name: "书房")], devices: [haLight]))
        let dual = DualSourceHomeProvider(homeAssistant: dualHA, xiaomiCloud: nil)
        defer { Task { await dual.shutdown() } }
        let dualFirst = dual.makeDeferredEventStreamForTesting()
        let dualSecond = dual.makeDeferredEventStreamForTesting()
        await dualSecond.attach()
        await dualFirst.attach()
        #expect(await waitForStreamFinish(dualFirst.stream, timeout: .seconds(5)))
        #expect(await waitForStreamEvent(dualSecond.stream, timeout: .seconds(5)) { event in
            if case .snapshotUpdated(let home) = event {
                return home.devices.map(\.id) == ["ha-light-ooo"]
            }
            return false
        })
        await dual.shutdown()

        // 4. HAWebSocketProvider
        let haWS = HAWebSocketProvider(baseURLString: "http://192.168.1.50:8123", token: "tok", allowsToken: { _ in true })
        await haWS.setTestSeams(connectOverride: { .authenticatedStayConnected })
        defer { Task { await haWS.shutdown() } }
        let haFirst = haWS.makeDeferredEventStreamForTesting()
        let haSecond = haWS.makeDeferredEventStreamForTesting()
        await haSecond.attach()
        await haFirst.attach()
        #expect(await waitForStreamFinish(haFirst.stream, timeout: .seconds(5)))
        #expect(await waitForStreamEvent(haSecond.stream, timeout: .seconds(5)) { event in
            if case .statusChanged(.connected) = event { return true }
            return false
        })
        await haWS.shutdown()

        // 5. MockHomeProvider & DemoHomeProvider
        let mock = MockHomeProvider(snapshot: SynthesizedHome(devices: [haLight]))
        let mockFirst = mock.makeDeferredEventStreamForTesting()
        let mockSecond = mock.makeDeferredEventStreamForTesting()
        await mockSecond.attach()
        await mockFirst.attach()
        #expect(await waitForStreamFinish(mockFirst.stream, timeout: .seconds(5)))
        #expect(await waitForStreamEvent(mockSecond.stream, timeout: .seconds(5)) { event in
            if case .snapshotUpdated(let home) = event {
                return home.devices.map(\.id) == ["ha-light-ooo"]
            }
            return false
        })

        let demo = DemoHomeProvider()
        let demoFirst = demo.makeDeferredEventStreamForTesting()
        let demoSecond = demo.makeDeferredEventStreamForTesting()
        await demoSecond.attach()
        await demoFirst.attach()
        #expect(await waitForStreamFinish(demoFirst.stream, timeout: .seconds(5)))
        #expect(await waitForStreamEvent(demoSecond.stream, timeout: .seconds(5)) { event in
            if case .snapshotUpdated(let home) = event {
                return !home.devices.isEmpty
            }
            return false
        })
    }

    @Test("Rapid repeated MiCloudProvider.events() calls finish superseded streams and deliver snapshots to the latest consumer")
    func repeatedMiCloudEventsFinishesSupersededStreamsAndDeliversToLatest() async {
        let api = GatedMiCloudAPI(devices: [Self.devA, Self.devB], rooms: Self.twoHomeRooms, values: Self.twoHomeValues)
        let provider = MiCloudProvider(
            sessionLoader: { Self.sessionA },
            apiFactory: { _ in api },
            specSource: StubSpecSource(),
            localClient: nil,
            pollInterval: .seconds(300),
            closedPollInterval: .seconds(300),
            selectedHomeLoader: { "home-a" }
        )
        defer { Task { await provider.shutdown() } }

        let streams = (0..<16).map { _ in provider.events() }
        let deliveredToLatest = await waitForStreamEvent(streams.last!, timeout: .seconds(5)) { event in
            if case .snapshotUpdated(let home) = event {
                return home.devices.map(\.id) == ["dev-a"]
            }
            return false
        }
        #expect(deliveredToLatest)

        let allSupersededFinished = await withTaskGroup(of: Bool.self) { group in
            for superseded in streams.dropLast() {
                group.addTask {
                    await waitForStreamFinish(superseded, timeout: .seconds(5))
                }
            }
            var allFinished = true
            for await finished in group {
                allFinished = allFinished && finished
            }
            return allFinished
        }
        #expect(allSupersededFinished)
        await provider.shutdown()
    }

    @Test("Re-attaching DualSourceHomeProvider.events() finishes the superseded stream and replays merged snapshots")
    func reattachingDualSourceEventsReplaysSnapshotAndFinishesPreviousStream() async throws {
        let haDevice = SmartDevice(
            id: "ha-light-1",
            name: "HA 灯",
            roomId: "ha-room",
            roomName: "书房",
            model: "ha.light",
            isOnline: true,
            kind: .light(.init(entityId: "light.ha_1", isOn: true))
        )
        let haSnap = SynthesizedHome(
            rooms: [RoomArea(id: "ha-room", name: "书房")],
            devices: [haDevice]
        )
        let haProvider = MockHomeProvider(snapshot: haSnap)
        let api = GatedMiCloudAPI(devices: [Self.devA], rooms: [Self.twoHomeRooms[0]], values: Self.twoHomeValues)
        let miProvider = MiCloudProvider(
            sessionLoader: { Self.sessionA },
            apiFactory: { _ in api },
            specSource: StubSpecSource(),
            localClient: nil,
            pollInterval: .seconds(300),
            closedPollInterval: .seconds(300),
            selectedHomeLoader: { "home-a" }
        )
        let dual = DualSourceHomeProvider(homeAssistant: haProvider, xiaomiCloud: miProvider)
        defer { Task { await dual.shutdown() } }

        let initialMerged = HomeSwitchGate()
        let stream1 = dual.events()
        let stream1Drain = Task {
            for await event in stream1 {
                if case .snapshotUpdated(let home) = event {
                    let ids = Set(home.devices.map(\.id))
                    if ids.contains("ha-light-1") && ids.contains("dev-a") {
                        await initialMerged.release()
                    }
                }
            }
        }
        defer { stream1Drain.cancel() }
        let receivedMerged = await waitForGate(initialMerged, timeout: .seconds(5))
        try #require(receivedMerged, "expected initial DualSourceHomeProvider merged snapshot before re-attach")

        let stream2 = dual.events()
        let replayedMerged = await waitForStreamEvent(stream2, timeout: .seconds(5)) { event in
            if case .snapshotUpdated(let home) = event {
                let ids = Set(home.devices.map(\.id))
                return ids.contains("ha-light-1") && ids.contains("dev-a")
            }
            return false
        }
        #expect(replayedMerged)
        #expect(await waitForTask(stream1Drain, timeout: .seconds(5)))
        await dual.shutdown()
    }

    @Test("Re-attaching DualSourceHomeProvider replays HA and Mi pruning reports before snapshot and preserves hidden safety monitoring and long-run timers")
    @MainActor
    func reattachingDualSourceReplaysPruneReportsBeforeSnapshotAndPreservesSafety() async throws {
        let haURL = "http://192.168.1.60:8123"
        let haScope = "ha:\(haURL)"
        let miScope = MiAccount(session: Self.sessionA).id

        let haVisibleLight = SmartDevice(
            id: "ha-light-1", name: "HA 灯", roomId: "ha-room", roomName: "书房",
            model: "ha.light", isOnline: true, kind: .light(.init(entityId: "light.ha_1", isOn: true))
        )
        let miVisibleLight = SmartDevice(
            id: "mi-light-1", name: "米家灯", roomId: "mi-room", roomName: "客厅",
            model: "yeelink.light.ceiling22", isOnline: true,
            kind: .light(.init(entityId: "miot:mi-light-1:2", isOn: true)),
            accountId: miScope
        )
        let haLeak = SmartDevice(
            id: "ha-leak-1", name: "HA 厨房水浸", roomId: "ha-kitchen", roomName: "厨房",
            model: "ha.sensor", isOnline: true,
            kind: .sensor(SensorSpec(
                battery: 90,
                observations: [SensorObservation(sourceId: "ha-leak-1#binary_sensor.leak", kind: .leak, alarming: true)]
            ))
        )
        let haHeaterPlug = SmartDevice(
            id: "ha-heater-plug", name: "HA 取暖插座", roomId: "ha-room", roomName: "书房",
            model: "ha.plug", isOnline: true,
            kind: .plug(PlugSpec(switchEntityId: "switch.ha_heater", isOn: true, powerWatts: 1200, powerWritable: true))
        )
        let miHeaterPlug = SmartDevice(
            id: "mi-heater-plug", name: "米家取暖插座", roomId: "mi-room", roomName: "客厅",
            model: "cuco.plug.v3", isOnline: true,
            kind: .plug(PlugSpec(switchEntityId: "miot:mi-heater-plug:2", isOn: true, powerWatts: 1500, powerWritable: true)),
            accountId: miScope
        )

        func makeReport(
            scope: String,
            connection: ConnectionCapabilityID,
            devices: [SmartDevice]
        ) -> MiotTypePruneReport {
            MiotTypePruneReport(
                scope: scope,
                hiddenIndexedDevices: devices.map { device in
                    let keys = device.referencedEntityIds.isEmpty ? [device.id] : device.referencedEntityIds
                    return CapabilityIndexedDevice(
                        id: device.id, name: device.name, category: device.capabilityCategoryID,
                        connection: connection, sourceScope: scope,
                        isSourceAvailable: true, upstreamHiddenOrDisabled: false, participatesInAllOff: false,
                        safetySignals: [.leak, .longRunningPlug], readKeys: keys, safetyReadKeys: keys
                    )
                },
                hiddenDeviceIds: Set(devices.map(\.id)),
                safetyDevices: devices
            )
        }

        let haReport = makeReport(scope: haScope, connection: .homeAssistant, devices: [haLeak, haHeaterPlug])
        let miReport = makeReport(scope: miScope, connection: .xiaomiCloud, devices: [miHeaterPlug])

        // 1. Stream-level check: re-attached stream receives both prune reports strictly before merged snapshot.
        let streamHAMock = MockHomeProvider(snapshot: SynthesizedHome(devices: [haVisibleLight]))
        let streamMiMock = MockHomeProvider(snapshot: SynthesizedHome(devices: [miVisibleLight]))
        let streamDual = DualSourceHomeProvider(homeAssistant: streamHAMock, xiaomiCloud: streamMiMock)
        defer { Task { await streamDual.shutdown() } }

        let initialMergedGate = HomeSwitchGate()
        let reportGate = HomeSwitchGate()
        let reportStream = streamDual.events()
        let reportDrain = Task {
            var sawHA = false
            var sawMi = false
            for await event in reportStream {
                switch event {
                case .snapshotUpdated(let home):
                    let ids = Set(home.devices.map(\.id))
                    if ids.contains(haVisibleLight.id) && ids.contains(miVisibleLight.id) {
                        await initialMergedGate.release()
                    }
                case .haTypePruneChanged(let r) where r.safetyDevices.contains(where: { $0.id == haLeak.id }):
                    sawHA = true
                case .miotTypePruneChanged(let r) where r.safetyDevices.contains(where: { $0.id == miHeaterPlug.id }):
                    sawMi = true
                default:
                    break
                }
                if sawHA && sawMi {
                    await reportGate.release()
                }
            }
        }
        defer { reportDrain.cancel() }
        let initialStream1 = await waitForGate(initialMergedGate, timeout: .seconds(5))
        try #require(initialStream1, "expected initial merged snapshot so both child streams are attached")
        await streamHAMock.sendHATypePrune(haReport)
        await streamMiMock.sendMiotTypePrune(miReport)
        let cachedReports = await waitForGate(reportGate, timeout: .seconds(5))
        try #require(cachedReports, "expected DualSourceHomeProvider to observe HA and Mi prune reports before re-attach")

        let stream2 = streamDual.events()
        let replayed = await collectStreamEvents(stream2, timeout: .seconds(5)) { event in
            if case .snapshotUpdated(let home) = event {
                let ids = Set(home.devices.map(\.id))
                return ids.contains(haVisibleLight.id) && ids.contains(miVisibleLight.id)
            }
            return false
        }
        #expect(replayed.matched)
        #expect(await waitForTask(reportDrain, timeout: .seconds(5)))
        let haReportIndex = replayed.events.firstIndex {
            if case .haTypePruneChanged(let r) = $0 { return r.safetyDevices.map(\.id) == [haLeak.id, haHeaterPlug.id] }
            return false
        }
        let miReportIndex = replayed.events.firstIndex {
            if case .miotTypePruneChanged(let r) = $0 { return r.safetyDevices.map(\.id) == [miHeaterPlug.id] }
            return false
        }
        let snapshotIndex = replayed.events.firstIndex {
            if case .snapshotUpdated(let home) = $0 {
                let ids = Set(home.devices.map(\.id))
                return ids.contains(haVisibleLight.id) && ids.contains(miVisibleLight.id)
            }
            return false
        }
        let unwrappedHAIdx = try #require(haReportIndex, "expected replayed HA prune report")
        let unwrappedMiIdx = try #require(miReportIndex, "expected replayed Mi prune report")
        let unwrappedSnapIdx = try #require(snapshotIndex, "expected replayed merged snapshot")
        #expect(unwrappedHAIdx < unwrappedSnapIdx, "HA prune report must replay before merged snapshot")
        #expect(unwrappedMiIdx < unwrappedSnapIdx, "Mi prune report must replay before merged snapshot")
        await streamDual.shutdown()

        // 2. End-to-end HomeStore.startListening(): hidden devices stay monitored and long-run timers survive re-subscribe.
        let defaults = InMemoryUserDefaults()
        let vault = CredentialVault(storage: MemoryVaultStorage().storage)
        defaults.set(haURL, forKey: "ha_server_url")
        defaults.set(HomeBackend.homeAssistant.rawValue, forKey: "home_backend")
        _ = KeychainHelper.saveToken("ha-token", defaults: defaults, vault: vault)

        let haMock = MockHomeProvider(snapshot: SynthesizedHome(devices: [haVisibleLight]))
        let miMock = MockHomeProvider(snapshot: SynthesizedHome(devices: [miVisibleLight]))
        let dual = DualSourceHomeProvider(homeAssistant: haMock, xiaomiCloud: miMock)
        let store = HomeStore(provider: dual, credentialVault: vault, defaults: defaults)
        defer { Task { await dual.shutdown() } }
        store.toastAutoDismissInterval = nil
        // Keep safety alerts off until the initial hidden plugs have landed so we can seed their
        // long-run timers at a deterministic past timestamp (-35m) before re-subscribing.
        store.enableSafetyAlerts = false
        var selection = store.capabilitySelection
        selection.enabledConnections.formUnion([.homeAssistant, .xiaomiCloud])
        selection.enabledConnectionScopes.formUnion([haScope, miScope])
        selection.enabledCategories.subtract([.sensor, .plug])
        store.capabilitySelection = selection

        #expect(await waitForMainActor("dual initial merged", timeout: .seconds(5)) {
            let ids = Set(store.devices.map(\.id))
            return ids.contains(haVisibleLight.id) && ids.contains(miVisibleLight.id)
        })
        await haMock.sendHATypePrune(haReport)
        await miMock.sendMiotTypePrune(miReport)
        #expect(await waitForMainActor("dual initial hidden safety devices", timeout: .seconds(5)) {
            Set(store.typeHiddenSafetyDevices.map(\.id)) == [haLeak.id, haHeaterPlug.id, miHeaterPlug.id]
        })
        store.enableSafetyAlerts = true
        #expect(store.menuBarShowsHazard)

        // Seed long-run timers 35 minutes in the past (still below the 45-minute threshold).
        // Calling startListening() clears store.miotTypePruneReports; if re-attach drops either report
        // or evaluates before both reports land, SafetyMonitor will wipe activeSinceByDeviceId and the
        // +15m check below (50m total vs 15m reset) will miss the 45m alert.
        let seededAt = Date().addingTimeInterval(-35 * 60)
        _ = store.evaluateSafetyAlerts(now: seededAt)
        store.startListening()
        #expect(await waitForMainActor("dual replayed after startListening", timeout: .seconds(5)) {
            store.hasReceivedInitialSnapshot
                && Set(store.typeHiddenSafetyDevices.map(\.id)) == [haLeak.id, haHeaterPlug.id, miHeaterPlug.id]
        })
        #expect(store.menuBarShowsHazard)
        let longRunAlerts = store.evaluateSafetyAlerts(now: Date().addingTimeInterval(15 * 60))
        let longRunIds = Set(longRunAlerts.map(\.id))
        #expect(longRunIds.contains("longrun:\(haHeaterPlug.id)"), "HA hidden plug long-run timer must survive re-subscribe")
        #expect(longRunIds.contains("longrun:\(miHeaterPlug.id)"), "Mi hidden plug long-run timer must survive re-subscribe")
        await dual.shutdown()
    }

    @Test("Mi pruning report does not replay across home generations during switch or re-subscribe")
    @MainActor
    func miPruneReportDoesNotReplayAcrossHomeGenerations() async throws {
        var specs = MiotFixtures.specs
        specs["bkxh.flood.yf02"] = try MiotCoverageBaselineTests.coverageSpec("bkxh.flood.yf02")
        let specSource = HomeSwitchSpecSource(specs: specs)

        let accA = MiAccount(session: Self.sessionA)
        let leakA = MiDeviceRecord(did: "leak-a", name: "A 家水浸", model: "bkxh.flood.yf02", isOnline: true)
        let leakB = MiDeviceRecord(did: "leak-b", name: "B 家水浸", model: "bkxh.flood.yf02", isOnline: true)
        let api = GatedMiCloudAPI(
            devices: [Self.devA, leakA, Self.devB, leakB],
            rooms: [
                MiRoom(id: "room-a", name: "客厅", dids: ["dev-a", "leak-a"], homeId: "home-a", homeName: "A 家"),
                MiRoom(id: "room-b", name: "卧室", dids: ["dev-b", "leak-b"], homeId: "home-b", homeName: "B 家"),
            ],
            values: [
                MiotPropKey(did: "dev-a", siid: 2, piid: 1): .bool(true),
                MiotPropKey(did: "dev-a", siid: 2, piid: 2): .number(60),
                MiotPropKey(did: "leak-a", siid: 2, piid: 1006): .bool(true),
                MiotPropKey(did: "leak-a", siid: 3, piid: 1003): .number(90),
                MiotPropKey(did: "dev-b", siid: 2, piid: 1): .bool(true),
                MiotPropKey(did: "dev-b", siid: 2, piid: 2): .number(88),
                MiotPropKey(did: "leak-b", siid: 2, piid: 1006): .bool(true),
                MiotPropKey(did: "leak-b", siid: 3, piid: 1003): .number(85),
            ]
        )

        let pruneBox = MiotTypePrunePolicyBox(policy: MiotTypePrunePolicy(
            selection: CapabilitySelection(
                enabledConnections: [.xiaomiCloud],
                enabledConnectionScopes: [accA.id],
                enabledFeatures: [],
                enabledCategories: [.light]
            ),
            safetyPolicy: SafetyRetentionPolicy(enabledSignals: [.leak]),
            sourceScope: accA.id
        ))
        let defaults = InMemoryUserDefaults()
        let defaultsBox = UncheckedUserDefaults(defaults)
        defaults.set(HomeBackend.xiaomiCloud.rawValue, forKey: "home_backend")
        let scopedHomeA = MiAccountScope.id("home-a", account: accA.id)
        let scopedHomeB = MiAccountScope.id("home-b", account: accA.id)
        defaults.set(scopedHomeA, forKey: MiCloudProvider.selectedHomeKey)

        let provider = MiAccountsProvider(
            accounts: [accA],
            apiFactory: { _ in api },
            specSource: specSource,
            localClientFactory: { nil },
            pollInterval: .seconds(300),
            closedPollInterval: .seconds(300),
            selectedHomeLoader: { defaultsBox.defaults.string(forKey: MiCloudProvider.selectedHomeKey) },
            clearSelectedHome: { defaultsBox.defaults.removeObject(forKey: MiCloudProvider.selectedHomeKey) },
            typePrunePolicyLoader: { pruneBox.get() }
        )
        let store = HomeStore(provider: provider, defaults: defaults)
        defer { Task { await provider.shutdown() } }
        store.toastAutoDismissInterval = nil
        store.enableSafetyAlerts = true
        var selection = store.capabilitySelection
        selection.enabledConnections.insert(.xiaomiCloud)
        selection.enabledConnectionScopes.insert(accA.id)
        selection.enabledCategories.remove(.sensor)
        store.capabilitySelection = selection

        // 1. Wait for Home A (gen 0): visible dev-a + hidden leak-a.
        #expect(await waitForMainActor("gen-0 home-a loaded with hidden leak-a", timeout: .seconds(5)) {
            store.devices.map(\.id) == ["dev-a"] && store.typeHiddenSafetyDevices.map(\.id) == ["leak-a"]
        })

        // 2. Park Home B's first read inside deviceList(), then switch Home A -> Home B (gen 1).
        let homeBListGate = HomeSwitchGate()
        await api.setDeviceListGate(homeBListGate)
        store.selectMiHome(scopedHomeB)
        #expect(store.typeHiddenSafetyDevices.map(\.id) == ["leak-a"],
                "switching Mi Home must keep retained hidden safety devices until gen-1 arrives")
        let enteredHomeB = await waitUntilGateEntered(homeBListGate, timeout: .seconds(5))
        try #require(enteredHomeB, "expected switchMiHome(generation: 1) to start fetching home-b")

        // 3. Re-subscribe while Home B's gen-1 read is still pending: Home A's gen-0 prune report MUST NOT replay.
        // Using two deferred attaches captures the exact replayed event sequence deterministically with no sleep.
        let probe1 = provider.makeDeferredEventStreamForTesting()
        let probe2 = provider.makeDeferredEventStreamForTesting()
        await probe1.attach()
        await probe2.attach()
        let drainedProbe1 = await drainStreamEvents(probe1.stream, timeout: .seconds(5))
        try #require(drainedProbe1.finished, "superseded probe1 stream must finish promptly on re-attach")
        let replayedDuringSwitch = drainedProbe1.events
        #expect(replayedDuringSwitch.contains {
            if case .statusChanged = $0 { return true }
            return false
        }, "expected replayStateToCurrentContinuation to replay status on re-attach")
        #expect(!replayedDuringSwitch.contains {
            if case .miotTypePruneChanged = $0 { return true }
            return false
        }, "gen-0 Home A pruning report must not replay after switch to gen-1 Home B")
        // Verify HomeStore directly discards late buffered gen-0 prune reports without overwriting
        // or clearing the retained hidden safety set.
        let lateGen0Report = MiotTypePruneReport(
            scope: accA.id,
            hiddenIndexedDevices: [],
            hiddenDeviceIds: ["leak-a"],
            safetyDevices: [SmartDevice(
                id: "leak-a", name: "A 家水浸", roomId: "\(accA.id)/room-a", roomName: "客厅",
                model: "bkxh.flood.yf02", isOnline: true,
                kind: .sensor(SensorSpec(
                    battery: 90,
                    observations: [SensorObservation(sourceId: "leak-a#miot:2", kind: .leak, alarming: true)]
                )),
                accountId: accA.id
            )],
            miHomeGeneration: 0
        )
        let staleDifferentGen0Report = MiotTypePruneReport(
            scope: accA.id,
            hiddenIndexedDevices: [],
            hiddenDeviceIds: ["leak-stale-gen0"],
            safetyDevices: [SmartDevice(
                id: "leak-stale-gen0", name: "过期水浸", roomId: "\(accA.id)/room-a", roomName: "客厅",
                model: "bkxh.flood.yf02", isOnline: true,
                kind: .sensor(SensorSpec(
                    battery: 90,
                    observations: [SensorObservation(sourceId: "leak-stale-gen0#miot:2", kind: .leak, alarming: true)]
                )),
                accountId: accA.id
            )],
            miHomeGeneration: 0
        )
        let staleEmptyGen0Report = MiotTypePruneReport(
            scope: accA.id,
            hiddenIndexedDevices: [],
            hiddenDeviceIds: [],
            safetyDevices: [],
            miHomeGeneration: 0
        )
        store.handleProviderEvent(.miotTypePruneChanged(staleDifferentGen0Report))
        #expect(store.typeHiddenSafetyDevices.map(\.id) == ["leak-a"],
                "HomeStore must discard stale-generation Mi prune reports without overwriting retained devices")
        store.handleProviderEvent(.miotTypePruneChanged(staleEmptyGen0Report))
        #expect(store.typeHiddenSafetyDevices.map(\.id) == ["leak-a"],
                "HomeStore must discard stale-generation empty Mi prune reports without clearing retained devices")

        // 4. Release Home B's in-flight switch fetch -> gen-1 Home B report lands on the active stream
        // (`probe2`), and re-subscribing HomeStore replays gen-1 Home B (`dev-b` + `leak-b`).
        await api.setDeviceListGate(nil)
        await homeBListGate.release()
        let gen1Delivered = await collectStreamEvents(probe2.stream, timeout: .seconds(5)) { event in
            if case .snapshotUpdated(let home) = event {
                return home.devices.map(\.id) == ["dev-b"] && home.miHomeGeneration == 1
            }
            return false
        }
        #expect(gen1Delivered.matched, "in-flight switchMiHome(generation: 1) must deliver Home B on re-attached stream")
        #expect(gen1Delivered.events.contains {
            if case .miotTypePruneChanged(let r) = $0 {
                return r.miHomeGeneration == 1 && r.safetyDevices.map(\.id) == ["leak-b"]
            }
            return false
        }, "Home B prune report must carry generation 1 and leak-b")
        store.startListening()
        #expect(await waitForMainActor("gen-1 home-b hidden leak-b replayed after startListening", timeout: .seconds(5)) {
            store.hasReceivedInitialSnapshot
                && store.devices.map(\.id) == ["dev-b"]
                && store.typeHiddenSafetyDevices.map(\.id) == ["leak-b"]
        })
        await provider.shutdown()

        // 5. DualSourceHomeProvider: switching Mi Home A -> B drops stale gen-0 Mi prune report while keeping HA's report.
        let haScope = "ha:http://192.168.1.60:8123"
        let haLeak = SmartDevice(
            id: "ha-leak-keep", name: "HA 水浸", roomId: "ha-kitchen", roomName: "厨房",
            model: "ha.sensor", isOnline: true,
            kind: .sensor(SensorSpec(
                battery: 90,
                observations: [SensorObservation(sourceId: "ha-leak-keep#binary_sensor.leak", kind: .leak, alarming: true)]
            ))
        )
        let haMock = MockHomeProvider(snapshot: SynthesizedHome(devices: [
            SmartDevice(id: "ha-light-keep", name: "HA 灯", roomId: "ha-room", roomName: "书房",
                        model: "ha.light", isOnline: true, kind: .light(.init(entityId: "light.ha_keep", isOn: true))),
        ]))
        let miMock = MockHomeProvider(snapshot: SynthesizedHome(devices: [
            SmartDevice(id: "dev-a", name: "A 灯", roomId: "room-a", roomName: "客厅",
                        model: "yeelink.light.ceiling22", isOnline: true,
                        kind: .light(.init(entityId: "miot:dev-a:2", isOn: true)), accountId: accA.id),
        ]))
        let dual = DualSourceHomeProvider(homeAssistant: haMock, xiaomiCloud: miMock)
        defer { Task { await dual.shutdown() } }

        let dualMergedGate = HomeSwitchGate()
        let dualInitialGate = HomeSwitchGate()
        let dualStream1 = dual.events()
        let dualDrain1 = Task {
            var sawHA = false
            var sawMi = false
            for await event in dualStream1 {
                switch event {
                case .snapshotUpdated(let home):
                    let ids = Set(home.devices.map(\.id))
                    if ids.contains("ha-light-keep") && ids.contains("dev-a") {
                        await dualMergedGate.release()
                    }
                case .haTypePruneChanged(let r) where r.safetyDevices.contains(where: { $0.id == haLeak.id }):
                    sawHA = true
                case .miotTypePruneChanged(let r) where r.safetyDevices.contains(where: { $0.id == "leak-a" }):
                    sawMi = true
                default:
                    break
                }
                if sawHA && sawMi {
                    await dualInitialGate.release()
                }
            }
        }
        defer { dualDrain1.cancel() }
        let dualSawMerged = await waitForGate(dualMergedGate, timeout: .seconds(5))
        try #require(dualSawMerged, "expected both child mocks attached to DualSourceHomeProvider")
        await haMock.sendHATypePrune(MiotTypePruneReport(
            scope: haScope, hiddenIndexedDevices: [], hiddenDeviceIds: [haLeak.id], safetyDevices: [haLeak]
        ))
        await miMock.sendMiotTypePrune(lateGen0Report)
        let dualSawInitial = await waitForGate(dualInitialGate, timeout: .seconds(5))
        try #require(dualSawInitial)

        await dual.switchMiHome(generation: 1)
        let dualStream2 = dual.events()
        let dualReplayed = await collectStreamEvents(dualStream2, timeout: .seconds(5)) { event in
            if case .snapshotUpdated = event { return true }
            return false
        }
        #expect(dualReplayed.matched)
        #expect(await waitForTask(dualDrain1, timeout: .seconds(5)))
        let replayedHA = dualReplayed.events.contains {
            if case .haTypePruneChanged(let r) = $0 { return r.safetyDevices.contains { $0.id == haLeak.id } }
            return false
        }
        let replayedStaleMi = dualReplayed.events.contains {
            if case .miotTypePruneChanged(let r) = $0 { return r.safetyDevices.contains { $0.id == "leak-a" } }
            return false
        }
        #expect(replayedHA, "HA pruning report must still replay across a Mi home switch")
        #expect(!replayedStaleMi, "stale gen-0 Mi pruning report must not replay from DualSourceHomeProvider after switchMiHome(generation: 1)")
        await dual.shutdown()
    }

    @Test("Switching Mi home in dual-source mode preserves long-run timers of hidden safety devices still in scope")
    @MainActor
    func switchingMiHomeInDualSourcePreservesHiddenSafetyLongRunTimer() async throws {
        let haURL = "http://192.168.1.61:8123"
        let haScope = "ha:\(haURL)"
        let miScope = MiAccount(session: Self.sessionA).id

        let haVisibleLight = SmartDevice(
            id: "ha-light-keep", name: "HA 书房灯", roomId: "ha-study", roomName: "书房",
            model: "ha.light", isOnline: true,
            kind: .light(.init(entityId: "light.ha_study", isOn: true))
        )
        let devALight = SmartDevice(
            id: "dev-a", name: "A 客厅灯", roomId: "room-a", roomName: "客厅",
            model: "yeelink.light.ceiling22", isOnline: true,
            kind: .light(.init(entityId: "miot:dev-a:2", isOn: true)),
            accountId: miScope
        )
        let devBLight = SmartDevice(
            id: "dev-b", name: "B 卧室灯", roomId: "room-b", roomName: "卧室",
            model: "yeelink.light.ceiling22", isOnline: true,
            kind: .light(.init(entityId: "miot:dev-b:2", isOn: true)),
            accountId: miScope
        )
        let miHeaterPlug = SmartDevice(
            id: "mi-heater-a", name: "A 取暖器插座", roomId: "room-a", roomName: "客厅",
            model: "cuco.plug.v3", isOnline: true,
            kind: .plug(PlugSpec(switchEntityId: "miot:mi-heater-a:2", isOn: true, powerWatts: 1500, powerWritable: true)),
            accountId: miScope
        )
        let miOtherPlug = SmartDevice(
            id: "mi-heater-b", name: "B 取暖器插座", roomId: "room-b", roomName: "卧室",
            model: "cuco.plug.v3", isOnline: true,
            kind: .plug(PlugSpec(switchEntityId: "miot:mi-heater-b:2", isOn: true, powerWatts: 1200, powerWritable: true)),
            accountId: miScope
        )
        let homes = [
            HomeOption(id: "home-a", name: "A 家", deviceCount: 2),
            HomeOption(id: "home-b", name: "B 家", deviceCount: 2),
        ]

        func makePruneReport(devices: [SmartDevice], generation: UInt64) -> MiotTypePruneReport {
            MiotTypePruneReport(
                scope: miScope,
                hiddenIndexedDevices: devices.map { device in
                    let keys = device.referencedEntityIds.isEmpty ? [device.id] : device.referencedEntityIds
                    return CapabilityIndexedDevice(
                        id: device.id, name: device.name, category: device.capabilityCategoryID,
                        connection: .xiaomiCloud, sourceScope: miScope,
                        isSourceAvailable: true, upstreamHiddenOrDisabled: false, participatesInAllOff: false,
                        safetySignals: [.longRunningPlug], readKeys: keys, safetyReadKeys: keys
                    )
                },
                hiddenDeviceIds: Set(devices.map(\.id)),
                safetyDevices: devices,
                miHomeGeneration: generation
            )
        }

        let defaults = InMemoryUserDefaults()
        let vault = CredentialVault(storage: MemoryVaultStorage().storage)
        defaults.set(haURL, forKey: "ha_server_url")
        defaults.set(HomeBackend.homeAssistant.rawValue, forKey: "home_backend")
        _ = KeychainHelper.saveToken("ha-token", defaults: defaults, vault: vault)

        let haMock = MockHomeProvider(snapshot: SynthesizedHome(
            rooms: [RoomArea(id: "ha-study", name: "书房")],
            devices: [haVisibleLight]
        ))
        let miProvider = ControlledHomeSwitchProvider()
        let dual = DualSourceHomeProvider(homeAssistant: haMock, xiaomiCloud: miProvider)
        let store = HomeStore(provider: dual, credentialVault: vault, defaults: defaults)
        defer { Task { await dual.shutdown() } }
        store.toastAutoDismissInterval = nil
        // Keep safety alerts off until the initial hidden plugs have landed so we can seed the
        // heater's long-run timer deterministically at -35m before switching Mi homes.
        store.enableSafetyAlerts = false
        var selection = store.capabilitySelection
        selection.enabledConnections.formUnion([.homeAssistant, .xiaomiCloud])
        selection.enabledConnectionScopes.formUnion([haScope, miScope])
        selection.enabledCategories.remove(.plug)
        store.capabilitySelection = selection

        await miProvider.waitUntilAttached()
        var allHomesSnap = SynthesizedHome(
            rooms: [RoomArea(id: "room-a", name: "客厅"), RoomArea(id: "room-b", name: "卧室")],
            devices: [devALight, devBLight]
        )
        allHomesSnap.homes = homes
        allHomesSnap.miHomeGeneration = 0
        await miProvider.emit(.statusChanged(.connected))
        await miProvider.emit(.miotTypePruneChanged(makePruneReport(devices: [miHeaterPlug, miOtherPlug], generation: 0)))
        await miProvider.emit(.snapshotUpdated(allHomesSnap))

        #expect(await waitForMainActor("dual all-homes loaded with hidden heaters", timeout: .seconds(5)) {
            Set(store.devices.map(\.id)) == [haVisibleLight.id, devALight.id, devBLight.id]
                && Set(store.typeHiddenSafetyDevices.map(\.id)) == [miHeaterPlug.id, miOtherPlug.id]
                && store.homes.count == 2
        })

        // Seed the hidden heater's accumulated runtime at 35 minutes before now (< 45m threshold).
        store.enableSafetyAlerts = true
        let seededAt = Date().addingTimeInterval(-35 * 60)
        #expect(store.evaluateSafetyAlerts(now: seededAt).isEmpty)

        // Switch from "all homes" (nil) -> "home-a" while the gen-1 Mi read is delayed.
        // DualSourceHomeProvider.switchMiHome publishes an HA-only intermediate snapshot before
        // gen-1 lands; HomeStore must retain the previous Mi pruning report so SafetyMonitor does
        // not wipe activeSinceByDeviceId for mi-heater-a during that intermediate evaluation.
        let snapshotGenBeforeSwitch = store.snapshotGeneration
        store.selectMiHome("home-a")
        #expect(store.isSwitchingMiHome)
        #expect(store.devices.map(\.id) == [haVisibleLight.id])
        #expect(Set(store.typeHiddenSafetyDevices.map(\.id)) == [miHeaterPlug.id, miOtherPlug.id],
                "selectMiHome must not drop Mi pruning reports synchronously")

        #expect(await waitForMainActor("dual HA-only intermediate snapshot evaluated during switch", timeout: .seconds(5)) {
            store.snapshotGeneration > snapshotGenBeforeSwitch
                && store.devices.map(\.id) == [haVisibleLight.id]
                && store.isSwitchingMiHome
        })
        #expect(await miProvider.switchedGenerations == [1])
        #expect(store.typeHiddenSafetyDevices.contains { $0.id == miHeaterPlug.id },
                "hidden heater must remain in typeHiddenSafetyDevices across intermediate HA-only snapshot")

        // Now deliver the delayed gen-1 read for home-a (containing mi-heater-a, dropping mi-heater-b).
        var homeASnap = SynthesizedHome(
            rooms: [RoomArea(id: "room-a", name: "客厅")],
            devices: [devALight]
        )
        homeASnap.homes = homes
        homeASnap.miHomeGeneration = 1
        await miProvider.emit(.miotTypePruneChanged(makePruneReport(devices: [miHeaterPlug], generation: 1)))
        await miProvider.emit(.snapshotUpdated(homeASnap))

        #expect(await waitForMainActor("gen-1 home-a settled with retained heater", timeout: .seconds(5)) {
            Set(store.devices.map(\.id)) == [haVisibleLight.id, devALight.id]
                && !store.isSwitchingMiHome
                && store.typeHiddenSafetyDevices.map(\.id) == [miHeaterPlug.id]
        })

        // Original 45-minute deadline (seededAt + 45m) is ~10m after the switch: must not fire
        // early at 44m, and must fire at the original 45m deadline (would miss if timer reset).
        #expect(store.evaluateSafetyAlerts(now: seededAt.addingTimeInterval(44 * 60)).isEmpty)
        let deadlineAlerts = store.evaluateSafetyAlerts(now: seededAt.addingTimeInterval(45 * 60 + 1))
        #expect(deadlineAlerts.map(\.id).contains("longrun:\(miHeaterPlug.id)"),
                "hidden heater accumulated runtime must be preserved and alert at the original 45m deadline")
        await dual.shutdown()
    }

    @Test("Re-subscribing MiCloudProvider after server-side credential rejection replays disconnected state without re-calling the cloud")
    func miCloudReattachAfterRejectionReplaysDisconnectedState() async throws {
        let expectedDisconnected = ConnectionStatus.disconnected(MiCloudError.sessionExpired.localizedDescription)

        // 1. Single-session MiCloudProvider (`account == nil`).
        let singleAPI = RejectingMiCloudAPI()
        let singleProvider = MiCloudProvider(
            sessionLoader: { Self.sessionA },
            apiFactory: { _ in singleAPI },
            specSource: StubSpecSource(),
            localClient: nil,
            pollInterval: .seconds(300),
            closedPollInterval: .seconds(300),
            selectedHomeLoader: { nil }
        )
        defer { Task { await singleProvider.shutdown() } }

        let rejectedOnStream1 = HomeSwitchGate()
        let stream1 = singleProvider.events()
        let stream1Task = Task {
            var sawSessionExpired = false
            var sawDisconnected = false
            for await event in stream1 {
                if case .sessionExpired = event { sawSessionExpired = true }
                if case .statusChanged(let status) = event, status == expectedDisconnected {
                    sawDisconnected = true
                }
                if sawSessionExpired && sawDisconnected {
                    await rejectedOnStream1.release()
                }
            }
        }
        defer { stream1Task.cancel() }
        let singleRejected = await waitForGate(rejectedOnStream1, timeout: .seconds(5))
        try #require(singleRejected, "expected initial rejection on stream1")
        let callsBeforeReattach = await singleAPI.homeRoomsCalls
        #expect(callsBeforeReattach == 1)

        let stream2 = singleProvider.events()
        let replayedSingle = await collectStreamEvents(stream2, timeout: .seconds(5)) { event in
            if case .statusChanged(let status) = event, status == expectedDisconnected {
                return true
            }
            return false
        }
        #expect(replayedSingle.matched, "re-subscribed single-session stream must receive rejected disconnected status")
        #expect(!replayedSingle.events.contains { if case .sessionExpired = $0 { true } else { false } },
                "re-subscribe must not emit a duplicate sessionExpired prompt")
        #expect(await waitForTask(stream1Task, timeout: .seconds(5)))
        #expect(await singleAPI.homeRoomsCalls == callsBeforeReattach, "rejected token must never hit the cloud again")
        #expect(await singleAPI.deviceListCalls == 0)
        await singleProvider.shutdown()

        // 2. Account-scoped MiCloudProvider (`account != nil`): replays both disconnected status and empty expired snapshot.
        let accA = MiAccount(session: Self.sessionA)
        let scopedAPI = RejectingMiCloudAPI()
        let scopedProvider = MiCloudProvider(
            account: accA,
            sessionLoader: { Self.sessionA },
            apiFactory: { _ in scopedAPI },
            specSource: StubSpecSource(),
            localClient: nil,
            pollInterval: .seconds(300),
            closedPollInterval: .seconds(300),
            selectedHomeLoader: { nil }
        )
        defer { Task { await scopedProvider.shutdown() } }

        let scopedRejectedGate = HomeSwitchGate()
        let scopedStream1 = scopedProvider.events()
        let scopedStream1Task = Task {
            var sawSessionExpired = false
            var sawDisconnected = false
            for await event in scopedStream1 {
                if case .sessionExpired = event { sawSessionExpired = true }
                if case .statusChanged(let status) = event, status == expectedDisconnected {
                    sawDisconnected = true
                }
                if sawSessionExpired && sawDisconnected {
                    await scopedRejectedGate.release()
                }
            }
        }
        defer { scopedStream1Task.cancel() }
        let scopedRejected = await waitForGate(scopedRejectedGate, timeout: .seconds(5))
        try #require(scopedRejected, "expected initial rejection on account-scoped stream1")
        let scopedCallsBeforeReattach = await scopedAPI.homeRoomsCalls
        #expect(scopedCallsBeforeReattach == 1)

        let scopedStream2 = scopedProvider.events()
        let replayedScoped = await collectStreamEvents(scopedStream2, timeout: .seconds(5)) { event in
            if case .snapshotUpdated(let home) = event {
                return home.devices.isEmpty && home.expiredAccountIDs == [accA.id]
            }
            return false
        }
        #expect(replayedScoped.matched, "re-subscribed account-scoped stream must receive empty expired snapshot")
        #expect(replayedScoped.events.contains {
            if case .statusChanged(let status) = $0 { return status == expectedDisconnected }
            return false
        }, "re-subscribed account-scoped stream must receive disconnected status")
        #expect(await waitForTask(scopedStream1Task, timeout: .seconds(5)))
        #expect(await scopedAPI.homeRoomsCalls == scopedCallsBeforeReattach)
        #expect(await scopedAPI.deviceListCalls == 0)
        await scopedProvider.shutdown()
    }

    @Test("Calling HomeStore.startListening() again on a live MiCloudProvider or MiAccountsProvider still publishes initial devices")
    @MainActor
    func repeatedStartListeningStillPublishesInitialDevices() async {
        // Single-account MiCloudProvider: back-to-back startListening() after init must never lose its continuation.
        let singleAPI = GatedMiCloudAPI(devices: [Self.devA, Self.devB], rooms: Self.twoHomeRooms, values: Self.twoHomeValues)
        let (singleStore, singleProvider, _) = makeSingleAccountStore(api: singleAPI)
        defer { Task { await singleProvider.shutdown() } }
        singleStore.startListening()
        singleStore.startListening()
        #expect(await waitForMainActor("single-account after repeated startListening", timeout: .seconds(5)) {
            singleStore.devices.map(\.id) == ["dev-a"]
        })
        await singleProvider.shutdown()

        // Multi-account MiAccountsProvider: startListening() after initial snapshot already landed must replay it.
        let accA = MiAccount(session: Self.sessionA)
        let accB = MiAccount(session: Self.sessionB)
        let apiA = GatedMiCloudAPI(
            devices: [Self.devA],
            rooms: [MiRoom(id: "room-a", name: "客厅", dids: ["dev-a"], homeId: "home-a", homeName: "A 家")],
            values: [
                MiotPropKey(did: "dev-a", siid: 2, piid: 1): .bool(true),
                MiotPropKey(did: "dev-a", siid: 2, piid: 2): .number(50),
            ]
        )
        let apiB = GatedMiCloudAPI(
            devices: [Self.devB],
            rooms: [MiRoom(id: "room-b", name: "卧室", dids: ["dev-b"], homeId: "home-b", homeName: "B 家")],
            values: [
                MiotPropKey(did: "dev-b", siid: 2, piid: 1): .bool(true),
                MiotPropKey(did: "dev-b", siid: 2, piid: 2): .number(77),
            ]
        )
        let defaults = InMemoryUserDefaults()
        let defaultsBox = UncheckedUserDefaults(defaults)
        defaults.set(HomeBackend.xiaomiCloud.rawValue, forKey: "home_backend")
        defaults.set(MiAccountScope.id("home-a", account: accA.id), forKey: MiCloudProvider.selectedHomeKey)
        let multiProvider = MiAccountsProvider(
            accounts: [accA, accB],
            apiFactory: { $0.region == "de" ? apiB : apiA },
            specSource: StubSpecSource(),
            localClientFactory: { nil },
            pollInterval: .seconds(300),
            closedPollInterval: .seconds(300),
            selectedHomeLoader: { defaultsBox.defaults.string(forKey: MiCloudProvider.selectedHomeKey) },
            clearSelectedHome: { defaultsBox.defaults.removeObject(forKey: MiCloudProvider.selectedHomeKey) }
        )
        let multiStore = HomeStore(provider: multiProvider, defaults: defaults)
        defer { Task { await multiProvider.shutdown() } }

        // Wait for the first stream to finish loading, then re-subscribe via startListening().
        #expect(await waitForMainActor("multi-account initial before re-listen", timeout: .seconds(5)) {
            multiStore.devices.map(\.id) == ["dev-a"]
        })
        multiStore.startListening()
        #expect(await waitForMainActor("multi-account replayed after startListening", timeout: .seconds(5)) {
            multiStore.hasReceivedInitialSnapshot && multiStore.devices.map(\.id) == ["dev-a"]
        })
        await multiProvider.shutdown()
    }
}
