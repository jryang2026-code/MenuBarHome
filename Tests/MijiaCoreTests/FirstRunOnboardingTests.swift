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

        let relaunched = HomeStore(
            credentialVault: vault,
            miAccountsProviderFactory: Self.stubMiFactory,
            haProviderFactory: Self.stubHAFactory,
            defaults: defaults
        )
        #expect(relaunched.showsFullOnboardingGuide && relaunched.shouldSuppressBackgroundNetworkWork)
        relaunched.finishOnboardingGuide()
        #expect(relaunched.hasCompletedOnboarding && !relaunched.showsFullOnboardingGuide)
        relaunched.reopenOnboarding(at: .connectMi)
        #expect(relaunched.showsFullOnboardingGuide && relaunched.onboardingRoute == .connectMi)
        relaunched.finishOnboardingGuide()
        #expect(!relaunched.showsFullOnboardingGuide && relaunched.onboardingRoute == .choosePlatform)

        store.switchBackend(.demo)
        #expect(store.homeBackend == .demo)
        #expect(!store.leaveDemo() && store.showsFullOnboardingGuide && store.homeBackend == .demo)
        store.finishOnboardingGuide()
        #expect(!store.showsFullOnboardingGuide && store.homeBackend == .demo)

        let haDefaults = InMemoryUserDefaults()
        let haVault = CredentialVault(storage: MemoryVaultStorage().storage)
        #expect(KeychainHelper.saveToken("ha-tok", defaults: haDefaults, vault: haVault))
        haDefaults.set(HomeBackend.homeAssistant.rawValue, forKey: "home_backend")
        let haStore = HomeStore(provider: MockHomeProvider(), credentialVault: haVault, defaults: haDefaults)
        haStore.hasHASource = true
        haStore.switchBackend(.demo)
        #expect(haStore.leaveDemo() && haStore.homeBackend == .homeAssistant)
    }

    @Test("Leaving demo without real sources keeps demo on cancel and switches to real backend on connect")
    @MainActor
    func leaveDemoKeepsDemoUntilRealSourceConnects() async throws {
        let defaults = InMemoryUserDefaults()
        let vault = CredentialVault(storage: MemoryVaultStorage().storage)
        let store = HomeStore(
            credentialVault: vault,
            miAccountsProviderFactory: Self.stubMiFactory,
            haProviderFactory: Self.stubHAFactory,
            defaults: defaults
        )
        store.haOnboardingVerifier = { _, _ in }

        store.switchBackend(.demo)
        #expect(store.homeBackend == .demo)

        // Clicking "connect real home" opens onboarding while keeping demo intact.
        #expect(!store.leaveDemo())
        #expect(store.homeBackend == .demo)
        #expect(store.showsFullOnboardingGuide)

        // Cancelling / skipping onboarding returns to the demo panel.
        store.finishOnboardingGuide()
        #expect(!store.showsFullOnboardingGuide)
        #expect(store.homeBackend == .demo)

        // Opening onboarding again and actually connecting HA leaves demo.
        #expect(!store.leaveDemo())
        let outcome = await store.connectHomeAssistantForOnboarding(
            serverURL: "http://192.168.1.50:8123",
            token: "valid-ha-token"
        )
        #expect(outcome == .connected)
        #expect(store.homeBackend == .homeAssistant)
        #expect(store.hasHASource)
    }

    @Test("Onboarding HA URL draft and route stay in memory across panel reload and surface in-place recovery for local network and public HTTP")
    @MainActor
    func onboardingDraftPersistenceAndRecoveryActions() async throws {
        let defaults = InMemoryUserDefaults()
        let vault = CredentialVault(storage: MemoryVaultStorage().storage)
        let store = HomeStore(
            credentialVault: vault,
            miAccountsProviderFactory: Self.stubMiFactory,
            haProviderFactory: Self.stubHAFactory,
            defaults: defaults
        )

        // Route and URL draft survive in HomeStore memory without writing credentials or drafts to UserDefaults.
        store.onboardingRoute = .connectHA
        store.onboardingHAURLDraft = "http://192.0.2.10:8123"
        #expect(defaults.object(forKey: "ha_server_url") == nil)
        #expect(store.onboardingRoute == .connectHA)
        #expect(store.onboardingHAURLDraft == "http://192.0.2.10:8123")

        // Public plaintext HTTP is still refused by HAPlaintextConsent and surfaces an HTTPS suggestion recovery.
        let plaintextOutcome = await store.connectHomeAssistantForOnboarding(
            serverURL: "http://ha.example.com:8123",
            token: "secret-token"
        )
        if case .failed(_, _, _, let recovery) = plaintextOutcome {
            #expect(recovery == .plaintextHTTP(httpsSuggestion: "https://ha.example.com:8123"))
        } else {
            Issue.record("expected .failed with .plaintextHTTP recovery")
        }
        #expect(KeychainHelper.loadToken(defaults: defaults, vault: vault).isEmpty)

        // Local network permission denial surfaces the openLocalNetworkSettings recovery action.
        store.haOnboardingVerifier = { _, _ in
            throw HomeStore.HAOnboardingVerifyError.localNetworkPermissionDenied
        }
        let localNetOutcome = await store.connectHomeAssistantForOnboarding(
            serverURL: "http://192.168.1.50:8123",
            token: "secret-token"
        )
        if case .failed(_, _, _, let recovery) = localNetOutcome {
            #expect(recovery == .openLocalNetworkSettings)
        } else {
            Issue.record("expected .failed with .openLocalNetworkSettings recovery")
        }
        #expect(KeychainHelper.loadToken(defaults: defaults, vault: vault).isEmpty)

        // Finishing onboarding clears both route and in-memory URL draft.
        store.finishOnboardingGuide()
        #expect(store.onboardingRoute == .choosePlatform)
        #expect(store.onboardingHAURLDraft == nil)

        // Explicit onboarding discovery works while leaving demo mode, while passive/default discovery stays off.
        let discoveredInstance = HADiscoveredInstance(
            baseURL: "http://192.0.2.25:8123",
            locationName: "Home",
            version: "2026.1",
            uuid: "demo-discovery-uuid",
            source: "bonjour"
        )
        store.haLANDiscoverer = { _ in [discoveredInstance] }
        store.switchBackend(.demo)
        #expect(await store.discoverHomeAssistantOnLAN().isEmpty)
        #expect(await store.discoverHomeAssistantOnLAN(autoApplyIfDefault: true, allowInDemo: true).isEmpty)
        let manualInDemo = await store.discoverHomeAssistantOnLAN(autoApplyIfDefault: false, allowInDemo: true)
        #expect(manualInDemo == [discoveredInstance])
        #expect(store.homeBackend == .demo)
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
        if case .failed(let reason, let impact, _, _) = failed {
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
        #expect(store.onboardingHAURLDraft == nil)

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

    private final class WriteBlockingDefaults: UserDefaults, @unchecked Sendable {
        private let lock = NSLock()
        private var values: [String: Any] = [:]
        var blockedKeys: Set<String> = []
        var mismatchOnceKeys: Set<String> = []

        func seed(_ value: Any?, forKey key: String) {
            lock.withLock {
                if let value { values[key] = value } else { _ = values.removeValue(forKey: key) }
            }
        }

        override func object(forKey defaultName: String) -> Any? {
            lock.withLock { values[defaultName] }
        }

        override func set(_ value: Any?, forKey defaultName: String) {
            lock.withLock {
                guard !blockedKeys.contains(defaultName) else { return }
                if mismatchOnceKeys.remove(defaultName) != nil {
                    values[defaultName] = Data("garbled-write".utf8)
                    return
                }
                if let value { values[defaultName] = value } else { _ = values.removeValue(forKey: defaultName) }
            }
        }

        override func removeObject(forKey defaultName: String) {
            lock.withLock {
                guard !blockedKeys.contains(defaultName) else { return }
                _ = values.removeValue(forKey: defaultName)
            }
        }
    }

    @Test("macOS #619: corrupt disabled-connections recovers only via explicit single-connection enable, backs up raw value, handles 1.4.x legacy key, and never revives pending removals")
    @MainActor
    func corruptDisabledConnectionsSingleConnectionRecovery() async throws {
        let sessionA = MiSession(userId: "11101", cUserId: "c1", ssecurity: "s1", serviceToken: "t1", expiresAt: Date(timeIntervalSince1970: 4_000_000_000))
        let sessionB = MiSession(userId: "22202", cUserId: "c2", ssecurity: "s2", serviceToken: "t2", expiresAt: Date(timeIntervalSince1970: 4_000_000_000))
        let sessionP = MiSession(userId: "33303", cUserId: "c3", ssecurity: "s3", serviceToken: "t3", expiresAt: Date(timeIntervalSince1970: 4_000_000_000))
        let acctAId = MiAccount(session: sessionA).id, acctBId = MiAccount(session: sessionB).id, acctPId = MiAccount(session: sessionP).id

        func seed(_ sessions: [MiSession]) -> (InMemoryUserDefaults, CredentialVault, MemoryVaultStorage) {
            let defaults = InMemoryUserDefaults(), mem = MemoryVaultStorage(), vault = CredentialVault(storage: mem.storage)
            for s in sessions { #expect(MiSessionStore.upsert(s, defaults: defaults, vault: vault)) }
            #expect(KeychainHelper.saveToken("ha-tok", defaults: defaults, vault: vault))
            defaults.set("https://ha.example.local:8123", forKey: "ha_server_url")
            return (defaults, vault, mem)
        }

        // 1. Corrupt disabled_connections_v1: non-recovery writes refuse; enabling A recovers only A and backs up raw.
        do {
            let (defaults, vault, _) = seed([sessionA, sessionB])
            let corrupt1 = Data("{corrupt-v1".utf8)
            defaults.set(corrupt1, forKey: ConnectionDisableStore.storageKey)
            let miCalls = RequestCounter(), haCalls = RequestCounter()
            var startedMiIds: [String] = []
            let store = HomeStore(
                credentialVault: vault,
                miAccountsProviderFactory: { accts in miCalls.increment(); startedMiIds = accts.map(\.id); return Self.stubMiFactory(accts) },
                haProviderFactory: { _, _ in haCalls.increment(); return MockHomeProvider() },
                defaults: defaults
            )
            #expect(store.launchIdentityMode == .uncertainFallback && store.isCorruptDisabledConnectionsDiagnostic)
            #expect(!store.isMiAccountEnabled(acctAId) && !store.isMiAccountEnabled(acctBId) && !store.isHAConnectionEnabled)
            #expect(miCalls.requests == 0 && haCalls.requests == 0)

            // Disable, removal, retry, save, register, and relaunch auto-migration must all stay fail-closed.
            #expect(!store.setMiAccountEnabled(false, id: acctAId))
            #expect(!store.setHAConnectionEnabled(false))
            #expect(await store.removeMiAccount(id: acctAId) == .blockedByUncertainIdentity)
            #expect(await store.removeHomeAssistantConnection() == .blockedByUncertainIdentity)
            #expect(!store.retryIdentityMigration())
            #expect(!ConnectionDisableStore.save(disabledConnections: [], disabledScopes: [], defaults: defaults))
            store.registerNewlyConfiguredScope(acctAId, connection: .xiaomiCloud)
            #expect(defaults.data(forKey: ConnectionDisableStore.storageKey) == corrupt1)
            #expect(defaults.object(forKey: "\(ConnectionDisableStore.storageKey).unreadable") == nil)

            let relaunchedCorrupt = HomeStore(credentialVault: vault, miAccountsProviderFactory: Self.stubMiFactory, haProviderFactory: Self.stubHAFactory, defaults: defaults)
            #expect(relaunchedCorrupt.launchIdentityMode == .uncertainFallback && defaults.data(forKey: ConnectionDisableStore.storageKey) == corrupt1)
            await relaunchedCorrupt.shutdown()

            // Explicit Settings enable of A: only A enabled, B + HA disabled, corrupt raw backed up.
            #expect(store.setMiAccountEnabled(true, id: acctAId))
            #expect(defaults.data(forKey: "\(ConnectionDisableStore.storageKey).unreadable") == corrupt1)
            #expect(store.launchIdentityMode == .explicit && store.identityMigrationDiagnostic == nil && !store.isCorruptDisabledConnectionsDiagnostic)
            #expect(store.isMiAccountEnabled(acctAId) && !store.isMiAccountEnabled(acctBId) && !store.isHAConnectionEnabled)
            #expect(miCalls.requests >= 1 && startedMiIds == [acctAId] && haCalls.requests == 0)

            let relaunchedAfterA = HomeStore(credentialVault: vault, miAccountsProviderFactory: Self.stubMiFactory, haProviderFactory: Self.stubHAFactory, defaults: defaults)
            #expect(relaunchedAfterA.launchIdentityMode == .explicit && relaunchedAfterA.identityMigrationDiagnostic == nil)
            #expect(relaunchedAfterA.isMiAccountEnabled(acctAId) && !relaunchedAfterA.isMiAccountEnabled(acctBId) && !relaunchedAfterA.isHAConnectionEnabled)
            await relaunchedAfterA.shutdown()
            await store.shutdown()

            // 2. Second corruption + enabling HA: only HA enabled, all Mi disabled, backup increments to .unreadable.1.
            let corrupt2 = Data("{corrupt-ha".utf8)
            defaults.set(corrupt2, forKey: ConnectionDisableStore.storageKey)
            let miCalls2 = RequestCounter(), haCalls2 = RequestCounter()
            let store2 = HomeStore(
                credentialVault: vault,
                miAccountsProviderFactory: { accts in miCalls2.increment(); return Self.stubMiFactory(accts) },
                haProviderFactory: { _, _ in haCalls2.increment(); return MockHomeProvider() },
                defaults: defaults
            )
            #expect(store2.setHAConnectionEnabled(true))
            #expect(defaults.data(forKey: "\(ConnectionDisableStore.storageKey).unreadable") == corrupt1)
            #expect(defaults.data(forKey: "\(ConnectionDisableStore.storageKey).unreadable.1") == corrupt2)
            #expect(store2.launchIdentityMode == .explicit && store2.identityMigrationDiagnostic == nil)
            #expect(store2.isHAConnectionEnabled && !store2.isMiAccountEnabled(acctAId) && !store2.isMiAccountEnabled(acctBId))
            #expect(haCalls2.requests >= 1 && miCalls2.requests == 0)

            let relaunchedAfterHA = HomeStore(credentialVault: vault, miAccountsProviderFactory: Self.stubMiFactory, haProviderFactory: Self.stubHAFactory, defaults: defaults)
            #expect(relaunchedAfterHA.launchIdentityMode == .explicit && relaunchedAfterHA.isHAConnectionEnabled && !relaunchedAfterHA.isMiAccountEnabled(acctAId) && !relaunchedAfterHA.isMiAccountEnabled(acctBId))
            await relaunchedAfterHA.shutdown()
            await store2.shutdown()
        }

        // 3. Corrupt 1.4.x legacy key (capability_selection_v1): writes new key, backs up legacy key, never re-reads corrupt legacy on relaunch.
        do {
            let (defaults, vault, _) = seed([sessionA, sessionB])
            let corruptLegacy = Data("{broken-1.4x".utf8)
            defaults.set(corruptLegacy, forKey: ConnectionDisableStore.legacyStorageKey)
            let store = HomeStore(credentialVault: vault, miAccountsProviderFactory: Self.stubMiFactory, haProviderFactory: Self.stubHAFactory, defaults: defaults)
            #expect(store.launchIdentityMode == .uncertainFallback && store.identityMigrationDiagnostic == "corrupt_capability_selection")
            #expect(store.setMiAccountEnabled(true, id: acctAId))
            #expect(defaults.data(forKey: "\(ConnectionDisableStore.legacyStorageKey).unreadable") == corruptLegacy)
            #expect(defaults.object(forKey: ConnectionDisableStore.legacyStorageKey) == nil)
            #expect(defaults.data(forKey: ConnectionDisableStore.storageKey) != nil)
            #expect(store.launchIdentityMode == .explicit && store.isMiAccountEnabled(acctAId) && !store.isMiAccountEnabled(acctBId) && !store.isHAConnectionEnabled)

            let relaunched = HomeStore(credentialVault: vault, miAccountsProviderFactory: Self.stubMiFactory, haProviderFactory: Self.stubHAFactory, defaults: defaults)
            #expect(relaunched.launchIdentityMode == .explicit && relaunched.identityMigrationDiagnostic == nil)
            #expect(relaunched.isMiAccountEnabled(acctAId) && !relaunched.isMiAccountEnabled(acctBId) && !relaunched.isHAConnectionEnabled)
            await relaunched.shutdown()
            await store.shutdown()
        }

        // 4. Pending removal account is never revived and cannot be enabled to trigger recovery.
        do {
            let (defaults, vault, _) = seed([sessionA, sessionB, sessionP])
            let removal = ConnectionRemovalStore.beginRemoval(
                kind: .mi, scope: ConnectionRemovalStore.miScope(accountId: acctPId), accountId: acctPId, defaults: defaults
            )
            #expect(removal != nil)
            let corrupt = Data("{corrupt-pending".utf8)
            defaults.set(corrupt, forKey: ConnectionDisableStore.storageKey)
            let store = HomeStore(credentialVault: vault, miAccountsProviderFactory: Self.stubMiFactory, haProviderFactory: Self.stubHAFactory, defaults: defaults)
            #expect(!store.miAccounts.contains { $0.id == acctPId })
            #expect(!store.setMiAccountEnabled(true, id: acctPId))
            #expect(defaults.data(forKey: ConnectionDisableStore.storageKey) == corrupt)

            #expect(store.setMiAccountEnabled(true, id: acctAId))
            #expect(store.isMiAccountEnabled(acctAId) && !store.isMiAccountEnabled(acctBId) && !store.isMiAccountEnabled(acctPId) && !store.isHAConnectionEnabled)
            #expect(!store.miAccounts.contains { $0.id == acctPId } && store.isMiAccountPendingRemoval(acctPId))

            let relaunched = HomeStore(credentialVault: vault, miAccountsProviderFactory: Self.stubMiFactory, haProviderFactory: Self.stubHAFactory, defaults: defaults)
            #expect(!relaunched.miAccounts.contains { $0.id == acctPId } && !relaunched.isMiAccountEnabled(acctPId) && relaunched.isMiAccountEnabled(acctAId))
            await relaunched.shutdown()
            await store.shutdown()
        }
    }

    @Test("macOS #619: corrupt recovery refuses unreadable/partial credentials, corrupt removal record, and defaults write/backup failures without touching raw value")
    @MainActor
    func corruptDisabledConnectionsRefusesIncompleteCredentialsAndWriteFailures() async throws {
        let sessionA = MiSession(userId: "11101", cUserId: "c1", ssecurity: "s1", serviceToken: "t1", expiresAt: Date(timeIntervalSince1970: 4_000_000_000))
        let sessionB = MiSession(userId: "22202", cUserId: "c2", ssecurity: "s2", serviceToken: "t2", expiresAt: Date(timeIntervalSince1970: 4_000_000_000))
        let acctAId = MiAccount(session: sessionA).id
        let corrupt = Data("{corrupt-guard".utf8)

        // 1. Vault becomes unavailable -> refuses both Mi and HA recovery, raw untouched.
        do {
            let defaults = InMemoryUserDefaults(), mem = MemoryVaultStorage(), vault = CredentialVault(storage: mem.storage)
            #expect(MiSessionStore.upsert(sessionA, defaults: defaults, vault: vault))
            #expect(MiSessionStore.upsert(sessionB, defaults: defaults, vault: vault))
            #expect(KeychainHelper.saveToken("ha-tok", defaults: defaults, vault: vault))
            defaults.set("https://ha.example.local:8123", forKey: "ha_server_url")
            defaults.set(corrupt, forKey: ConnectionDisableStore.storageKey)
            let store = HomeStore(credentialVault: vault, miAccountsProviderFactory: Self.stubMiFactory, haProviderFactory: Self.stubHAFactory, defaults: defaults)
            mem.readResult = .unavailable
            #expect(!store.setMiAccountEnabled(true, id: acctAId))
            #expect(!store.setHAConnectionEnabled(true))
            #expect(defaults.data(forKey: ConnectionDisableStore.storageKey) == corrupt)
            #expect(defaults.object(forKey: "\(ConnectionDisableStore.storageKey).unreadable") == nil)
            #expect(store.identityMigrationDiagnostic == "corrupt_disabled_connections")
            await store.shutdown()
        }

        // 2. Partial legacy Keychain (Mi readable, HA unreadable) -> refuses recovery.
        do {
            let defaults = InMemoryUserDefaults()
            let miBlob = try #require(MiSessionStore.encodeAccounts([MiAccount(session: sessionA)]))
            let legacy = MemoryLegacyItems([MiSessionStore.keychainAccount: miBlob, KeychainHelper.tokenAccount: Data("ha-tok".utf8)], unreadable: [KeychainHelper.tokenAccount])
            let vault = CredentialVault(storage: MemoryVaultStorage().storage, legacy: legacy.legacy)
            defaults.set("https://ha.example.local:8123", forKey: "ha_server_url")
            defaults.set(corrupt, forKey: ConnectionDisableStore.storageKey)
            let store = HomeStore(credentialVault: vault, miAccountsProviderFactory: Self.stubMiFactory, haProviderFactory: Self.stubHAFactory, defaults: defaults)
            #expect(!store.setMiAccountEnabled(true, id: acctAId))
            #expect(defaults.data(forKey: ConnectionDisableStore.storageKey) == corrupt)
            #expect(defaults.object(forKey: "\(ConnectionDisableStore.storageKey).unreadable") == nil)
            await store.shutdown()
        }

        // 3. Corrupt Mi slot JSON (HA readable) and non-UTF8 HA token (Mi readable) -> refuse recovery.
        do {
            let defaults = InMemoryUserDefaults()
            let badMiVault = CredentialVault(storage: MemoryVaultStorage(blob: CredentialVault.encode([
                MiSessionStore.keychainAccount: Data("{bad-mi".utf8),
                KeychainHelper.tokenAccount: Data("ha-tok".utf8),
            ])).storage)
            defaults.set("https://ha.example.local:8123", forKey: "ha_server_url")
            defaults.set(corrupt, forKey: ConnectionDisableStore.storageKey)
            let store = HomeStore(credentialVault: badMiVault, miAccountsProviderFactory: Self.stubMiFactory, haProviderFactory: Self.stubHAFactory, defaults: defaults)
            #expect(!store.setHAConnectionEnabled(true))
            #expect(defaults.data(forKey: ConnectionDisableStore.storageKey) == corrupt)
            await store.shutdown()

            let defaults2 = InMemoryUserDefaults()
            let miBlob = try #require(MiSessionStore.encodeAccounts([MiAccount(session: sessionA)]))
            let badHAVault = CredentialVault(storage: MemoryVaultStorage(blob: CredentialVault.encode([
                MiSessionStore.keychainAccount: miBlob,
                KeychainHelper.tokenAccount: Data([0xFF, 0xFE]),
            ])).storage)
            defaults2.set(corrupt, forKey: ConnectionDisableStore.storageKey)
            let store2 = HomeStore(credentialVault: badHAVault, miAccountsProviderFactory: Self.stubMiFactory, haProviderFactory: Self.stubHAFactory, defaults: defaults2)
            #expect(!store2.setMiAccountEnabled(true, id: acctAId))
            #expect(defaults2.data(forKey: ConnectionDisableStore.storageKey) == corrupt)
            await store2.shutdown()
        }

        // 4. Corrupt connection_removal_v1 alongside corrupt disabled_connections_v1 -> refuses recovery.
        do {
            let defaults = InMemoryUserDefaults(), vault = CredentialVault(storage: MemoryVaultStorage().storage)
            #expect(MiSessionStore.upsert(sessionA, defaults: defaults, vault: vault))
            #expect(KeychainHelper.saveToken("ha-tok", defaults: defaults, vault: vault))
            defaults.set("https://ha.example.local:8123", forKey: "ha_server_url")
            defaults.set(Data("{bad-removal".utf8), forKey: ConnectionRemovalStore.storageKey)
            defaults.set(corrupt, forKey: ConnectionDisableStore.storageKey)
            let store = HomeStore(credentialVault: vault, miAccountsProviderFactory: Self.stubMiFactory, haProviderFactory: Self.stubHAFactory, defaults: defaults)
            #expect(!store.setMiAccountEnabled(true, id: acctAId) && !store.setHAConnectionEnabled(true))
            #expect(defaults.data(forKey: ConnectionDisableStore.storageKey) == corrupt)
            #expect(defaults.object(forKey: "\(ConnectionDisableStore.storageKey).unreadable") == nil)
            await store.shutdown()
        }

        // 5. Corrupt/non-String ha_server_url refuses HA corrupt recovery without falling back to default URL.
        for badURL in [Data("not-a-string".utf8) as Any, 12345 as Any, "ftp://bad.local" as Any, "   " as Any] {
            let defaults = InMemoryUserDefaults(), vault = CredentialVault(storage: MemoryVaultStorage().storage)
            #expect(MiSessionStore.upsert(sessionA, defaults: defaults, vault: vault))
            #expect(KeychainHelper.saveToken("ha-tok", defaults: defaults, vault: vault))
            defaults.set(badURL, forKey: "ha_server_url")
            defaults.set(corrupt, forKey: ConnectionDisableStore.storageKey)
            let store = HomeStore(credentialVault: vault, miAccountsProviderFactory: Self.stubMiFactory, haProviderFactory: Self.stubHAFactory, defaults: defaults)
            #expect(!store.setHAConnectionEnabled(true))
            #expect(defaults.data(forKey: ConnectionDisableStore.storageKey) == corrupt)
            #expect(defaults.object(forKey: "\(ConnectionDisableStore.storageKey).unreadable") == nil)
            await store.shutdown()
        }

        // 6. Write failures (backup blocked, storageKey blocked/mismatched, bounded backup slots full) restore raw value and keep backups.
        do {
            let defaults = WriteBlockingDefaults(), vault = CredentialVault(storage: MemoryVaultStorage().storage)
            #expect(MiSessionStore.upsert(sessionA, defaults: defaults, vault: vault))
            defaults.seed(corrupt, forKey: ConnectionDisableStore.storageKey)
            let store = HomeStore(credentialVault: vault, miAccountsProviderFactory: Self.stubMiFactory, haProviderFactory: Self.stubHAFactory, defaults: defaults)

            defaults.blockedKeys = ["\(ConnectionDisableStore.storageKey).unreadable"]
            #expect(!store.setMiAccountEnabled(true, id: acctAId))
            #expect(defaults.data(forKey: ConnectionDisableStore.storageKey) == corrupt)

            defaults.blockedKeys = [ConnectionDisableStore.storageKey]
            #expect(!store.setMiAccountEnabled(true, id: acctAId))
            #expect(defaults.data(forKey: ConnectionDisableStore.storageKey) == corrupt)
            #expect(defaults.data(forKey: "\(ConnectionDisableStore.storageKey).unreadable") == corrupt)

            // Mismatched write on current key restores original corrupt value and keeps the backup key.
            defaults.blockedKeys = []
            defaults.mismatchOnceKeys = [ConnectionDisableStore.storageKey]
            #expect(!store.setMiAccountEnabled(true, id: acctAId))
            #expect(defaults.data(forKey: ConnectionDisableStore.storageKey) == corrupt)
            #expect(defaults.data(forKey: "\(ConnectionDisableStore.storageKey).unreadable.1") == corrupt)

            // Mismatched write on 1.4.x legacy key removes the newly written storageKey and keeps backup + legacy key.
            let legacyDefaults = WriteBlockingDefaults()
            let corruptLegacy = Data("{corrupt-legacy".utf8)
            legacyDefaults.seed(corruptLegacy, forKey: ConnectionDisableStore.legacyStorageKey)
            legacyDefaults.mismatchOnceKeys = [ConnectionDisableStore.storageKey]
            let legacyRes = ConnectionDisableStore.update(
                defaults: legacyDefaults, recoverFromCorrupt: ([], [acctAId])
            ) { _, scopes in _ = scopes.remove(acctAId) }
            #expect(!legacyRes.succeeded)
            #expect(legacyDefaults.object(forKey: ConnectionDisableStore.storageKey) == nil)
            #expect(legacyDefaults.data(forKey: ConnectionDisableStore.legacyStorageKey) == corruptLegacy)
            #expect(legacyDefaults.data(forKey: "\(ConnectionDisableStore.legacyStorageKey).unreadable") == corruptLegacy)

            for i in 0..<ConnectionDisableStore.maxUnreadableBackups {
                let key = i == 0 ? "\(ConnectionDisableStore.storageKey).unreadable" : "\(ConnectionDisableStore.storageKey).unreadable.\(i)"
                defaults.seed(Data("old-\(i)".utf8), forKey: key)
            }
            #expect(!store.setMiAccountEnabled(true, id: acctAId))
            #expect(defaults.data(forKey: ConnectionDisableStore.storageKey) == corrupt)
            await store.shutdown()
        }
    }
}
