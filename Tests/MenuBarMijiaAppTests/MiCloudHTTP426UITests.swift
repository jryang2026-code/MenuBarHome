import Foundation
import PreferencesTestSupport
import Testing
@testable import MenuBarMijiaApp
@testable import MijiaCore

@Suite("MiCloud HTTP 426 UI Presentation", .timeLimit(.minutes(1)))
@MainActor
struct MiCloudHTTP426UITests {
    private static let futureExpiry = Date(timeIntervalSince1970: 2_000_000_000)
    private static let accountA = MiAccount(session: MiSession(
        userId: "10010001", cUserId: "c-a", ssecurity: "AQIDBAUGBwgJCgsMDQ4PEA==", serviceToken: "tok-a", region: "cn", expiresAt: futureExpiry
    ))
    private static let accountB = MiAccount(session: MiSession(
        userId: "20020002", cUserId: "c-b", ssecurity: "AQIDBAUGBwgJCgsMDQ4PEA==", serviceToken: "tok-b", region: "sg", expiresAt: futureExpiry
    ))

    private func makeStore(accounts: [MiAccount], hasHA: Bool = false) -> HomeStore {
        let defaults = InMemoryUserDefaults()
        defaults.set(true, forKey: "onboarding_completed_v1")
        defaults.set(HomeBackend.xiaomiCloud.rawValue, forKey: "home_backend")
        let store = HomeStore(provider: MockHomeProvider(), defaults: defaults)
        store.homeBackend = .xiaomiCloud
        store.hasHASource = hasHA
        store.miAccounts = accounts
        store.miSessionMaskedUserId = accounts.first?.maskedUserId
        store.miSessionExpiresAt = accounts.compactMap(\.session.expiresAt).min()
        return store
    }

    @Test("Panel status offers presentMiReauth on HTTP 426 and keeps HA online in dual-source mode")
    func panelStatusOffersReauthOn426() {
        let message426 = MiCloudError.http(426).localizedDescription

        // Single Mi account with 426
        let miOnly = makeStore(accounts: [Self.accountA])
        miOnly.connectionStatus = .disconnected(message426)
        miOnly.sourceStatuses = [.xiaomiCloud: .disconnected(message426)]
        miOnly.miAccountStatuses = [Self.accountA.id: .disconnected(message426)]

        let single = PanelConnectionStatusPresentation.resolve(store: miOnly)
        #expect(single.badge == .reauthRequired)
        #expect(single.text.contains("HTTP 426"))
        #expect(single.inlineAction == .presentMiReauth)
        #expect(single.sources.first { $0.id == "mi" }?.badge == .reauthRequired)

        // Dual-source: HA stays online while Mi offers re-scan
        let dual = makeStore(accounts: [Self.accountA], hasHA: true)
        dual.connectionStatus = .connected
        dual.sourceStatuses = [.homeAssistant: .connected, .xiaomiCloud: .disconnected(message426)]
        dual.miAccountStatuses = [Self.accountA.id: .disconnected(message426)]

        let dualStatus = PanelConnectionStatusPresentation.resolve(store: dual)
        #expect(dualStatus.inlineAction == .presentMiReauth)
        #expect(dualStatus.text.contains("HTTP 426"))
        #expect(dualStatus.sources.first { $0.id == "ha" }?.badge == .online)
        #expect(dualStatus.sources.first { $0.id == "ha" }?.isOnline == true)
        #expect(dualStatus.sources.first { $0.id == "mi" }?.badge == .reauthRequired)

        // Two Mi accounts, one 426 and one connected
        let multi = makeStore(accounts: [Self.accountA, Self.accountB])
        multi.connectionStatus = .connected
        multi.sourceStatuses = [.xiaomiCloud: .connected]
        multi.miAccountStatuses = [
            Self.accountA.id: .disconnected(message426),
            Self.accountB.id: .connected,
        ]
        let multiStatus = PanelConnectionStatusPresentation.resolve(store: multi)
        #expect(multiStatus.inlineAction == .presentMiReauth)
        #expect(multiStatus.text.contains("HTTP 426"))

        // Self-healing when 200 clears 426
        miOnly.connectionStatus = .connected
        miOnly.sourceStatuses = [.xiaomiCloud: .connected]
        miOnly.miAccountStatuses = [Self.accountA.id: .connected]
        let healed = PanelConnectionStatusPresentation.resolve(store: miOnly)
        #expect(healed.badge == .online)
        #expect(healed.inlineAction == nil)
    }

    @Test("HTTP 404 and 500 do not get re-login badge or presentMiReauth action")
    func non426ErrorsDoNotOfferReauth() {
        for statusCode in [400, 404, 500] {
            let msg = MiCloudError.http(statusCode).localizedDescription
            let store = makeStore(accounts: [Self.accountA])
            store.connectionStatus = .disconnected(msg)
            store.sourceStatuses = [.xiaomiCloud: .disconnected(msg)]
            store.miAccountStatuses = [Self.accountA.id: .disconnected(msg)]

            let status = PanelConnectionStatusPresentation.resolve(store: store)
            #expect(status.badge == .disconnected)
            #expect(status.inlineAction != .presentMiReauth)
            #expect(status.sources.first { $0.id == "mi" }?.badge == .disconnected)
        }
    }

    @Test("Empty-panel diagnosis and presentMiReauth handle HTTP 426 without marking session expired")
    func emptyPanelDiagnosisAndSettingsRow() {
        let message426 = MiCloudError.http(426).localizedDescription

        L10n.$overrideLanguage.withValue(.zhHans) {
            let copy426 = EmptyPanelDiagnosisPresenter.copy(
                for: .sessionReauthRequired,
                region: .cn,
                loginRefused426: true
            )
            #expect(copy426.title.contains("HTTP 426"))
            #expect(copy426.detail.contains("重新扫码"))
            #expect(copy426.action == .reauth)
            #expect(copy426.showsResyncButton)
        }

        L10n.$overrideLanguage.withValue(.en) {
            let copy426 = EmptyPanelDiagnosisPresenter.copy(
                for: .sessionReauthRequired,
                region: .cn,
                loginRefused426: true
            )
            #expect(copy426.title.contains("HTTP 426"))
            #expect(copy426.detail.localizedCaseInsensitiveContains("scan again"))
            #expect(copy426.action == .reauth)
        }

        // presentMiReauth selects the 426-refused account's region without marking any session expired.
        let store = makeStore(accounts: [Self.accountB, Self.accountA])
        store.miCloudRegion = .sg
        store.connectionStatus = .connected
        store.sourceStatuses = [.xiaomiCloud: .connected]
        store.miAccountStatuses = [
            Self.accountB.id: .connected,
            Self.accountA.id: .disconnected(message426),
        ]
        #expect(!store.isShowingMiReauth)
        store.presentMiReauth()
        #expect(store.isShowingMiReauth)
        #expect(store.miCloudRegion == Self.accountA.region)
        #expect(!store.miSessionShowsExpired)

        // With multiple enabled accounts and no per-account statuses yet, the source row still shows the 426 text.
        let aggregateMulti = makeStore(accounts: [Self.accountA, Self.accountB])
        aggregateMulti.connectionStatus = .disconnected(message426)
        aggregateMulti.sourceStatuses = [.xiaomiCloud: .disconnected(message426)]
        aggregateMulti.miAccountStatuses = [:]
        #expect(aggregateMulti.miLoginRefusedAccountIDs.isEmpty)
        let aggregateStatus = PanelConnectionStatusPresentation.resolve(store: aggregateMulti)
        #expect(aggregateStatus.sources.first { $0.id == "mi" }?.statusText.contains("HTTP 426") == true)
    }
}
