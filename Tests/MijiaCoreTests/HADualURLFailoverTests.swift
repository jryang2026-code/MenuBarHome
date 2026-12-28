import Foundation
import KeychainTestSupport
import PreferencesTestSupport
import Testing
@testable import MijiaCore

struct HADualURLFailoverTests {
    private static func freshDefaults() -> InMemoryUserDefaults {
        InMemoryUserDefaults()
    }

    @Test("Optional remote URL normalization preserves blank input and deduplicates against primary")
    func optionalNormalizationAndDeduplication() {
        #expect(HAWebSocketProvider.normalizeOptionalBaseURL("") == "")
        #expect(HAWebSocketProvider.normalizeOptionalBaseURL("   ") == "")
        #expect(HAWebSocketProvider.normalizeOptionalBaseURL("https://home.example.com/") == "https://home.example.com")
        #expect(
            HAWebSocketProvider.normalizeOptionalBaseURL("HTTPS://home.example.com///")
                == "https://home.example.com"
        )
        #expect(
            HAWebSocketProvider.normalizeOptionalBaseURL("home.example.com:8123/")
                == "http://home.example.com:8123"
        )
        #expect(
            HAWebSocketProvider.effectiveRemoteBaseURL(
                primary: "http://192.168.1.20:8123/",
                remote: "http://192.168.1.20:8123"
            ) == ""
        )
        #expect(
            HAWebSocketProvider.effectiveRemoteBaseURL(
                primary: "http://192.168.1.20:8123",
                remote: "https://home.example.com/"
            ) == "https://home.example.com"
        )
    }

    @Test("Primary unreachable automatically fails over to remote URL with same token")
    func primaryToRemoteFailover() async throws {
        let recordedAttempts = AttemptRecorder()
        let activeChanges = EndpointChangeRecorder()
        let primaryURL = "http://192.168.1.20:8123"
        let remoteURL = "https://home.example.com"

        let provider = HAWebSocketProvider(
            baseURLString: primaryURL,
            remoteBaseURLString: remoteURL,
            token: "shared-ha-token",
            rediscover: { _ in [] },
            allowsToken: { _ in true },
            onActiveEndpointChanged: { url, kind in
                activeChanges.add(url: url, kind: kind)
            }
        )
        await provider.setTestSeams(
            connectOverride: nil,
            connectAttemptOverride: { url, _ in
                recordedAttempts.add(url)
                if url == primaryURL {
                    return .failedBeforeAuth(HomeProviderError.networkError("Connection timed out"))
                }
                return .authenticatedStayConnected
            },
            reconnectSleep: { _ in }
        )

        var statuses: [ConnectionStatus] = []
        for await event in provider.events() {
            if case .statusChanged(let status) = event {
                statuses.append(status)
                if status == .connected { break }
            }
        }

        #expect(recordedAttempts.urls == [primaryURL, remoteURL])
        #expect(statuses.contains(.connected))
        #expect(activeChanges.items.last?.url == remoteURL)
        #expect(activeChanges.items.last?.kind == .remote)
        #expect(await provider.currentBaseURLString == remoteURL)
        #expect(await provider.currentEndpointKind == .remote)
        await provider.shutdown()
    }

    @Test("Unauthorized error on primary does not fail over to remote URL")
    func unauthorizedDoesNotFailOver() async throws {
        let recordedAttempts = AttemptRecorder()
        let primaryURL = "http://192.168.1.20:8123"
        let remoteURL = "https://home.example.com"

        let provider = HAWebSocketProvider(
            baseURLString: primaryURL,
            remoteBaseURLString: remoteURL,
            token: "bad-token",
            rediscover: { _ in [] },
            allowsToken: { _ in true }
        )
        await provider.setTestSeams(
            connectOverride: nil,
            connectAttemptOverride: { url, _ in
                recordedAttempts.add(url)
                return .failedBeforeAuth(HomeProviderError.unauthorized)
            },
            reconnectSleep: { _ in }
        )

        var lastDisconnectedReason: String?
        for await event in provider.events() {
            if case .statusChanged(.disconnected(let reason)) = event {
                lastDisconnectedReason = reason
                break
            }
        }

        #expect(recordedAttempts.urls == [primaryURL])
        #expect(lastDisconnectedReason != nil)
        await provider.shutdown()
    }

    @Test("Plaintext HTTP remote URL requires explicit consent before failover")
    func plaintextRemoteURLRequiresConsent() async throws {
        let asked = AttemptRecorder()
        let recordedAttempts = AttemptRecorder()
        let primaryURL = "http://192.168.1.20:8123"
        let publicHTTPRemote = "http://203.0.113.5:8123"

        let provider = HAWebSocketProvider(
            baseURLString: primaryURL,
            remoteBaseURLString: publicHTTPRemote,
            token: "secret-token",
            rediscover: { _ in [] },
            allowsToken: { url in !HAPlaintextConsent.needsConsent(url) },
            onPlaintextConsentNeeded: { asked.add($0) }
        )
        await provider.setTestSeams(
            connectOverride: nil,
            connectAttemptOverride: { url, _ in
                recordedAttempts.add(url)
                return .failedBeforeAuth(HomeProviderError.networkError("Local LAN unreachable"))
            },
            reconnectSleep: { _ in }
        )

        var sawDisconnected = false
        for await event in provider.events() {
            if case .statusChanged(.disconnected) = event {
                sawDisconnected = true
                break
            }
        }

        #expect(sawDisconnected)
        #expect(!recordedAttempts.urls.isEmpty)
        #expect(recordedAttempts.urls.allSatisfy { $0 == primaryURL })
        #expect(asked.urls == [publicHTTPRemote])
        await provider.shutdown()
    }

    @Test("Failed remote attempt does not switch active endpoint away from primary and preserves primary Local Network denial diagnostics")
    func failedRemotePreservesPrimaryEndpointAndLocalNetworkDiagnostic() async throws {
        let activeChanges = EndpointChangeRecorder()
        let recordedAttempts = AttemptRecorder()
        let primaryURL = "http://192.168.1.20:8123"
        let remoteURL = "https://home.example.com"
        let lanDeniedError = URLError(.notConnectedToInternet)

        let provider = HAWebSocketProvider(
            baseURLString: primaryURL,
            remoteBaseURLString: remoteURL,
            token: "shared-ha-token",
            rediscover: { _ in [] },
            allowsToken: { _ in true },
            onActiveEndpointChanged: { url, kind in
                activeChanges.add(url: url, kind: kind)
            },
            isNetworkSatisfied: { true }
        )
        await provider.setTestSeams(
            connectOverride: nil,
            connectAttemptOverride: { url, _ in
                recordedAttempts.add(url)
                if url == primaryURL {
                    return .failedBeforeAuth(lanDeniedError)
                }
                return .failedBeforeAuth(URLError(.timedOut))
            },
            reconnectSleep: { _ in }
        )

        var sawLocalNetworkBlocked = false
        for await event in provider.events() {
            switch event {
            case .localNetworkPermissionChanged(let blocked) where blocked.contains(.homeAssistant):
                sawLocalNetworkBlocked = true
            case .statusChanged(.disconnected):
                break
            default:
                continue
            }
            if case .statusChanged(.disconnected) = event { break }
        }

        #expect(recordedAttempts.urls.prefix(2) == [primaryURL, remoteURL])
        #expect(sawLocalNetworkBlocked)
        #expect(activeChanges.items.isEmpty)
        #expect(await provider.currentBaseURLString == primaryURL)
        #expect(await provider.currentEndpointKind == .primary)
        await provider.shutdown()
    }

    @Test("Declined plaintext remote HTTP does not exit reconnect loop permanently and recovers when primary returns")
    func plaintextRemoteDeclineRecoversWhenPrimaryReturns() async throws {
        let recordedAttempts = AttemptRecorder()
        let primaryURL = "http://192.168.1.20:8123"
        let publicHTTPRemote = "http://203.0.113.5:8123"

        let provider = HAWebSocketProvider(
            baseURLString: primaryURL,
            remoteBaseURLString: publicHTTPRemote,
            token: "shared-ha-token",
            rediscover: { _ in [] },
            allowsToken: { url in !HAPlaintextConsent.needsConsent(url) },
            onPlaintextConsentNeeded: { _ in }
        )
        await provider.setTestSeams(
            connectOverride: nil,
            connectAttemptOverride: { url, _ in
                let count = recordedAttempts.addAndCount(url)
                if count == 1 {
                    return .failedBeforeAuth(HomeProviderError.networkError("Off LAN"))
                }
                return .authenticatedStayConnected
            },
            reconnectSleep: { _ in }
        )

        var sawDisconnected = false
        var sawConnected = false
        for await event in provider.events() {
            if case .statusChanged(.disconnected) = event {
                sawDisconnected = true
            }
            if case .statusChanged(.connected) = event {
                sawConnected = true
                break
            }
        }

        #expect(sawDisconnected)
        #expect(sawConnected)
        #expect(recordedAttempts.urls == [primaryURL, primaryURL])
        #expect(await provider.currentBaseURLString == primaryURL)
        #expect(await provider.currentEndpointKind == .primary)
        await provider.shutdown()
    }

    @Test("Removing Home Assistant connection clears persisted remote URL and revokes its plaintext consent")
    @MainActor
    func removeHAConnectionClearsRemoteURL() async {
        let defaults = Self.freshDefaults()
        let mem = MemoryVaultStorage()
        let vault = CredentialVault(storage: mem.storage)
        let store = HomeStore(
            provider: MockHomeProvider(snapshot: SynthesizedHome()),
            credentialVault: vault,
            defaults: defaults
        )
        let publicRemote = "http://203.0.113.5:8123"
        store.updateConnection(
            serverURL: "http://192.168.1.20:8123",
            remoteServerURL: publicRemote,
            token: "ha-secret-token"
        )
        HAPlaintextConsent.approve(publicRemote, defaults: defaults)
        #expect(store.remoteServerURLString == publicRemote)
        #expect(defaults.string(forKey: "ha_remote_server_url") == publicRemote)
        #expect(HAPlaintextConsent.isApproved(publicRemote, defaults: defaults))

        let outcome = await store.removeHomeAssistantConnection()
        #expect(outcome == .completed)
        #expect(store.remoteServerURLString == "")
        #expect(defaults.string(forKey: "ha_remote_server_url") == nil)
        #expect(!HAPlaintextConsent.isApproved(publicRemote, defaults: defaults))
    }

    @Test("HomeStore persists remote URL, stays backward-compatible, and accepts remote plaintext consent")
    @MainActor
    func storePersistenceAndPlaintextPrompt() {
        let defaults = Self.freshDefaults()
        let store = HomeStore(provider: MockHomeProvider(snapshot: SynthesizedHome()), defaults: defaults)
        #expect(store.remoteServerURLString == "")
        #expect(!store.hasConfiguredRemoteHAURL)
        #expect(store.activeHAEndpointKind == .primary)

        store.updateConnection(
            serverURL: "http://192.168.1.20:8123",
            remoteServerURL: "https://home.example.com/",
            token: "tok-1"
        )
        #expect(store.serverURLString == "http://192.168.1.20:8123")
        #expect(store.remoteServerURLString == "https://home.example.com")
        #expect(store.hasConfiguredRemoteHAURL)

        // Legacy 2-arg call preserves the configured remote URL.
        store.updateConnection(serverURL: "http://192.168.1.20:8123", token: "tok-2")
        #expect(store.remoteServerURLString == "https://home.example.com")

        // Remote public HTTP URL is accepted by askHAPlaintext.
        let publicRemote = "http://203.0.113.5:8123"
        store.remoteServerURLString = publicRemote
        store.askHAPlaintext(publicRemote)
        #expect(store.haPlaintextPrompt == .asking(publicRemote))

        // Diagnostics summary surfaces active local/remote endpoint without leaking URLs.
        store.switchBackend(.homeAssistant)
        store.remoteServerURLString = "https://home.example.com"
        store.updateActiveHAEndpoint(url: "https://home.example.com", kind: .remote)
        #expect(store.activeHAServerURLString == "https://home.example.com")
        #expect(store.activeHAEndpointKind == .remote)

        let summary = DiagnosticsSummary.plainText(
            DiagnosticsSummary.Input(
                appVersion: "1.5.5",
                osVersion: "macOS",
                connections: [.init(type: "Home Assistant", state: "connected (remote)")],
                deviceCounts: [],
                lastSyncErrors: []
            )
        )
        #expect(summary.contains("Home Assistant (connected (remote))"))
        #expect(!summary.contains("home.example.com"))
    }
}

private final class AttemptRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [String] = []

    var urls: [String] {
        lock.withLock { storage }
    }

    func add(_ url: String) {
        lock.withLock { storage.append(url) }
    }

    func addAndCount(_ url: String) -> Int {
        lock.withLock {
            storage.append(url)
            return storage.count
        }
    }
}

private final class EndpointChangeRecorder: @unchecked Sendable {
    struct Entry: Sendable {
        let url: String
        let kind: HAActiveEndpointKind
    }

    private let lock = NSLock()
    private var storage: [Entry] = []

    var items: [Entry] {
        lock.withLock { storage }
    }

    func add(url: String, kind: HAActiveEndpointKind) {
        lock.withLock { storage.append(Entry(url: url, kind: kind)) }
    }
}
