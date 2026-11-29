import Foundation
import KeychainTestSupport
import PreferencesTestSupport
import Testing
@testable import MijiaCore

struct FirstRunOnboardingTests {
    private final class RequestCounter: @unchecked Sendable {
        private let lock = NSLock()
        private var value = 0
        var requests: Int {
            get { lock.withLock { value } }
            set { lock.withLock { value = newValue } }
        }
        @discardableResult
        func increment() -> Int {
            lock.withLock { value += 1; return value }
        }
    }

    private static let stubMiFactory: @MainActor ([MiAccount]) -> MiAccountsProvider = { _ in
        MiAccountsProvider(accounts: [], localClientFactory: { nil }, pollInterval: .seconds(3600), followUpDelay: .seconds(3600))
    }

    private static let stubHAFactory: @MainActor (String, String) -> any HomeProvider = { _, _ in
        MockHomeProvider()
    }

    @Test("Fresh install does zero background/LAN/update work, keeps onboarding open across relaunch, and restores prior backend after demo")
    @MainActor
    func freshInstallAndDemoLifecycle() async throws {
        let defaults = InMemoryUserDefaults()
        let vault = CredentialVault(storage: MemoryVaultStorage().storage)
        let counter = RequestCounter()

        let store = HomeStore(
            credentialVault: vault,
            miAccountsProviderFactory: Self.stubMiFactory,
            haProviderFactory: Self.stubHAFactory,
            defaults: defaults
        )
        var driver = UpdateSystemDriver.live
        driver.fetchData = { _ in counter.increment(); throw URLError(.notConnectedToInternet) }
        store.updater = AppUpdater(currentVersion: "1.0.0", driver: driver)

        #expect(store.launchIdentityMode == .freshInstall)
        #expect(store.showsFullOnboardingGuide && store.shouldShowOnboarding)
        #expect(!store.shouldAutoDiscoverHomeAssistantOnLAN && !store.isDiscoveringHA && store.discoveredHAInstances.isEmpty)
        #expect(store.shouldSuppressBackgroundNetworkWork)

        await store.checkForUpdatesIfNeeded()
        #expect(counter.requests == 0)

        store.switchBackend(.demo)
        #expect(store.homeBackend == .demo)
        #expect(!store.leaveDemo() && store.showsFullOnboardingGuide)

        let relaunched = HomeStore(
            credentialVault: vault,
            miAccountsProviderFactory: Self.stubMiFactory,
            haProviderFactory: Self.stubHAFactory,
            defaults: defaults
        )
        #expect(relaunched.showsFullOnboardingGuide && relaunched.shouldSuppressBackgroundNetworkWork)
        relaunched.finishOnboardingGuide()
        #expect(relaunched.hasCompletedOnboarding && !relaunched.showsFullOnboardingGuide)
        relaunched.reopenOnboarding()
        #expect(relaunched.showsFullOnboardingGuide)

        let haDefaults = InMemoryUserDefaults()
        let haVault = CredentialVault(storage: MemoryVaultStorage().storage)
        #expect(KeychainHelper.saveToken("ha-tok", defaults: haDefaults, vault: haVault))
        haDefaults.set(HomeBackend.homeAssistant.rawValue, forKey: "home_backend")
        let haStore = HomeStore(provider: MockHomeProvider(), credentialVault: haVault, defaults: haDefaults)
        haStore.hasHASource = true
        haStore.switchBackend(.demo)
        #expect(haStore.leaveDemo() && haStore.homeBackend == .homeAssistant)
    }

    @Test("Legacy users (demo-only, capability-selection-only, or existing account) migrate silently without popping onboarding")
    @MainActor
    func legacyUsersMigrateSilentlyWithoutOnboarding() throws {
        do {
            let defaults = InMemoryUserDefaults()
            defaults.set(HomeBackend.demo.rawValue, forKey: "home_backend")
            let store = HomeStore(
                credentialVault: CredentialVault(storage: MemoryVaultStorage().storage),
                miAccountsProviderFactory: Self.stubMiFactory,
                haProviderFactory: Self.stubHAFactory,
                defaults: defaults
            )
            #expect(store.launchIdentityMode == .legacyPreserved && store.homeBackend == .demo)
            #expect(store.hasCompletedOnboarding && !store.showsFullOnboardingGuide && !store.shouldShowOnboarding)
        }

        do {
            let defaults = InMemoryUserDefaults()
            #expect(ConnectionDisableStore.save(disabledConnections: [], disabledScopes: [], defaults: defaults))
            let store = HomeStore(
                credentialVault: CredentialVault(storage: MemoryVaultStorage().storage),
                miAccountsProviderFactory: Self.stubMiFactory,
                haProviderFactory: Self.stubHAFactory,
                defaults: defaults
            )
            #expect(store.launchIdentityMode == .explicit && store.hasCompletedOnboarding && !store.showsFullOnboardingGuide)
        }

        do {
            let defaults = InMemoryUserDefaults()
            let vault = CredentialVault(storage: MemoryVaultStorage().storage)
            let session = MiSession(userId: "99100", cUserId: "c", ssecurity: "s", serviceToken: "tok", expiresAt: Date(timeIntervalSince1970: 4_000_000_000))
            #expect(MiSessionStore.save(session, defaults: defaults, vault: vault))
            let store = HomeStore(
                credentialVault: vault,
                miAccountsProviderFactory: Self.stubMiFactory,
                haProviderFactory: Self.stubHAFactory,
                defaults: defaults
            )
            #expect(store.launchIdentityMode == .legacyPreserved && store.hasCompletedOnboarding && !store.showsFullOnboardingGuide)
        }
    }

    @Test("Uncertain credential or corrupt selection reads fail closed, suppress live network work, preserve legacy bare home ID, and recover on retry or QR sign-in")
    @MainActor
    func uncertainIdentityFailClosedAndRecovery() async throws {
        let defaults = InMemoryUserDefaults()
        let mem = MemoryVaultStorage()
        let seedVault = CredentialVault(storage: mem.storage)
        let sessionA = MiSession(userId: "88100", cUserId: "c", ssecurity: "s", serviceToken: "tok", expiresAt: Date(timeIntervalSince1970: 4_000_000_000))
        let sessionB = MiSession(userId: "77202", cUserId: "c2", ssecurity: "s2", serviceToken: "tok2", expiresAt: Date(timeIntervalSince1970: 4_000_000_000))
        #expect(MiSessionStore.save(sessionA, defaults: defaults, vault: seedVault))
        #expect(KeychainHelper.saveToken("valid-ha-token", defaults: defaults, vault: seedVault))
        defaults.set("https://ha.example.local:8123", forKey: "ha_server_url")
        defaults.set("legacy-home-42", forKey: MiCloudProvider.selectedHomeKey)

        mem.readResult = .unavailable
        let haFactoryCalls = RequestCounter()
        let miFactoryCalls = RequestCounter()
        let updateFetchCalls = RequestCounter()
        let lanDiscoverCalls = RequestCounter()
        let resumeHookCalls = RequestCounter()

        let store = HomeStore(
            credentialVault: CredentialVault(storage: mem.storage),
            miAccountsProviderFactory: { accounts in miFactoryCalls.increment(); return Self.stubMiFactory(accounts) },
            haProviderFactory: { _, _ in haFactoryCalls.increment(); return MockHomeProvider() },
            defaults: defaults
        )
        var driver = UpdateSystemDriver.live
        driver.fetchData = { _ in updateFetchCalls.increment(); throw URLError(.notConnectedToInternet) }
        store.updater = AppUpdater(currentVersion: "1.0.0", driver: driver)
        store.haLANDiscoverer = { _ in lanDiscoverCalls.increment(); return [] }
        let fixedNow = ContinuousClock.now
        store.resumeDebounceInterval = .zero
        store.resumeScheduler = DebouncedResumeScheduler(now: { fixedNow }, sleep: { _ in })
        store.onDebouncedResumeHook = { _ in resumeHookCalls.increment() }

        #expect(store.launchIdentityMode == .uncertainFallback && store.identityMigrationDiagnostic != nil)
        #expect(!store.shouldShowOnboarding && !store.showsFullOnboardingGuide)
        #expect(store.shouldSuppressBackgroundNetworkWork && !store.shouldAutoDiscoverHomeAssistantOnLAN)
        #expect(defaults.object(forKey: "has_completed_onboarding") == nil)
        #expect(defaults.string(forKey: MiCloudProvider.selectedHomeKey) == "legacy-home-42")
        #expect(haFactoryCalls.requests == 0 && miFactoryCalls.requests == 0)
        if case .blocked(_, let action) = store.panelHealth {
            #expect(action == .retryIdentityMigration)
        } else {
            Issue.record("expected .blocked(.retryIdentityMigration)")
        }

        store.rebuildLiveProvider()
        store.scheduleDebouncedResume(reason: .systemWake)
        await store.flushResumeSync()
        await store.checkForUpdatesIfNeeded()
        _ = await store.discoverHomeAssistantOnLAN(autoApplyIfDefault: true)
        #expect(haFactoryCalls.requests == 0 && miFactoryCalls.requests == 0 && resumeHookCalls.requests == 0)
        #expect(updateFetchCalls.requests == 0 && lanDiscoverCalls.requests == 0)
        #expect(!store.retryIdentityMigration() && defaults.string(forKey: MiCloudProvider.selectedHomeKey) == "legacy-home-42")

        store.completeMiLogin(sessionB)
        #expect(store.identityMigrationDiagnostic != nil && store.toastNotice?.isError == true && miFactoryCalls.requests == 0)

        mem.readResult = nil
        store.completeMiLogin(sessionB)
        #expect(store.identityMigrationDiagnostic == nil)
        let acctAId = MiAccount(session: sessionA).id
        let acctBId = MiAccount(session: sessionB).id
        #expect(store.isMiAccountEnabled(acctAId) && store.isMiAccountEnabled(acctBId))
        let expectedScoped = MiAccountScope.id("legacy-home-42", account: acctAId)
        #expect(store.selectedMiHomeId == expectedScoped && defaults.string(forKey: MiCloudProvider.selectedHomeKey) == expectedScoped)
        #expect(miFactoryCalls.requests >= 1)
        await store.shutdown()

        let corruptDefaults = InMemoryUserDefaults()
        let corrupt = Data("{not valid json".utf8)
        corruptDefaults.set(corrupt, forKey: ConnectionDisableStore.storageKey)
        let corruptStore = HomeStore(
            credentialVault: CredentialVault(storage: MemoryVaultStorage().storage),
            miAccountsProviderFactory: Self.stubMiFactory,
            haProviderFactory: Self.stubHAFactory,
            defaults: corruptDefaults
        )
        #expect(corruptStore.launchIdentityMode == .uncertainFallback && corruptStore.identityMigrationDiagnostic != nil)
        #expect(corruptDefaults.data(forKey: ConnectionDisableStore.storageKey) == corrupt)
    }

    @Test("Adding HA for dual-source verifies snapshot before commit, rolls back on failure/cancel, and shuts down probe on timeout/error/cancel")
    @MainActor
    func haOnboardingVerificationRollbackAndProbeTeardown() async throws {
        let defaults = InMemoryUserDefaults()
        let vault = CredentialVault(storage: MemoryVaultStorage().storage)
        let miSession = MiSession(userId: "77100", cUserId: "c", ssecurity: "s", serviceToken: "mi-tok", expiresAt: Date(timeIntervalSince1970: 4_000_000_000))
        #expect(MiSessionStore.save(miSession, defaults: defaults, vault: vault))
        #expect(KeychainHelper.saveToken("old-valid-token", defaults: defaults, vault: vault))
        defaults.set("https://old.example.local:8123", forKey: "ha_server_url")
        defaults.set(HomeBackend.xiaomiCloud.rawValue, forKey: "home_backend")

        let store = HomeStore(
            provider: MockHomeProvider(),
            credentialVault: vault,
            miAccountsProviderFactory: Self.stubMiFactory,
            haProviderFactory: Self.stubHAFactory,
            defaults: defaults
        )
        _ = store.setHAConnectionEnabled(false)

        let emptyURL = await store.connectHomeAssistantForOnboarding(serverURL: " ", token: "bad")
        if case .failed = emptyURL {} else { Issue.record("expected .failed") }
        #expect(KeychainHelper.loadToken(defaults: defaults, vault: vault) == "old-valid-token" && !store.isHAConnectionEnabled)

        store.haOnboardingVerifier = { _, _ in throw HomeProviderError.unauthorized }
        let failed = await store.connectHomeAssistantForOnboarding(serverURL: "https://new.example.local:8123", token: "bad-token")
        if case .failed(let reason, let impact, _) = failed {
            #expect(!reason.isEmpty && (impact.contains("双源未启用") || impact.contains("dual-source")))
        } else {
            Issue.record("expected .failed")
        }
        #expect(KeychainHelper.loadToken(defaults: defaults, vault: vault) == "old-valid-token" && store.serverURLString == "https://old.example.local:8123")

        let startedStream = AsyncStream<Void>.makeStream()
        store.haOnboardingVerifier = { _, _ in
            startedStream.continuation.yield()
            try await Task.sleep(for: .seconds(60))
        }
        let pending = Task { @MainActor in
            await store.connectHomeAssistantForOnboarding(serverURL: "https://pending.example.local:8123", token: "pending-token")
        }
        var iterator = startedStream.stream.makeAsyncIterator()
        _ = await iterator.next()
        store.cancelPendingHAOnboardingVerification()
        #expect(await pending.value == .cancelled)
        #expect(KeychainHelper.loadToken(defaults: defaults, vault: vault) == "old-valid-token" && !store.isHAConnectionEnabled)

        store.haOnboardingVerifier = { _, _ in }
        #expect(await store.connectHomeAssistantForOnboarding(serverURL: "https://verified.example.local:8123", token: "verified-token") == .connected)
        #expect(KeychainHelper.loadToken(defaults: defaults, vault: vault) == "verified-token" && store.isHAConnectionEnabled)

        do {
            let connectAttempts = RequestCounter()
            let probe = HAWebSocketProvider(baseURLString: "https://ha.example.local:8123", token: "tok")
            await probe.setTestSeams(
                connectOverride: { connectAttempts.increment(); return .failedBeforeAuth(URLError(.cannotConnectToHost)) },
                reconnectSleep: { _ in try await Task.sleep(for: .seconds(60)) }
            )
            await #expect(throws: HomeStore.HAOnboardingVerifyError.self) {
                try await HomeStore.verifyHomeAssistantSnapshot(
                    baseURLString: "https://ha.example.local:8123",
                    token: "tok",
                    probeFactory: { _, _ in probe },
                    timeoutSleep: { try await Task.sleep(for: .seconds(60)) }
                )
            }
            #expect(await probe.isShutDownForTesting && connectAttempts.requests == 1)
        }

        do {
            let connectAttempts = RequestCounter()
            let started = AsyncStream<Void>.makeStream()
            let probe = HAWebSocketProvider(baseURLString: "https://ha.example.local:8123", token: "tok")
            await probe.setTestSeams(
                connectOverride: {
                    connectAttempts.increment()
                    started.continuation.yield()
                    try await Task.sleep(for: .seconds(60))
                    return .failedBeforeAuth(URLError(.timedOut))
                },
                reconnectSleep: { _ in }
            )
            await #expect(throws: HomeStore.HAOnboardingVerifyError.timedOut) {
                try await HomeStore.verifyHomeAssistantSnapshot(
                    baseURLString: "https://ha.example.local:8123",
                    token: "tok",
                    probeFactory: { _, _ in probe },
                    timeoutSleep: {
                        for await _ in started.stream { break }
                    }
                )
            }
            #expect(await probe.isShutDownForTesting && connectAttempts.requests == 1)
        }
    }

    @Test("Upgrading from a 1.4.x capability_selection_v1 blob preserves disabled connections and accounts, ignores retired fields, and fails closed when corrupt")
    @MainActor
    func legacy14xCapabilitySelectionMigration() async throws {
        let defaults = InMemoryUserDefaults()
        let vault = CredentialVault(storage: MemoryVaultStorage().storage)
        let sessionA = MiSession(userId: "11101", cUserId: "c1", ssecurity: "s1", serviceToken: "t1", expiresAt: Date(timeIntervalSince1970: 4_000_000_000))
        let sessionB = MiSession(userId: "22202", cUserId: "c2", ssecurity: "s2", serviceToken: "t2", expiresAt: Date(timeIntervalSince1970: 4_000_000_000))
        #expect(MiSessionStore.upsert(sessionA, defaults: defaults, vault: vault))
        #expect(MiSessionStore.upsert(sessionB, defaults: defaults, vault: vault))
        #expect(KeychainHelper.saveToken("ha-tok", defaults: defaults, vault: vault))
        defaults.set("https://ha.example.local:8123", forKey: "ha_server_url")
        let acctAId = MiAccount(session: sessionA).id
        let acctBId = MiAccount(session: sessionB).id

        let legacy14x: [String: Any] = [
            "schemaVersion": 1,
            "revision": 4,
            "migrationComplete": true,
            "enabledConnections": ["xiaomi-cloud"],
            "disabledConnections": ["home-assistant"],
            "disabledConnectionScopes": [acctAId],
            "enabledFeatures": ["dashboard"],
            "enabledCategories": ["light"],
            "futureFlag": "ignored-in-1.5"
        ]
        defaults.set(try JSONSerialization.data(withJSONObject: legacy14x), forKey: ConnectionDisableStore.legacyStorageKey)

        let upgraded = HomeStore(provider: MockHomeProvider(), credentialVault: vault, defaults: defaults)
        #expect(upgraded.launchIdentityMode == .explicit && upgraded.hasCompletedOnboarding)
        #expect(!upgraded.isHAConnectionEnabled)
        #expect(!upgraded.isMiAccountEnabled(acctAId))
        #expect(upgraded.isMiAccountEnabled(acctBId))
        #expect(defaults.data(forKey: ConnectionDisableStore.storageKey) != nil)

        let relaunched = HomeStore(provider: MockHomeProvider(), credentialVault: vault, defaults: defaults)
        #expect(!relaunched.isHAConnectionEnabled && !relaunched.isMiAccountEnabled(acctAId) && relaunched.isMiAccountEnabled(acctBId))

        let refreshedA = MiSession(userId: "11101", cUserId: "c1", ssecurity: "s1-new", serviceToken: "t1-new", expiresAt: Date(timeIntervalSince1970: 4_100_000_000))
        relaunched.completeMiLogin(refreshedA)
        #expect(relaunched.isMiAccountEnabled(acctAId) && !relaunched.isHAConnectionEnabled)

        let corruptDefaults = InMemoryUserDefaults()
        corruptDefaults.set(Data("{broken-1.4x".utf8), forKey: ConnectionDisableStore.legacyStorageKey)
        let corruptStore = HomeStore(
            credentialVault: CredentialVault(storage: MemoryVaultStorage().storage),
            miAccountsProviderFactory: Self.stubMiFactory,
            haProviderFactory: Self.stubHAFactory,
            defaults: corruptDefaults
        )
        #expect(corruptStore.launchIdentityMode == .uncertainFallback)
        #expect(corruptStore.identityMigrationDiagnostic == "corrupt_capability_selection")
        #expect(corruptDefaults.object(forKey: ConnectionDisableStore.storageKey) == nil)
    }

    @Test("Corrupt or incomplete disabled_connections_v1 fails closed even with valid legacy; 1.4.0 legacy migrates only when new key is absent")
    @MainActor
    func corruptCurrentKeyNeverFallsBackToStaleLegacyAndRecoversWhenRepaired() async throws {
        let sessionA = MiSession(userId: "11101", cUserId: "c1", ssecurity: "s1", serviceToken: "t1", expiresAt: Date(timeIntervalSince1970: 4_000_000_000))
        let sessionB = MiSession(userId: "22202", cUserId: "c2", ssecurity: "s2", serviceToken: "t2", expiresAt: Date(timeIntervalSince1970: 4_000_000_000))
        let acctAId = MiAccount(session: sessionA).id, acctBId = MiAccount(session: sessionB).id
        let miEntityA = "miot:\(MiAccountScope.id("did-1", account: acctAId)):2:1"
        let miEntityB = "miot:\(MiAccountScope.id("did-2", account: acctBId)):2:1"
        // Legacy record where HA and both Mi accounts were still enabled before a 1.5.0 disable.
        let staleLegacyEnabled = try JSONSerialization.data(withJSONObject: [
            "schemaVersion": 1, "migrationComplete": true, "disabledConnections": [], "disabledConnectionScopes": []
        ])
        func seed(_ sessions: [MiSession]) -> (InMemoryUserDefaults, CredentialVault) {
            let defaults = InMemoryUserDefaults(), vault = CredentialVault(storage: MemoryVaultStorage().storage)
            for s in sessions { #expect(MiSessionStore.upsert(s, defaults: defaults, vault: vault)) }
            #expect(KeychainHelper.saveToken("ha-tok", defaults: defaults, vault: vault))
            defaults.set("https://ha.example.local:8123", forKey: "ha_server_url")
            return (defaults, vault)
        }

        // Defect A: corrupt/incomplete new key must fail closed and never fall back to stale legacy or overwrite the corrupt blob.
        for bad in [Data("{corrupt".utf8), Data("{\"schemaVersion\":1}".utf8), Data("{\"schemaVersion\":1,\"disabledConnections\":[]}".utf8)] {
            let (defaults, vault) = seed([sessionA, sessionB])
            defaults.set(staleLegacyEnabled, forKey: ConnectionDisableStore.legacyStorageKey)
            defaults.set(bad, forKey: ConnectionDisableStore.storageKey)
            let haCalls = RequestCounter(), miCalls = RequestCounter()
            let store = HomeStore(credentialVault: vault, miAccountsProviderFactory: { miCalls.increment(); return Self.stubMiFactory($0) }, haProviderFactory: { _, _ in haCalls.increment(); return MockHomeProvider() }, defaults: defaults)
            #expect(store.launchIdentityMode == .uncertainFallback && store.identityMigrationDiagnostic == "corrupt_disabled_connections")
            #expect(!store.isHAConnectionEnabled && !store.isMiAccountEnabled(acctAId) && !store.isMiAccountEnabled(acctBId))
            #expect(haCalls.requests == 0 && miCalls.requests == 0)
            #expect(store.haCommandWriteRejection(for: "light.hall") != nil && store.miotCommandWriteRejection(for: miEntityA) != nil && store.miotCommandWriteRejection(for: miEntityB) != nil)
            #expect(defaults.data(forKey: ConnectionDisableStore.storageKey) == bad && !store.retryIdentityMigration())
            await store.shutdown()
        }

        // Absent new key + 1.4.0 legacy (disabledConnectionScopes only, disabledConnections omitted) migrates cleanly; schemaVersion-only fails closed.
        do {
            let (defaults, vault) = seed([sessionA, sessionB])
            let legacyScopesOnly = try JSONSerialization.data(withJSONObject: [
                "schemaVersion": 1, "migrationComplete": true, "disabledConnectionScopes": [acctAId]
            ])
            defaults.set(legacyScopesOnly, forKey: ConnectionDisableStore.legacyStorageKey)
            let store = HomeStore(credentialVault: vault, miAccountsProviderFactory: Self.stubMiFactory, haProviderFactory: Self.stubHAFactory, defaults: defaults)
            #expect(store.launchIdentityMode == .explicit && !store.isMiAccountEnabled(acctAId) && store.isMiAccountEnabled(acctBId) && store.isHAConnectionEnabled)
            await store.shutdown()
        }

        for bad in [Data("{corrupt".utf8), Data("{\"schemaVersion\":1}".utf8)] {
            let (defaults, vault) = seed([sessionA])
            defaults.set(bad, forKey: ConnectionDisableStore.storageKey)
            let haCalls = RequestCounter(), miCalls = RequestCounter()
            let store = HomeStore(credentialVault: vault, miAccountsProviderFactory: { miCalls.increment(); return Self.stubMiFactory($0) }, haProviderFactory: { _, _ in haCalls.increment(); return MockHomeProvider() }, defaults: defaults)
            #expect(store.launchIdentityMode == .uncertainFallback && store.identityMigrationDiagnostic == "corrupt_disabled_connections")
            #expect(!store.isHAConnectionEnabled && !store.isMiAccountEnabled(acctAId) && haCalls.requests == 0 && miCalls.requests == 0)
            #expect(store.haCommandWriteRejection(for: "light.hall") != nil && store.miotCommandWriteRejection(for: miEntityA) != nil)
            #expect(defaults.data(forKey: ConnectionDisableStore.storageKey) == bad && !store.retryIdentityMigration())

            defaults.set(Data("{\"disabledConnectionScopes\":[],\"disabledConnections\":[],\"schemaVersion\":1}".utf8), forKey: ConnectionDisableStore.storageKey)
            #expect(store.retryIdentityMigration() && !store.isIdentityUncertain && store.isHAConnectionEnabled && store.isMiAccountEnabled(acctAId))
            #expect(store.haCommandWriteRejection(for: "light.hall") == nil && store.miotCommandWriteRejection(for: miEntityA) == nil && miCalls.requests >= 1)
            await store.shutdown()
        }

        let fresh = HomeStore(credentialVault: CredentialVault(storage: MemoryVaultStorage().storage), miAccountsProviderFactory: Self.stubMiFactory, haProviderFactory: Self.stubHAFactory, defaults: InMemoryUserDefaults())
        #expect(fresh.launchIdentityMode == .freshInstall && !fresh.isIdentityUncertain && fresh.isHAConnectionEnabled && fresh.isMiAccountEnabled(acctAId))
        await fresh.shutdown()
    }
}
