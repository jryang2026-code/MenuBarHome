import Foundation
import KeychainTestSupport
import PreferencesTestSupport
import Testing
@testable import MijiaCore

/// 审计 #7 / #9 / #10：保存失败必须回到 UI、跨区扫码按登录响应里的真实地区落库、开发用
/// `HA_ACCESS_TOKEN` 不得盖过用户保存的凭据或退出登录状态。
struct CredentialSaveResultTests {
    private func memoryVault(_ storage: MemoryVaultStorage = MemoryVaultStorage()) -> CredentialVault {
        CredentialVault(storage: storage.storage)
    }

    /// One instance for the Keychain helper and for the store a test opens on the same domain: a
    /// second `UserDefaults(suiteName:)` reads through cfprefsd and can serve a stale cache (#309).
    private func makeDefaults() -> InMemoryUserDefaults {
        InMemoryUserDefaults()
    }

    @Test("AssistantConfig.save reports a refused Keychain write and leaves the saved endpoint alone")
    func assistantConfigSaveReportsFailure() throws {
        let storage = MemoryVaultStorage()
        let vault = memoryVault(storage)
        let defaults = makeDefaults()

        let saved = AssistantConfig(
            baseURL: "https://openrouter.ai/api/v1",
            model: "~typesafe/jev-latest",
            apiKey: "sk-saved"
        )
        #expect(saved.save(to: defaults, vault: vault))
        let baseline = AssistantConfig.load(from: defaults, vault: vault)

        storage.writeSucceeds = false
        let replacement = AssistantConfig(
            baseURL: "https://api.deepseek.com/v1",
            model: "deepseek-chat",
            apiKey: "sk-replacement"
        )
        #expect(replacement.save(to: defaults, vault: vault) == false)
        let reloaded = AssistantConfig.load(from: defaults, vault: vault)
        #expect(reloaded.baseURL == baseline.baseURL, "a refused key write must not move the endpoint")
        #expect(reloaded.apiKey == "sk-saved", "the previous key stays active")
    }

    @Test("HomeStore.assistantConfigSave reports the refused write to the caller")
    @MainActor
    func storeAssistantSaveReportsFailure() throws {
        let storage = MemoryVaultStorage()
        let vault = memoryVault(storage)
        let defaults = makeDefaults()
        defaults.set(true, forKey: "has_completed_onboarding")

        let store = HomeStore(
            provider: MockHomeProvider(snapshot: SynthesizedHome(devices: [])),
            credentialVault: vault,
            defaults: defaults
        )
        storage.writeSucceeds = false
        let config = AssistantConfig(baseURL: "https://openrouter.ai/api/v1", model: "m", apiKey: "sk-x")
        #expect(store.saveAssistantConfig(config) == false)
        #expect(store.assistantConfig.apiKey.isEmpty)
    }

    @Test("OpenRouter/Jev save never partially commits when one of the two Keychain slots fails")
    func openRouterSaveIsTransactionalOnPartialFailure() throws {
        let storage = MemoryVaultStorage()
        let vault = memoryVault(storage)
        let defaults = makeDefaults()

        let initial = AssistantConfig(
            baseURL: "https://openrouter.ai/api/v1",
            model: "~typesafe/jev-latest",
            apiKey: "sk-initial"
        )
        #expect(initial.save(to: defaults, vault: vault))
        let providerAccount = KeychainHelper.assistantProviderAPIKeyAccount(for: .openRouterJev)
        let legacyAccount = KeychainHelper.assistantAPIKeyAccount
        #expect(KeychainHelper.loadSecret(account: providerAccount, defaults: defaults, vault: vault) == "sk-initial")
        #expect(KeychainHelper.loadSecret(account: legacyAccount, defaults: defaults, vault: vault) == "sk-initial")

        // Case 1: first write succeeds, second write fails.
        // If saveSecret writes both slots atomically in a single vault persist, it succeeds in 1 write and both slots hold sk-unsaved.
        // If saveSecret writes two slots sequentially, the second write fails and it must roll back the first slot to sk-initial.
        storage.writeSucceedsSequence = [true, false]
        storage.writeSucceeds = true

        let attempted = AssistantConfig(
            baseURL: "https://openrouter.ai/api/v1",
            model: "~typesafe/jev-latest",
            apiKey: "sk-unsaved"
        )
        let writesBefore = storage.writes
        let saved = attempted.save(to: defaults, vault: vault)

        if saved {
            #expect(storage.writes - writesBefore == 1, "single-write atomic commit must update both slots in one vault write")
            #expect(KeychainHelper.loadSecret(account: providerAccount, defaults: defaults, vault: vault) == "sk-unsaved")
            #expect(KeychainHelper.loadSecret(account: legacyAccount, defaults: defaults, vault: vault) == "sk-unsaved")

            // Also verify that when that single write is refused (comparing against the queued false), neither slot changes.
            let refused = AssistantConfig(
                baseURL: "https://openrouter.ai/api/v1",
                model: "~typesafe/jev-latest",
                apiKey: "sk-refused"
            )
            #expect(refused.save(to: defaults, vault: vault) == false)
            #expect(
                AssistantConfig.userStoredAPIKey(
                    forBaseURL: "https://openrouter.ai/api/v1",
                    defaults: defaults,
                    vault: vault
                ) == "sk-unsaved"
            )
            #expect(KeychainHelper.loadSecret(account: providerAccount, defaults: defaults, vault: vault) == "sk-unsaved")
            #expect(KeychainHelper.loadSecret(account: legacyAccount, defaults: defaults, vault: vault) == "sk-unsaved")
        } else {
            #expect(
                AssistantConfig.userStoredAPIKey(
                    forBaseURL: "https://openrouter.ai/api/v1",
                    defaults: defaults,
                    vault: vault
                ) == "sk-initial",
                "a refused OpenRouter save must not leave userStoredAPIKey reading the new key"
            )
            #expect(KeychainHelper.loadSecret(account: providerAccount, defaults: defaults, vault: vault) == "sk-initial")
            #expect(KeychainHelper.loadSecret(account: legacyAccount, defaults: defaults, vault: vault) == "sk-initial")
        }
    }
}

struct MiLoginRegionInferenceTests {
    @Test("The login location's p_idc selects the account's real region")
    func regionFromDataCenter() {
        #expect(MiAccountLogin.regionCode(fromLoginLocation: URL(
            string: "https://sts.api.io.mi.com/sts?d=wb_1&p_ur=AT&p_idc=Europe&nonce=x"
        )!) == "de")
        #expect(MiAccountLogin.regionCode(fromLoginLocation: URL(
            string: "https://sts.api.io.mi.com/sts?d=wb_1&p_ur=CN&p_idc=China&nonce=x"
        )!) == "cn")
        #expect(MiAccountLogin.regionCode(fromLoginLocation: URL(
            string: "https://sts.api.io.mi.com/sts?d=wb_1&p_ur=IN&p_idc=India&nonce=x"
        )!) == "i2")
        #expect(MiAccountLogin.regionCode(fromLoginLocation: URL(
            string: "https://sts.api.io.mi.com/sts?d=wb_1&p_ur=SG&p_idc=Singapore&nonce=x"
        )!) == "sg")
        #expect(MiAccountLogin.regionCode(fromLoginLocation: URL(
            string: "https://sts.api.io.mi.com/sts?d=wb_1&p_ur=US&p_idc=America&nonce=x"
        )!) == "us")
        #expect(MiAccountLogin.regionCode(fromLoginLocation: URL(
            string: "https://sts.api.io.mi.com/sts?d=wb_1&p_ur=RU&p_idc=Russia&nonce=x"
        )!) == "ru")
    }

    @Test("A region country code is used when the data-center name is unfamiliar")
    func regionFallsBackToCountryCode() {
        #expect(MiAccountLogin.regionCode(fromLoginLocation: URL(
            string: "https://sts.api.io.mi.com/sts?d=wb_1&p_ur=de"
        )!) == "de")
        #expect(MiAccountLogin.regionCode(fromLoginLocation: URL(
            string: "https://sts.api.io.mi.com/sts?d=wb_1&p_ur=GB&p_idc=Europe"
        )!) == "de")
    }

    @Test("Unknown hosts, plaintext locations and missing hints never invent a region")
    func regionRejectsUntrustedOrAmbiguousLocations() {
        #expect(MiAccountLogin.regionCode(fromLoginLocation: URL(
            string: "https://evil.example/sts?p_ur=DE&p_idc=Europe"
        )!) == nil)
        #expect(MiAccountLogin.regionCode(fromLoginLocation: URL(
            string: "https://xiaomi.com.evil.example/sts?p_ur=DE&p_idc=Europe"
        )!) == nil)
        #expect(MiAccountLogin.regionCode(fromLoginLocation: URL(
            string: "http://sts.api.io.mi.com/sts?p_ur=DE&p_idc=Europe"
        )!) == nil)
        #expect(MiAccountLogin.regionCode(fromLoginLocation: URL(
            string: "https://sts.api.io.mi.com/sts?d=wb_1"
        )!) == nil)
        #expect(MiAccountLogin.regionCode(fromLoginLocation: URL(
            string: "https://sts.api.io.mi.com/sts?d=wb_1&p_ur=XX&p_idc=Unknown"
        )!) == nil)
    }

    @Test("waitForScan stores the region the login response proves, not the hand-picked one")
    func waitForScanUsesProvenRegion() async throws {
        let transport = ScriptedTransport { req in
            let url = req.url!.absoluteString
            if url.hasPrefix("https://lp.example") {
                return (200, [:], #"&&&START&&&{"userId":42,"ssecurity":"c3M=","cUserId":"c","passToken":"p","location":"https://sts.api.io.mi.com/sts?d=wb_1&p_ur=DE&p_idc=Europe"}"#)
            }
            if url.hasPrefix("https://sts.api.io.mi.com") {
                return (200, ["Set-Cookie": "serviceToken=tok123; path=/; domain=.mi.com"], "ok")
            }
            return (404, [:], "")
        }
        let login = MiAccountLogin(transport: transport, redirectlessTransport: transport, region: "cn")
        let ticket = QRLoginTicket(
            qrImageURL: URL(string: "https://qr.example")!,
            loginURL: URL(string: "https://login.example")!,
            longPollURL: URL(string: "https://lp.example/poll")!,
            timeout: 30
        )
        let session = try await login.waitForScan(ticket)
        #expect(session.region == "de")
    }

    @Test("waitForScan keeps the selected region when the location carries no trusted hint")
    func waitForScanKeepsSelectedRegionWhenUnknown() async throws {
        let transport = ScriptedTransport { req in
            let url = req.url!.absoluteString
            if url.hasPrefix("https://lp.example") {
                return (200, [:], #"&&&START&&&{"userId":42,"ssecurity":"c3M=","cUserId":"c","passToken":"p","location":"https://sts.api.io.mi.com/sts?d=wb_1&p_ur=XX&p_idc=Unknown"}"#)
            }
            if url.hasPrefix("https://sts.api.io.mi.com") {
                return (200, ["Set-Cookie": "serviceToken=tok123; path=/; domain=.mi.com"], "ok")
            }
            return (404, [:], "")
        }
        let login = MiAccountLogin(transport: transport, redirectlessTransport: transport, region: "sg")
        let ticket = QRLoginTicket(
            qrImageURL: URL(string: "https://qr.example")!,
            loginURL: URL(string: "https://login.example")!,
            longPollURL: URL(string: "https://lp.example/poll")!,
            timeout: 30
        )
        let session = try await login.waitForScan(ticket)
        #expect(session.region == "sg")
    }
}

struct HAEnvironmentTokenTests {
    private let env: [String: String] = [
        KeychainHelper.environmentTokenName: "env-token",
        KeychainHelper.environmentTokenOptInKey: "1",
    ]

    /// The helper only reads and writes this instance, so an in-memory domain keeps the developer's
    /// own sign-out marker out of the assertion (#309).
    private func makeDefaults() -> InMemoryUserDefaults {
        InMemoryUserDefaults()
    }

    @Test("A saved credential always wins over the development environment token")
    func savedCredentialWins() {
        #expect(KeychainHelper.resolvedToken(stored: "saved-token", environment: env, signedOut: false) == "saved-token")
    }

    @Test("The environment token needs an explicit opt-in")
    func environmentTokenNeedsOptIn() {
        let withoutOptIn = [KeychainHelper.environmentTokenName: "env-token"]
        #expect(KeychainHelper.resolvedToken(stored: "", environment: withoutOptIn, signedOut: false) == "")
        #expect(KeychainHelper.resolvedToken(stored: "", environment: env, signedOut: false) == "env-token")
    }

    @Test("Signing out keeps the environment token from signing the user back in")
    func signOutSuppressesEnvironmentToken() {
        #expect(KeychainHelper.resolvedToken(stored: "", environment: env, signedOut: true) == "")
    }

    @Test("Saving and clearing the token toggles the sign-out marker on the default suite")
    func saveTokenTogglesSignOutMarker() throws {
        let defaults = makeDefaults()
        let vault = CredentialVault(storage: MemoryVaultStorage().storage)

        #expect(KeychainHelper.saveToken("saved-token", defaults: defaults, vault: vault))
        #expect(defaults.bool(forKey: KeychainHelper.environmentTokenSignedOutKey) == false)
        #expect(KeychainHelper.saveToken("", defaults: defaults, vault: vault))
        #expect(defaults.bool(forKey: KeychainHelper.environmentTokenSignedOutKey))
    }
}
