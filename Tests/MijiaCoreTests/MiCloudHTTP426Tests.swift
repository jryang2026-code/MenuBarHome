import Foundation
import KeychainTestSupport
import PreferencesTestSupport
import StateTestSupport
import Testing
@testable import MijiaCore

/// End-to-end tests for non-destructive HTTP 426 handling on Xiaomi Cloud (#625).
@Suite("MiCloud HTTP 426", .timeLimit(.minutes(1)))
struct MiCloudHTTP426Tests {
    private static let ssecurity = "AQIDBAUGBwgJCgsMDQ4PEA=="
    private static let futureExpiry = Date(timeIntervalSince1970: 2_000_000_000)

    private static let accountA = MiAccount(session: MiSession(
        userId: "10010001",
        cUserId: "c-1001",
        ssecurity: ssecurity,
        serviceToken: "synthetic-token-a",
        region: "cn",
        expiresAt: futureExpiry
    ))

    private static let accountB = MiAccount(session: MiSession(
        userId: "20020002",
        cUserId: "c-2002",
        ssecurity: ssecurity,
        serviceToken: "synthetic-token-b",
        region: "sg",
        expiresAt: futureExpiry
    ))

    // MARK: - Helpers

    private static func formFields(_ request: URLRequest) throws -> [String: String] {
        let form = String(data: request.httpBody ?? Data(), encoding: .utf8) ?? ""
        var fields: [String: String] = [:]
        for pair in form.split(separator: "&") {
            let kv = pair.split(separator: "=", maxSplits: 1).map { String($0).removingPercentEncoding ?? "" }
            if kv.count == 2 { fields[kv[0]] = kv[1] }
        }
        return fields
    }

    private static func encryptedReply(for request: URLRequest, resultJSON: String) throws -> (Int, [String: String], String) {
        let fields = try formFields(request)
        let signed = try MiCloudCrypto.signedNonce(ssecurity: ssecurity, nonce: fields["_nonce"] ?? "")
        let reply = #"{"code":0,"message":"ok","result":"# + resultJSON + "}"
        return (200, [:], try MiCloudCrypto.encrypt(reply, signedNonce: signed))
    }

    private static func apiPath(_ request: URLRequest) -> String {
        String((request.url?.path ?? "").dropFirst("/app".count))
    }

    private static let singleLightListJSON =
        #"{"list":[{"did":"123","name":"书房吸顶灯","model":"yeelink.light.ceiling22","isOnline":true}]}"#
    private static let singleLightRoomJSON =
        #"{"homelist":[{"id":"h1","name":"测试家","roomlist":[{"id":"r1","name":"书房","dids":["123"]}]}]}"#
    private static let singleLightPropsJSON =
        #"[{"did":"123","siid":2,"piid":1,"code":0,"value":true},{"did":"123","siid":2,"piid":2,"code":0,"value":80}]"#

    private static let secondLightListJSON =
        #"{"list":[{"did":"456","name":"卧室插座","model":"cuco.plug.v3","isOnline":true}]}"#
    private static let secondLightRoomJSON =
        #"{"homelist":[{"id":"h2","name":"海外家","roomlist":[{"id":"r2","name":"卧室","dids":["456"]}]}]}"#
    private static let secondLightPropsJSON =
        #"[{"did":"456","siid":2,"piid":1,"code":0,"value":false}]"#

    /// Deterministic signal for waiting on transport or provider events without wall-clock sleeps.
    private actor EventWatcher {
        private var events: [HomeProviderEvent] = []
        private var waiters: [(UUID, @Sendable ([HomeProviderEvent]) -> Bool, CheckedContinuation<Void, Never>)] = []

        func append(_ event: HomeProviderEvent) {
            events.append(event)
            let snapshot = events
            var remaining: [(UUID, @Sendable ([HomeProviderEvent]) -> Bool, CheckedContinuation<Void, Never>)] = []
            for entry in waiters {
                if entry.1(snapshot) {
                    entry.2.resume()
                } else {
                    remaining.append(entry)
                }
            }
            waiters = remaining
        }

        func snapshot() -> [HomeProviderEvent] { events }

        func wait(until predicate: @escaping @Sendable ([HomeProviderEvent]) -> Bool) async {
            if predicate(events) { return }
            let id = UUID()
            await withCheckedContinuation { continuation in
                waiters.append((id, predicate, continuation))
            }
        }
    }

    private final class AtomicMode<Value: Sendable>: @unchecked Sendable {
        private let lock = NSLock()
        private var _value: Value
        init(_ initial: Value) { _value = initial }
        var value: Value {
            get { lock.withLock { _value } }
            set { lock.withLock { _value = newValue } }
        }
    }

    // MARK: - (a) & (b): 426 on reads is non-destructive, surfaces re-login hint, keeps polling, and self-heals on 200

    @Test("a+b) HTTP 426 on reads surfaces re-login hint without rejecting session or stopping polls, and self-heals on 200")
    @MainActor
    func read426IsNonDestructiveAndSelfHeals() async throws {
        let defaults = InMemoryUserDefaults()
        let vaultStorage = MemoryVaultStorage()
        let vault = CredentialVault(storage: vaultStorage.storage)

        #expect(MiSessionStore.saveAccounts([Self.accountA], defaults: defaults, vault: vault))
        let blobBefore = try #require(vaultStorage.rawBlob)
        let writesBefore = vaultStorage.writes

        let mode = AtomicMode<Int>(426)
        let readAttempts = ScriptedTransport.Counter()
        let transport = ScriptedTransport { request in
            let path = Self.apiPath(request)
            _ = readAttempts.increment()
            if mode.value == 426 {
                return (426, [:], #"{"code":426,"message":"secret gateway message"}"#)
            }
            switch path {
            case "/v2/homeroom/gethome_merged", "/v2/homeroom/gethome":
                return try Self.encryptedReply(for: request, resultJSON: Self.singleLightRoomJSON)
            case "/v2/home/device_list_page", "/home/device_list":
                return try Self.encryptedReply(for: request, resultJSON: Self.singleLightListJSON)
            case "/miotspec/prop/get":
                return try Self.encryptedReply(for: request, resultJSON: Self.singleLightPropsJSON)
            default:
                return try Self.encryptedReply(for: request, resultJSON: "[]")
            }
        }

        let provider = MiCloudProvider(
            account: Self.accountA,
            apiFactory: { MiCloudClient(session: $0, transport: transport) },
            specSource: StubSpecSource(),
            pollInterval: .seconds(60),
            closedPollInterval: .seconds(60),
            deviceRefreshEveryPolls: 1000,
            followUpDelay: .seconds(60),
            selectedHomeLoader: { nil }
        )

        let store = HomeStore(provider: MockHomeProvider(), credentialVault: vault, defaults: defaults)
        store.homeBackend = .xiaomiCloud
        store.miAccounts = [Self.accountA]
        store.miSessionExpiresAt = Self.accountA.session.expiresAt
        store.miSessionMaskedUserId = Self.accountA.maskedUserId

        let watcher = EventWatcher()
        let stream = provider.events()
        let forwardTask = Task { @MainActor in
            for await event in stream {
                await watcher.append(event)
                store.handleProviderEvent(event)
            }
        }
        defer {
            forwardTask.cancel()
        }

        try await awaitState {
            if case .disconnected = store.connectionStatus { return true }
            return false
        }
        if case .disconnected(let reason) = store.connectionStatus {
            #expect(reason.contains("HTTP 426"))
        } else {
            Issue.record("Expected disconnected HTTP 426 status, got \(store.connectionStatus)")
        }

        // Re-login hint & action present on panel health and empty-panel diagnosis
        L10n.$overrideLanguage.withValue(.zhHans) {
            #expect(MiCloudError.http(426).localizedDescription.contains("HTTP 426"))
            #expect(MiCloudError.http(426).localizedDescription.contains("重新扫码"))
        }
        L10n.$overrideLanguage.withValue(.en) {
            #expect(MiCloudError.http(426).localizedDescription.contains("HTTP 426"))
            #expect(MiCloudError.http(426).localizedDescription.localizedCaseInsensitiveContains("scan again"))
        }

        #expect(store.emptyPanelDiagnosis == .sessionReauthRequired)
        #expect(store.emptyPanelDiagnosis?.suggestedAction == .reauth)
        if case .blocked(let reason, let action) = store.panelHealth {
            #expect(reason.contains("HTTP 426"))
            #expect(action == .presentMiReauth)
        } else {
            Issue.record("Expected panelHealth .blocked(.presentMiReauth) on 426, got \(store.panelHealth)")
        }

        // Non-destructive: stored session byte-identical, no rejection event, no auto-opened QR, no expired flags
        #expect(vaultStorage.rawBlob == blobBefore)
        #expect(vaultStorage.writes == writesBefore)
        #expect(MiSessionStore.loadAccounts(defaults: defaults, vault: vault) == [Self.accountA])
        #expect(!store.miSessionShowsExpired)
        #expect(!store.miSessionBlocksControl)
        #expect(!store.isShowingMiReauth)
        let eventsAt426 = await watcher.snapshot()
        let expiredEvents = eventsAt426.filter {
            if case .sessionExpired = $0 { return true }
            return false
        }
        #expect(expiredEvents.isEmpty)

        // Polling is still scheduled: switch transport to 200 and wake the backoff wait via setPollingContext
        let attemptsBeforeWake = transport.requests.count
        mode.value = 200
        await provider.setPollingContext(PollingContext(panelVisible: true))

        try await awaitState {
            store.connectionStatus == .connected && !store.devices.isEmpty
        }
        #expect(transport.requests.count > attemptsBeforeWake)
        #expect(store.emptyPanelDiagnosis == nil)
        #expect(store.panelHealth == .ok)
        #expect(vaultStorage.rawBlob == blobBefore)

        // Cached devices remain visible if 426 happens after devices were already loaded
        mode.value = 426
        await provider.refreshNow()
        try await awaitState { store.miSessionShowsLoginRefused426 }
        #expect(store.devices.contains { $0.id == "123" })
        #expect(!store.miSessionShowsExpired)
        #expect(!store.miSessionBlocksControl)
        #expect(vaultStorage.rawBlob == blobBefore)

        await provider.shutdown()
    }

    // MARK: - (c): Two accounts, one 426 → only that account flagged; cached devices survive

    @Test("c) Two accounts where only one returns 426 flags only that account and keeps the healthy account live")
    @MainActor
    func twoAccountsOnlyOneFlaggedOn426() async throws {
        let defaults = InMemoryUserDefaults()
        let vaultStorage = MemoryVaultStorage()
        let vault = CredentialVault(storage: vaultStorage.storage)
        #expect(MiSessionStore.saveAccounts([Self.accountA, Self.accountB], defaults: defaults, vault: vault))
        let blobBefore = try #require(vaultStorage.rawBlob)

        let transportA = ScriptedTransport { _ in
            (426, [:], #"{"code":426,"message":"secret-a"}"#)
        }
        let transportB = ScriptedTransport { request in
            switch Self.apiPath(request) {
            case "/v2/homeroom/gethome_merged", "/v2/homeroom/gethome":
                return try Self.encryptedReply(for: request, resultJSON: Self.secondLightRoomJSON)
            case "/v2/home/device_list_page", "/home/device_list":
                return try Self.encryptedReply(for: request, resultJSON: Self.secondLightListJSON)
            case "/miotspec/prop/get":
                return try Self.encryptedReply(for: request, resultJSON: Self.secondLightPropsJSON)
            default:
                return try Self.encryptedReply(for: request, resultJSON: "[]")
            }
        }

        let provider = MiAccountsProvider(
            accounts: [Self.accountA, Self.accountB],
            apiFactory: { session in
                session.userId == Self.accountA.session.userId
                    ? MiCloudClient(session: session, transport: transportA)
                    : MiCloudClient(session: session, transport: transportB)
            },
            specSource: StubSpecSource(),
            pollInterval: .seconds(60),
            closedPollInterval: .seconds(60),
            deviceRefreshEveryPolls: 1000,
            followUpDelay: .seconds(60),
            selectedHomeLoader: { nil }
        )

        let store = HomeStore(provider: MockHomeProvider(), credentialVault: vault, defaults: defaults)
        store.homeBackend = .xiaomiCloud
        store.miAccounts = [Self.accountA, Self.accountB]

        let watcher = EventWatcher()
        let stream = provider.events()
        let forwardTask = Task { @MainActor in
            for await event in stream {
                await watcher.append(event)
                store.handleProviderEvent(event)
            }
        }
        defer { forwardTask.cancel() }

        try await awaitState {
            store.miAccountStatuses[Self.accountB.id] == .connected
                && {
                    if case .disconnected? = store.miAccountStatuses[Self.accountA.id] {
                        return true
                    }
                    return false
                }()
        }

        // Only account A is flagged; account B is healthy and its device is visible
        #expect(store.devices.contains { $0.id == "456" })
        #expect(store.miAccountStatuses[Self.accountB.id] == .connected)
        if case .disconnected(let reason)? = store.miAccountStatuses[Self.accountA.id] {
            #expect(reason.contains("HTTP 426"))
        } else {
            Issue.record("Expected accountA to be disconnected with HTTP 426")
        }
        if case .degraded(let reason) = store.panelHealth {
            #expect(reason.contains("HTTP 426"))
        } else {
            Issue.record("Expected degraded panelHealth naming HTTP 426 when sibling account is healthy, got \(store.panelHealth)")
        }

        // Neither session rejected or mutated
        #expect(!store.miSessionShowsExpired)
        #expect(!store.miSessionBlocksControl)
        #expect(vaultStorage.rawBlob == blobBefore)
        let events = await watcher.snapshot()
        #expect(events.allSatisfy {
            if case .sessionExpired = $0 { return false }
            return true
        })

        await provider.shutdown()
    }

    // MARK: - (d): Write 426 → failure with re-login message, exactly one send

    @Test("d) Control write failing with 426 reports re-login message, makes exactly one send, and never classifies as authExpired")
    func write426ReportsReloginMessageOnce() async {
        let transport = ScriptedTransport { _ in
            (426, [:], #"{"code":426,"message":"secret-write-body"}"#)
        }
        let client = MiCloudClient(session: Self.accountA.session, transport: transport)
        let write = MiotPropWrite(did: "123", siid: 2, piid: 1, value: .bool(true))

        do {
            try await client.setProps([write])
            Issue.record("Expected setProps to fail on HTTP 426")
        } catch let error as MiCloudError {
            #expect(error == .http(426))
            #expect(transport.requests.count == 1)
            #expect(AdapterErrorCode(classifying: error) == .unknown)

            L10n.$overrideLanguage.withValue(.zhHans) {
                let onlineMsg = ControlFailure.userMessage(for: error, deviceName: "台灯", isDeviceOnline: true, adjustment: false)
                let offlineMsg = ControlFailure.userMessage(for: error, deviceName: "台灯", isDeviceOnline: false, adjustment: false)
                #expect(onlineMsg.contains("HTTP 426"))
                #expect(onlineMsg.contains("重新扫码"))
                #expect(offlineMsg.contains("HTTP 426"))
                #expect(offlineMsg.contains("重新扫码"))
            }
            L10n.$overrideLanguage.withValue(.en) {
                let msg = ControlFailure.userMessage(for: error, deviceName: "Desk Lamp", isDeviceOnline: false, adjustment: false)
                #expect(msg.contains("HTTP 426"))
                #expect(msg.localizedCaseInsensitiveContains("scan again"))
            }
        } catch {
            Issue.record("Unexpected error type: \(error)")
        }
    }

    // MARK: - (e): 401/403 still reject, 429 still rate limits, 404/500 get no re-login hint

    @Test("e) 401/403 still reject session, 429 still rate limits, and 400/404/500 do not get the re-login hint")
    @MainActor
    func statusCodeBoundariesPreserved() async throws {
        // 401 and 403 still decode to sessionExpired and emit .sessionExpired
        #expect(throws: MiCloudError.sessionExpired) {
            try MiCloudClient.decodeResponse(Data(), statusCode: 401, signedNonce: "")
        }
        #expect(throws: MiCloudError.sessionExpired) {
            try MiCloudClient.decodeResponse(Data(), statusCode: 403, signedNonce: "")
        }

        let defaults = InMemoryUserDefaults()
        let vaultStorage = MemoryVaultStorage()
        let vault = CredentialVault(storage: vaultStorage.storage)
        #expect(MiSessionStore.saveAccounts([Self.accountA], defaults: defaults, vault: vault))

        let transport401 = ScriptedTransport { _ in (401, [:], "") }
        let provider401 = MiCloudProvider(
            account: Self.accountA,
            apiFactory: { MiCloudClient(session: $0, transport: transport401) },
            specSource: StubSpecSource(),
            pollInterval: .seconds(60),
            closedPollInterval: .seconds(60),
            deviceRefreshEveryPolls: 1000,
            followUpDelay: .seconds(60),
            selectedHomeLoader: { nil }
        )
        let store401 = HomeStore(provider: MockHomeProvider(), credentialVault: vault, defaults: defaults)
        store401.homeBackend = .xiaomiCloud
        store401.miAccounts = [Self.accountA]
        let watcher401 = EventWatcher()
        let stream401 = provider401.events()
        let task401 = Task { @MainActor in
            for await event in stream401 {
                await watcher401.append(event)
                store401.handleProviderEvent(event)
            }
        }
        defer { task401.cancel() }
        await watcher401.wait { events in
            events.contains { if case .sessionExpired = $0 { return true }; return false }
        }
        try await awaitState { store401.miSessionShowsExpired }
        #expect(store401.miSessionBlocksControl)
        let rejectedAccount = try #require(MiSessionStore.loadAccounts(defaults: defaults, vault: vault).first)
        #expect(rejectedAccount.session.expiresAt != Self.futureExpiry)
        await provider401.shutdown()

        // 429 still triggers rate limiting and is NOT treated as 426
        let limiter = MiCloudRateLimiter(jitter: { 1 })
        let client429 = MiCloudClient(
            session: Self.accountA.session,
            transport: ScriptedTransport { _ in (429, ["Retry-After": "120"], "") },
            rateLimiter: limiter
        )
        await #expect(throws: MiCloudError.http(429)) {
            _ = try await client429.request("v2/home/device_list_page", data: .object([:]))
        }
        #expect(MiCloudClient.isRateLimitError(MiCloudError.http(429)))
        #expect(!MiCloudClient.isRateLimitError(MiCloudError.http(426)))
        #expect(client429.readCooldown >= 119)
        #expect(AdapterErrorCode(classifying: MiCloudError.http(429)) == .rateLimited)

        // 400, 404, 500 do NOT gain the re-login hint
        for status in [400, 404, 500] {
            let err = MiCloudError.http(status)
            #expect(!err.localizedDescription.contains("重新扫码"))
            let errStore = HomeStore(provider: MockHomeProvider(), defaults: InMemoryUserDefaults())
            errStore.homeBackend = .xiaomiCloud
            errStore.miAccounts = [Self.accountA]
            errStore.connectionStatus = .disconnected(err.localizedDescription)
            errStore.sourceStatuses = [.xiaomiCloud: .disconnected(err.localizedDescription)]
            #expect(errStore.emptyPanelDiagnosis == .syncFailed)
            #expect(errStore.emptyPanelDiagnosis?.suggestedAction == .copyDiagnostics)
            if case .blocked(_, let action) = errStore.panelHealth {
                #expect(action == .openConnectionSettings)
            } else {
                Issue.record("Expected openConnectionSettings for HTTP \(status), got \(errStore.panelHealth)")
            }
        }
    }

    // MARK: - (f): Fallback endpoints still tried after 426

    @Test("f) Fallback endpoints are still tried after HTTP 426 (including JSON body with non-zero code)")
    func fallbackEndpointsTriedAfter426() async throws {
        // 1. gethome_merged returns 426 (with a JSON body carrying a non-zero code) → gethome returns 200
        let roomTransport = ScriptedTransport { request in
            switch Self.apiPath(request) {
            case "/v2/homeroom/gethome_merged":
                return (426, [:], #"{"code":-1,"message":"upgrade required"}"#)
            case "/v2/homeroom/gethome":
                return try Self.encryptedReply(for: request, resultJSON: Self.singleLightRoomJSON)
            default:
                return (404, [:], "")
            }
        }
        let roomsClient = MiCloudClient(session: Self.accountA.session, transport: roomTransport)
        let rooms = try await roomsClient.homeRooms()
        #expect(rooms.count == 1)
        #expect(roomTransport.requests.map { Self.apiPath($0) } == [
            "/v2/homeroom/gethome_merged",
            "/v2/homeroom/gethome",
        ])

        // 2. device_list_page returns 426 (even with auth-looking words in body) → home/device_list returns 200
        let deviceTransport = ScriptedTransport { request in
            switch Self.apiPath(request) {
            case "/v2/home/device_list_page":
                return (426, [:], #"{"code":3,"message":"auth err"}"#)
            case "/home/device_list":
                return try Self.encryptedReply(for: request, resultJSON: Self.singleLightListJSON)
            default:
                return (404, [:], "")
            }
        }
        let devicesClient = MiCloudClient(session: Self.accountA.session, transport: deviceTransport)
        let devices = try await devicesClient.deviceList()
        #expect(devices.map(\.did) == ["123"])
        #expect(deviceTransport.requests.map { Self.apiPath($0) } == [
            "/v2/home/device_list_page",
            "/home/device_list",
        ])
    }

    // MARK: - (g): Diagnostic log helper & once-per-transition logging

    @Test("g) HTTP 426 diagnostic log records only status + numeric code or byte length and fires once per transition")
    func diagnosticLogHelperAndTransitionGate() async throws {
        // Pure formatter checks: never leak body text, messages, cookies, tokens, user ids, or paths.
        let secret = "SUPER_SECRET_TOKEN_AND_MESSAGE_10010001"
        let jsonNumeric = Data(#"{"code":-426,"message":"\#(secret)"}"#.utf8)
        let numericLine = MiCloudClient.formatHTTP426DiagnosticLog(statusCode: 426, body: jsonNumeric)
        #expect(numericLine == "Mi cloud HTTP 426 (code=-426)")
        #expect(!numericLine.contains(secret))

        let jsonStringCode = Data(#"{"code":"426","message":"\#(secret)"}"#.utf8)
        let stringCodeLine = MiCloudClient.formatHTTP426DiagnosticLog(statusCode: 426, body: jsonStringCode)
        #expect(stringCodeLine == "Mi cloud HTTP 426 (bytes=\(jsonStringCode.count))")
        #expect(!stringCodeLine.contains(secret))

        let jsonBoolCode = Data(#"{"code":true,"message":"\#(secret)"}"#.utf8)
        #expect(
            MiCloudClient.formatHTTP426DiagnosticLog(statusCode: 426, body: jsonBoolCode)
                == "Mi cloud HTTP 426 (bytes=\(jsonBoolCode.count))"
        )

        let jsonArray = Data(#"[426,"\#(secret)"]"#.utf8)
        #expect(
            MiCloudClient.formatHTTP426DiagnosticLog(statusCode: 426, body: jsonArray)
                == "Mi cloud HTTP 426 (bytes=\(jsonArray.count))"
        )

        let htmlBody = Data("<html><body>\(secret)</body></html>".utf8)
        let htmlLine = MiCloudClient.formatHTTP426DiagnosticLog(statusCode: 426, body: htmlBody)
        #expect(htmlLine == "Mi cloud HTTP 426 (bytes=\(htmlBody.count))")
        #expect(!htmlLine.contains(secret))
        #expect(!htmlLine.contains("html"))

        #expect(MiCloudClient.formatHTTP426DiagnosticLog(statusCode: 426, body: Data()) == "Mi cloud HTTP 426 (bytes=0)")

        // Live transition check: repeated 426s across endpoints log ONCE; a 200 resets the latch.
        let mode = AtomicMode<Int>(426)
        let loggedLines = AtomicMode<[String]>([])
        let limiter = MiCloudRateLimiter(jitter: { 1 })
        let transport = ScriptedTransport { request in
            if mode.value == 426 {
                return (426, [:], #"{"code":99,"message":"\#(secret)"}"#)
            }
            return try Self.encryptedReply(for: request, resultJSON: Self.singleLightListJSON)
        }
        let client = MiCloudClient(
            session: Self.accountA.session,
            transport: transport,
            rateLimiter: limiter,
            onHTTP426TransitionLog: { line in
                var copy = loggedLines.value
                copy.append(line)
                loggedLines.value = copy
            }
        )

        for endpoint in [
            "v2/homeroom/gethome_merged",
            "v2/homeroom/gethome",
            "v2/home/device_list_page",
            "home/device_list",
        ] {
            await #expect(throws: MiCloudError.http(426)) {
                _ = try await client.request(endpoint, data: .object([:]))
            }
        }
        #expect(loggedLines.value == ["Mi cloud HTTP 426 (code=99)"])
        #expect(!loggedLines.value[0].contains(secret))
        #expect(!loggedLines.value[0].contains(Self.accountA.session.userId))
        #expect(!loggedLines.value[0].contains(Self.accountA.session.serviceToken))
        #expect(!loggedLines.value[0].contains("gethome"))

        // First 200 clears the latch; a subsequent new 426 logs once more.
        mode.value = 200
        _ = try await client.request("v2/home/device_list_page", data: .object([:]))
        mode.value = 426
        await #expect(throws: MiCloudError.http(426)) {
            _ = try await client.request("v2/home/device_list_page", data: .object([:]))
        }
        await #expect(throws: MiCloudError.http(426)) {
            _ = try await client.request("home/device_list", data: .object([:]))
        }
        #expect(loggedLines.value == [
            "Mi cloud HTTP 426 (code=99)",
            "Mi cloud HTTP 426 (code=99)",
        ])
    }

    @Test("Multi-account write failing with 426 never retries on sibling account (strictly one send)")
    func multiAccountWrite426DoesNotRetrySibling() async throws {
        let writeCallsA = AtomicMode<Int>(0)
        let writeCallsB = AtomicMode<Int>(0)
        let makeTransport: @Sendable (Bool) -> ScriptedTransport = { failWrites in
            ScriptedTransport { request in
                switch Self.apiPath(request) {
                case "/v2/homeroom/gethome_merged", "/v2/homeroom/gethome":
                    return try Self.encryptedReply(for: request, resultJSON: Self.singleLightRoomJSON)
                case "/v2/home/device_list_page", "/home/device_list":
                    return try Self.encryptedReply(for: request, resultJSON: Self.singleLightListJSON)
                case "/miotspec/prop/get":
                    return try Self.encryptedReply(for: request, resultJSON: Self.singleLightPropsJSON)
                case "/miotspec/prop/set":
                    if failWrites {
                        writeCallsA.value += 1
                        return (426, [:], #"{"code":426,"message":"secret-multi-write"}"#)
                    }
                    writeCallsB.value += 1
                    return try Self.encryptedReply(for: request, resultJSON: #"[{"did":"123","siid":2,"piid":1,"code":0}]"#)
                default:
                    return try Self.encryptedReply(for: request, resultJSON: "[]")
                }
            }
        }
        let transportA = makeTransport(true)
        let transportB = makeTransport(false)
        let provider = MiAccountsProvider(
            accounts: [Self.accountA, Self.accountB],
            apiFactory: { session in
                session.userId == Self.accountA.session.userId
                    ? MiCloudClient(session: session, transport: transportA)
                    : MiCloudClient(session: session, transport: transportB)
            },
            specSource: StubSpecSource(),
            pollInterval: .seconds(60),
            closedPollInterval: .seconds(60),
            deviceRefreshEveryPolls: 1000,
            followUpDelay: .seconds(60),
            selectedHomeLoader: { nil }
        )

        let watcher = EventWatcher()
        let stream = provider.events()
        let forwardTask = Task {
            for await event in stream {
                await watcher.append(event)
            }
        }
        defer { forwardTask.cancel() }

        await watcher.wait { events in
            events.contains {
                if case .snapshotUpdated(let home) = $0 {
                    return home.accountStatuses[Self.accountA.id] == .connected
                        && home.accountStatuses[Self.accountB.id] == .connected
                        && home.devices.contains { $0.id == "123" }
                }
                return false
            }
        }
        let snapshotEvents = await watcher.snapshot()
        let lightDevice = snapshotEvents.reversed().compactMap { event -> SmartDevice? in
            if case .snapshotUpdated(let home) = event {
                return home.devices.first { $0.id == "123" }
            }
            return nil
        }.first
        let entityId: String = switch try #require(lightDevice).kind {
        case .light(let spec): spec.entityId
        default: throw MiotCommandError.unsupported("expected light")
        }

        await #expect(throws: MiCloudError.http(426)) {
            try await provider.execute(.setLightPower(entityId: entityId, isOn: false))
        }
        #expect(writeCallsA.value == 1)
        #expect(writeCallsB.value == 0)
        await provider.shutdown()
    }

    @Test("Aggregate HTTP 426 without per-account statuses does not flag multiple enabled accounts")
    @MainActor
    func aggregate426FallbackRequiresSingleEnabledAccount() {
        let message426 = MiCloudError.http(426).localizedDescription

        let multi = HomeStore(provider: MockHomeProvider(), defaults: InMemoryUserDefaults())
        multi.homeBackend = .xiaomiCloud
        multi.miAccounts = [Self.accountA, Self.accountB]
        multi.miSessionMaskedUserId = Self.accountA.maskedUserId
        multi.miAccountStatuses = [:]
        multi.connectionStatus = .disconnected(message426)
        multi.sourceStatuses = [.xiaomiCloud: .disconnected(message426)]
        #expect(multi.miLoginRefusedAccountIDs.isEmpty)
        #expect(!multi.miSessionShowsLoginRefused426)

        let single = HomeStore(provider: MockHomeProvider(), defaults: InMemoryUserDefaults())
        single.homeBackend = .xiaomiCloud
        single.miAccounts = [Self.accountA]
        single.miSessionMaskedUserId = Self.accountA.maskedUserId
        single.miAccountStatuses = [:]
        single.connectionStatus = .disconnected(message426)
        single.sourceStatuses = [.xiaomiCloud: .disconnected(message426)]
        #expect(single.miLoginRefusedAccountIDs == [Self.accountA.id])

        let primaryOnly = HomeStore(provider: MockHomeProvider(), defaults: InMemoryUserDefaults())
        primaryOnly.homeBackend = .xiaomiCloud
        primaryOnly.miAccounts = []
        primaryOnly.miSessionMaskedUserId = Self.accountA.maskedUserId
        primaryOnly.miAccountStatuses = [:]
        primaryOnly.connectionStatus = .disconnected(message426)
        primaryOnly.sourceStatuses = [.xiaomiCloud: .disconnected(message426)]
        #expect(primaryOnly.miLoginRefusedAccountIDs == ["_primary"])
    }
}
