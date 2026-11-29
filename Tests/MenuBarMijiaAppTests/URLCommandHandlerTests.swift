import Foundation
import PreferencesTestSupport
import Testing
import MijiaCore
@testable import MenuBarMijiaApp

/// #57: External `menumijia://` / `menubarhome://` links obey confirmation, `allow_url_direct_control`,
/// high-risk hazard confirmation, and fail-closed rejection for retired companion `token=` links.
@MainActor
struct URLCommandHandlerTests {
    private static let lamp = SmartDevice(
        id: "dev_lamp",
        name: "Study Lamp",
        roomId: "study",
        roomName: "Study",
        model: "test.light",
        isOnline: true,
        kind: .light(LightSpec(entityId: "light.lamp", isOn: true, brightnessPercent: 80))
    )
    private static let airConditioner = SmartDevice(
        id: "dev_ac",
        name: "Study AC",
        roomId: "study",
        roomName: "Study",
        model: "test.aircondition",
        isOnline: true,
        kind: .climate(ClimateSpec(
            entityId: "climate.ac",
            isOn: true,
            hvacMode: "cool",
            availableModes: ["off", "cool"],
            targetTemperature: 25
        ))
    )

    private static func makeStore(scenes: [HomeScene] = []) async throws -> (HomeStore, MockHomeProvider) {
        let provider = MockHomeProvider(snapshot: SynthesizedHome(
            rooms: [RoomArea(id: "study", name: "Study", sortOrder: 0)],
            devices: [lamp, airConditioner],
            scenes: scenes
        ))
        let store = HomeStore(provider: provider, defaults: InMemoryUserDefaults())
        try await store.waitForTestSnapshot()
        return (store, provider)
    }

    private static func makeBlockedStore(
        devices: [SmartDevice]? = nil
    ) async throws -> (HomeStore, MockHomeProvider) {
        let defaults = InMemoryUserDefaults()
        defaults.set(HomeBackend.xiaomiCloud.rawValue, forKey: "home_backend")
        let provider = MockHomeProvider(snapshot: SynthesizedHome(
            rooms: [RoomArea(id: "study", name: "Study", sortOrder: 0)],
            devices: devices ?? [lamp]
        ))
        let expired = MiSession(
            userId: "1234567890",
            cUserId: "cu",
            ssecurity: "s",
            serviceToken: "tok",
            expiresAt: Date().addingTimeInterval(-60)
        )
        #expect(MiSessionStore.save(expired, defaults: defaults))
        let store = HomeStore(provider: provider, defaults: defaults)
        try await store.waitForTestSnapshot()
        return (store, provider)
    }

    private static func url(_ raw: String) throws -> URL {
        try #require(URL(string: raw))
    }

    @Test("A power link skips the sheet when allow_url_direct_control is enabled and reports its result")
    func directControlPowerLinkSkipsTheSheet() async throws {
        try await L10n.$overrideLanguage.withValue(.en) {
            let (store, provider) = try await Self.makeStore()
            store.userDefaults.set(true, forKey: URLDirectControl.allowDirectControlKey)

            let handler = URLCommandHandler()
            var asked = false
            handler.confirmationHandler = { _ in
                asked = true
                return false
            }
            handler.windowVisibilityHandler = {}

            let link = try Self.url("menumijia://power?device=dev_lamp&on=false")
            await handler.handle(link, in: store)

            #expect(!asked, "direct URL control must skip the external-link confirmation sheet")
            #expect(store.devices.first { $0.id == "dev_lamp" }?.isActiveOn == false)
            #expect(await provider.executedCommands.count == 1)
            #expect(store.toastNotice?.isError == false)
            #expect(store.toastNotice?.message.contains("Turned off") == true)
        }
    }

    @Test("A power link shows its refusal, then restores a suspended scan toast")
    func blockedPowerLinkRestoresScanToast() async throws {
        try await L10n.$overrideLanguage.withValue(.en) {
            let (store, provider) = try await Self.makeBlockedStore()
            store.userDefaults.set(true, forKey: URLDirectControl.allowDirectControlKey)
            // An earlier Mi tap left the toast on screen before the link arrives, so the refusal
            // does not create a new id for a previous-toast-id check to notice.
            let lamp = try #require(store.devices.first)
            #expect(store.togglePrimary(lamp) == nil)
            #expect(store.toastNotice?.persistent == true)

            let handler = URLCommandHandler()
            handler.windowVisibilityHandler = {}
            let link = try Self.url("menumijia://power?device=dev_lamp&on=false")
            await handler.handle(link, in: store)

            #expect(store.toastNotice?.isError == true)
            #expect(store.toastNotice?.message == "Xiaomi Home session expired")
            #expect(store.toastNotice?.persistent == false)
            store.dismissToast()
            #expect(store.toastNotice?.persistent == true)
            #expect(await provider.executedCommands.isEmpty)
        }
    }

    @Test("An unapproved link names the device and the value, and a refusal sends nothing")
    func unapprovedLinkAsksWithTheExactValue() async throws {
        try await L10n.$overrideLanguage.withValue(.en) {
            let (store, provider) = try await Self.makeStore()

            let handler = URLCommandHandler()
            var prompt: String?
            handler.confirmationHandler = { description in
                prompt = description
                return false
            }
            handler.windowVisibilityHandler = {}

            let link = try Self.url("menumijia://brightness?device=dev_lamp&percent=40")
            await handler.handle(link, in: store)

            let sheet = try #require(prompt)
            #expect(sheet.contains("Study Lamp"))
            #expect(sheet.contains("40%"))
            #expect(await provider.executedCommands.isEmpty)
        }
    }

    @Test("Two blocked URL toggles in a row both report the expired session")
    func consecutiveBlockedTogglesReportSession() async throws {
        try await L10n.$overrideLanguage.withValue(.en) {
            let (store, provider) = try await Self.makeBlockedStore()
            store.userDefaults.set(true, forKey: URLDirectControl.allowDirectControlKey)
            let handler = URLCommandHandler()
            handler.windowVisibilityHandler = {}

            for index in 1...2 {
                let link = try Self.url("menumijia://toggle?device=dev_lamp")
                await handler.handle(link, in: store)
                #expect(store.toastNotice?.isError == true)
                #expect(
                    store.toastNotice?.message == "Xiaomi Home session expired",
                    "toggle \(index) must name the expired session, not a device failure"
                )
            }
            #expect(await provider.executedCommands.isEmpty)
        }
    }

    @Test("A focus link opens the panel on the device without asking and without sending a command")
    func focusLinkOpensThePanel() async throws {
        try await L10n.$overrideLanguage.withValue(.en) {
            let (store, provider) = try await Self.makeStore()

            let handler = URLCommandHandler()
            var asked = false
            handler.confirmationHandler = { _ in
                asked = true
                return false
            }
            var windowShown = 0
            handler.windowVisibilityHandler = { windowShown += 1 }

            let link = try Self.url("menumijia://focus?device=dev_ac")
            await handler.handle(link, in: store)

            #expect(!asked, "showing a drawer is navigation, not a device control")
            #expect(store.expandedDeviceId == "dev_ac")
            #expect(windowShown == 1)
            #expect(await provider.executedCommands.isEmpty)
            #expect(store.toastNotice?.isError == false)
        }
    }

    @Test("Any link carrying token= fails closed with a retired-token notice, even with allow_url_direct_control")
    func retiredTokenLinksFailClosed() async throws {
        try await L10n.$overrideLanguage.withValue(.en) {
            let (store, provider) = try await Self.makeStore()
            store.userDefaults.set(true, forKey: URLDirectControl.allowDirectControlKey)

            let handler = URLCommandHandler()
            var prompts = 0
            var windows = 0
            handler.confirmationHandler = { _ in prompts += 1; return true }
            handler.windowVisibilityHandler = { windows += 1 }

            let staleToken = String(repeating: "a", count: 32)
            for raw in [
                "menumijia://toggle?device=dev_lamp&token=\(staleToken)",
                "menumijia://power?device=dev_lamp&on=false&id=d2&token=\(staleToken)",
                "menumijia://focus?device=dev_ac&token=\(staleToken)",
                "menubarhome://power?device=dev_lamp&on=false&TOKEN="
            ] {
                await handler.handle(try Self.url(raw), in: store)
                #expect(store.toastNotice?.isError == true)
                #expect(store.toastNotice?.message == URLDirectControl.retiredTokenMessage)
            }
            #expect(prompts == 0 && windows == 0 && store.expandedDeviceId == nil)
            #expect(await provider.executedCommands.isEmpty)

            // Ordinary links without `token=` continue working under `allow_url_direct_control`.
            await handler.handle(try Self.url("menumijia://power?device=dev_lamp&on=false"), in: store)
            #expect(await provider.executedCommands.count == 1)
        }
    }

    @Test("Removed ask links are rejected as unrecognized without running any commands")
    func askLinksAreRejected() async throws {
        try await L10n.$overrideLanguage.withValue(.en) {
            let (store, provider) = try await Self.makeStore()
            store.userDefaults.set(true, forKey: URLDirectControl.allowDirectControlKey)
            let handler = URLCommandHandler()
            handler.windowVisibilityHandler = {}

            await handler.handle(try Self.url("menumijia://ask?text=%E5%85%B3%E7%81%AF"), in: store)
            #expect(store.toastNotice?.isError == true)
            #expect(store.toastNotice?.message == "Unrecognized control link")
            #expect(await provider.executedCommands.isEmpty)
        }
    }

    @Test("Scene links match whitespace-normalized scene names and retired token copy ships in all three languages")
    func sceneWhitespaceMatchAndRetiredTokenCopy() async throws {
        let scene = HomeScene(id: "scene.morning", name: "  早上  好  ", entityId: "scene.morning")
        let (store, provider) = try await Self.makeStore(scenes: [scene])
        store.userDefaults.set(true, forKey: URLDirectControl.allowDirectControlKey)
        let handler = URLCommandHandler()
        handler.windowVisibilityHandler = {}

        await handler.handle(try Self.url("menumijia://scene?name=%E6%97%A9%E4%B8%8A%20%E5%A5%BD"), in: store)
        #expect(await provider.executedCommands == [.activateScene(entityId: "scene.morning")])

        for language in [AppLanguage.zhHans, AppLanguage.zhHant, AppLanguage.en] {
            L10n.$overrideLanguage.withValue(language) {
                #expect(!URLDirectControl.retiredTokenMessage.isEmpty)
                #expect(URLDirectControl.retiredTokenMessage.contains("token="))
            }
        }
    }
}
