import PreferencesTestSupport
import Testing
@testable import MijiaCore
@testable import MenuBarMijiaApp

@MainActor
struct PanelDiscoverabilityTests {
    @Test("The quick drawer unfolds once for a home with scenes, then follows the user's choice")
    func quickDrawerFirstRunDefault() {
        let defaults = InMemoryUserDefaults()
        let state = PanelQuickDrawerState(defaults: defaults)
        #expect(!state.isExpanded)
        #expect(!state.applyFirstRunDefault(hasScenes: false))
        #expect(!state.isExpanded)
        #expect(state.applyFirstRunDefault(hasScenes: true))
        #expect(state.isExpanded)
        // The user folds it; the next open keeps it folded.
        state.toggle()
        #expect(!state.applyFirstRunDefault(hasScenes: true))
        #expect(!state.isExpanded)
        #expect(!PanelQuickDrawerState(defaults: defaults).isExpanded)
    }

    @Test("A stored choice made before scenes existed is never overridden")
    func quickDrawerStoredChoiceWins() {
        let defaults = InMemoryUserDefaults()
        PanelQuickDrawerPrefs.save(false, to: defaults)
        let state = PanelQuickDrawerState(defaults: defaults)
        #expect(!state.applyFirstRunDefault(hasScenes: true))
        #expect(!state.isExpanded)
    }

    @Test("The first-run tip needs real devices, stays out of search and editing, and closes for good")
    func firstRunTipVisibility() {
        func shown(dismissed: Bool = false, devices: Bool = true, backend: HomeBackend = .xiaomiCloud,
                   searching: Bool = false, editing: Bool = false) -> Bool {
            PanelFirstRunTipPolicy.isShown(
                dismissed: dismissed, hasDevices: devices, backend: backend, isSearching: searching, isEditing: editing
            )
        }
        #expect(shown())
        #expect(!shown(devices: false))
        #expect(!shown(backend: .demo))
        #expect(!shown(searching: true))
        #expect(!shown(editing: true))
        #expect(!shown(dismissed: true))

        let defaults = InMemoryUserDefaults()
        #expect(!defaults.bool(forKey: PanelFirstRunTipPolicy.dismissedKey))
        PanelFirstRunTipPolicy.dismiss(in: defaults)
        #expect(defaults.bool(forKey: PanelFirstRunTipPolicy.dismissedKey))
    }

    @Test("The first-run tip names the live shortcut and drops it when the shortcut is off")
    func firstRunTipText() {
        L10n.$overrideLanguage.withValue(.zhHans) {
            #expect(PanelFirstRunTipPolicy.text(hotkey: "⌥M", commandExample: "关客厅灯")
                == "⌥M 呼出 · 点图标开关、点名称展开 · 搜索框可直接输入「关客厅灯」")
            #expect(PanelFirstRunTipPolicy.text(hotkey: "⌃⌥H", commandExample: "关卧室灯")
                == "⌃⌥H 呼出 · 点图标开关、点名称展开 · 搜索框可直接输入「关卧室灯」")
            #expect(PanelFirstRunTipPolicy.text(hotkey: nil, commandExample: "关客厅灯")
                == "点图标开关、点名称展开 · 搜索框可直接输入「关客厅灯」")
        }
    }
}
