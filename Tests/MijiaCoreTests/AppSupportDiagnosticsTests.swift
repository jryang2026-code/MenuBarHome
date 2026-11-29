import Foundation
import PreferencesTestSupport
import Testing
@testable import MijiaCore

/// Hotkey shortcut model (#43) and locally-redacted plain-text diagnostics summary (P5).
struct AppSupportDiagnosticsTests {
    // MARK: - #43 Hotkey shortcut model

    @Test("Modifier symbols follow the macOS order")
    func hotkeyDisplayOrder() {
        let shortcut = HotkeyShortcut(
            keyCode: 40,
            keyLabel: "K",
            modifiers: [.command, .shift, .control, .option]
        )
        #expect(shortcut.displayString == "⌃⌥⇧⌘K")
        #expect(!shortcut.isDefault)
    }

    @Test("A plain letter is rejected, a lone function key is allowed")
    func hotkeyValidation() {
        #expect(!HotkeyShortcut(keyCode: 0, keyLabel: "A", modifiers: []).isValid)
        #expect(!HotkeyShortcut(keyCode: 40, keyLabel: "", modifiers: [.command]).isValid)
        #expect(HotkeyShortcut(keyCode: 96, keyLabel: "F5", modifiers: []).isValid)
        #expect(HotkeyShortcut(keyCode: 40, keyLabel: "K", modifiers: [.control]).isValid)
    }

    @Test("A saved shortcut survives a round trip; junk falls back to ⌥M")
    func hotkeyPersistence() {
        let suite = "test.hotkey.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        #expect(HotkeyPreferences.load(from: defaults) == .defaultShortcut)

        let custom = HotkeyShortcut(keyCode: 35, keyLabel: "P", modifiers: [.control, .option])
        HotkeyPreferences.save(custom, to: defaults)
        #expect(HotkeyPreferences.load(from: defaults) == custom)
        #expect(HotkeyPreferences.load(from: defaults).displayString == "⌃⌥P")

        // A half-written or unusable record must not hijack a bare letter system-wide.
        defaults.set(0, forKey: HotkeyPreferences.keyCodeKey)
        defaults.set(0, forKey: HotkeyPreferences.modifiersKey)
        defaults.set("A", forKey: HotkeyPreferences.keyLabelKey)
        #expect(HotkeyPreferences.load(from: defaults) == .defaultShortcut)

        HotkeyPreferences.reset(in: defaults)
        #expect(HotkeyPreferences.load(from: defaults) == .defaultShortcut)
    }

    // MARK: - P5 Copy Diagnostics Summary

    @Test("Plain-text diagnostics summary carries version, OS, connections, counts, and redacted errors without secrets")
    func diagnosticsSummaryRedactsSensitiveData() {
        let jwt = ["eyJhbGciOiJIUzI1NiJ9", "eyJzdWIiOiIxMjM0NTY3ODkwIn0", "sig1234567890"].joined(separator: ".")
        let text = L10n.$overrideLanguage.withValue(.en) {
            DiagnosticsSummary.plainText(.init(
                appVersion: "1.5.0 (42)",
                osVersion: "Version 15.4 (Build 24E248)",
                connections: [
                    .init(type: "Xiaomi Cloud Direct", state: "connected"),
                    .init(type: "Home Assistant", state: "disconnected"),
                ],
                deviceCounts: [
                    .init(source: "Xiaomi Cloud Direct", total: 5, online: 4),
                    .init(source: "Home Assistant", total: 2, online: 0),
                ],
                lastSyncErrors: [
                    "Failed https://192.168.1.50:8123/api/ws with Bearer supersecret1234567890 for miot:987654321:2 mac AA:BB:CC:DD:EE:FF email user@example.com jwt \(jwt)"
                ]
            ))
        }

        #expect(text.contains("Version: 1.5.0 (42)"))
        #expect(text.contains("OS: Version 15.4 (Build 24E248)"))
        #expect(text.contains("Connections: Xiaomi Cloud Direct (connected), Home Assistant (disconnected)"))
        #expect(text.contains("Devices: Xiaomi Cloud Direct: 5 (online 4), Home Assistant: 2 (online 0)"))
        #expect(text.contains("[redacted-url]"))
        #expect(text.contains("[redacted-token]"))
        #expect(text.contains("[redacted-did]"))
        #expect(text.contains("[redacted-mac]"))
        #expect(text.contains("[redacted-email]"))
        #expect(text.contains("[redacted-jwt]"))
        #expect(!text.contains("192.168.1.50"))
        #expect(!text.contains("supersecret"))
        #expect(!text.contains("987654321"))
        #expect(!text.contains("AA:BB:CC:DD:EE:FF"))
        #expect(!text.contains("user@example.com"))
        #expect(!text.contains(jwt))
    }

    @Test("HomeStore.diagnosticsSummaryText reports configured sources, counts, and redacted sync errors")
    @MainActor
    func storeDiagnosticsSummaryIncludesConnectionsAndErrors() async throws {
        let defaults = InMemoryUserDefaults()
        let haLight = SmartDevice(
            id: "ha_1", name: "客厅灯", roomId: "r1", roomName: "客厅",
            model: "yeelink.light", isOnline: true,
            kind: .light(LightSpec(entityId: "light.1", isOn: true))
        )
        let store = HomeStore(
            provider: MockHomeProvider(snapshot: SynthesizedHome(devices: [haLight])),
            defaults: defaults
        )
        try await store.waitForTestSnapshot()
        store.hasHASource = true
        store.homeBackend = .homeAssistant
        store.sourceStatuses = [.homeAssistant: .disconnected("Dial http://192.168.50.9:8123 failed")]

        let text = L10n.$overrideLanguage.withValue(.zhHans) {
            store.diagnosticsSummaryText(appVersion: "1.5.0", osVersion: "macOS 15")
        }
        #expect(text.contains("版本: 1.5.0"))
        #expect(text.contains("Home Assistant"))
        #expect(text.contains("1 (在线 1)"))
        #expect(text.contains("[redacted-url]"))
        #expect(!text.contains("192.168.50.9"))
        #expect(!text.contains("客厅灯"))
    }
}
