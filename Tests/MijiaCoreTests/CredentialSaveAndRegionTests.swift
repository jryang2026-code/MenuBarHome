import Foundation
import KeychainTestSupport
import PreferencesTestSupport
import Testing
@testable import MijiaCore

/// 审计 #7 / #9 / #10：跨区扫码按登录响应里的真实地区落库、开发用
/// `HA_ACCESS_TOKEN` 不得盖过用户保存的凭据或退出登录状态。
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
