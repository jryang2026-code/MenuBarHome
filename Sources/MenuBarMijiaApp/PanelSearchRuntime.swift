import AppKit
import Carbon
import MijiaCore
import Observation
import SwiftUI

/// Live state for typing-to-search in the panel (#60).
///
/// The panel keeps arrow keys, Return, Esc, Space and the 1–9 shortcuts in
/// `HotkeyAndNotificationManager`'s local key monitor, which runs before any SwiftUI view can see
/// the event. So the query cannot live in `@State` alone: it has to be readable (and writable) from
/// that monitor, while the field itself stays a normal `TextField` so IME, paste and selection work.
@MainActor
@Observable
final class PanelSearchState {
    static let shared = PanelSearchState()

    /// What the user typed. Empty means "no query" but says nothing about whether the bar is open.
    var query: String = "" {
        didSet {
            guard query != oldValue else { return }
            // A new query restarts the highlight at the best match.
            selectionId = nil
            isExplicitSelection = false
        }
    }
    /// Bumped to move the caret into the field; the panel focuses on every change.
    var focusRequest = 0
    /// The search field itself is first responder, so AppKit inserts text instead of the monitor.
    var isFieldFocused = false
    /// The monitor wrote into the query before the field had focus. AppKit selects the whole text when
    /// the field takes focus, so without moving the caret the next key would replace what was typed.
    @ObservationIgnored private(set) var needsCaretAtEnd = false
    /// Highlighted result, or `nil` for "the best match".
    private(set) var selectionId: String?
    /// The user moved the highlight, so Return acts on it even when the text reads like a command.
    private(set) var isExplicitSelection = false

    /// Results replace the grid only while something is typed; a focused empty field changes nothing.
    var isSearching: Bool { !query.isEmpty }

    /// Puts the caret in the field. The page stays as is until something is typed.
    func focus() {
        focusRequest &+= 1
    }

    /// Moves the caret into the field behind text the key monitor just wrote.
    func focusAfterMonitorEdit() {
        if !isFieldFocused { needsCaretAtEnd = true }
        focus()
    }

    /// Runs when the field takes focus, and again before the next key in case that key arrives first.
    func placeCaretAtEndIfNeeded(in responder: NSResponder?) {
        guard needsCaretAtEnd, let editor = responder as? NSTextView, !editor.hasMarkedText() else { return }
        needsCaretAtEnd = false
        editor.setSelectedRange(NSRange(location: (editor.string as NSString).length, length: 0))
    }

    /// Esc step one: drop the query and leave search mode. The next Esc closes the panel.
    func clear() {
        end()
    }

    func end() {
        query = ""
        selectionId = nil
        isExplicitSelection = false
        isFieldFocused = false
        needsCaretAtEnd = false
    }

    /// Devices in the order the panel draws them, so ties keep the on-screen order.
    func devices(store: HomeStore) -> [SmartDevice] {
        let order = DeviceLayoutPrefs.decodeOrder(
            store.userDefaults.string(forKey: DeviceLayoutPrefs.orderKey) ?? "[]"
        )
        return DeviceLayoutPrefs.apply(order: order, to: store.devices)
    }

    /// Search results for the current query: hidden and (optionally) offline devices are excluded,
    /// the room filter is not applied, and ranked matches come first.
    func results(store: HomeStore) -> [SmartDevice] {
        let aliases = DeviceAliasPrefs.map(store.userDefaults.string(forKey: DeviceAliasPrefs.aliasesKey) ?? "{}")
        return PanelSearch.results(
            query,
            devices: devices(store: store),
            hiddenIds: store.hiddenDeviceIds,
            hideOffline: store.hideOfflineDevices,
            aliases: aliases
        )
    }

    /// The highlighted device: the user's pick while it is still visible, else the best match.
    func selected(in results: [SmartDevice]) -> SmartDevice? {
        if let selectionId, let picked = results.first(where: { $0.id == selectionId }) { return picked }
        return results.first
    }

    func selectHoveredResult(_ id: String) {
        if isExplicitSelection, selectionId != id {
            selectionId = id
        }
    }

    /// Return with several matches: pick the best one explicitly, so the next Return switches it.
    func selectBestMatch(in results: [SmartDevice]) {
        guard let first = results.first else { return }
        selectionId = first.id
        isExplicitSelection = true
    }

    /// ↑/↓ through the results, wrapping at both ends.
    func moveSelection(_ delta: Int, in results: [SmartDevice]) {
        guard !results.isEmpty else { return }
        let current = results.firstIndex { $0.id == selectionId } ?? (delta > 0 ? -1 : 0)
        var next = current + delta
        if next < 0 { next = results.count - 1 }
        if next >= results.count { next = 0 }
        selectionId = results[next].id
        isExplicitSelection = true
    }
}

/// Routes key presses into the panel's search before the panel's own shortcuts run (#60).
///
/// Returns `true` when the key belonged to the search and must not reach the existing keyboard
/// ladder (device focus, quick-index digits, "/" for the assistant, "v" for dictation). With no
/// search open and nothing typed, every key returns `false`, so the panel behaves exactly as before.
@MainActor
enum PanelSearchKeyboard {
    /// Narrows an `NSEvent` down to the keys the search cares about.
    static func key(for event: NSEvent) -> PanelSearchKey? {
        let flags = event.modifierFlags
        let command = flags.contains(.command)
        let control = flags.contains(.control)
        let option = flags.contains(.option)

        let kind: PanelSearchKey.Kind
        switch Int(event.keyCode) {
        case kVK_UpArrow: kind = .up
        case kVK_DownArrow: kind = .down
        case kVK_LeftArrow: kind = .left
        case kVK_RightArrow: kind = .right
        case kVK_Return, kVK_ANSI_KeypadEnter: kind = .return
        case kVK_Escape: kind = .escape
        case kVK_Tab: kind = .tab
        case kVK_Delete: kind = .delete
        default:
            // Only unmodified (or shift-modified) printing keys count as typing.
            guard !control, !option else { return nil }
            guard let characters = event.characters, !characters.isEmpty else { return nil }
            guard characters.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) })
            else { return nil }
            kind = .character(characters)
        }
        return PanelSearchKey(kind: kind, hasCommand: command, hasControl: control, hasOption: option)
    }

    /// A text field other than the search field (assistant bar, layout rename) owns the keyboard.
    private static var isOtherFieldFocused: Bool {
        guard let responder = NSApp.keyWindow?.firstResponder else { return false }
        return responder is NSTextView || responder is NSTextField
    }

    /// Handles the event and reports whether it was consumed.
    @discardableResult
    static func handle(_ event: NSEvent, store: HomeStore, state: PanelSearchState = .shared) -> Bool {
        // The Settings window and every other window keep their own typing.
        guard MenuBarPanelController.shared.isPanelWindow(NSApp.keyWindow) else { return false }
        guard !store.showsFullOnboardingGuide else { return false }
        guard !LayoutUIState.shared.hasActivePrompt else { return false }
        guard let key = key(for: event) else { return false }

        state.placeCaretAtEndIfNeeded(in: NSApp.keyWindow?.firstResponder)

        // A text field that is not the search field (assistant bar, layout rename) owns the keyboard.
        if isOtherFieldFocused, !state.isFieldFocused { return false }

        let results = state.isSearching ? state.results(store: store) : []
        let context = searchContext(state: state, store: store, results: results)

        switch PanelSearch.action(for: key, context: context) {
        case .ignore:
            return false

        case .appendQuery(let text):
            state.query += text
            state.focusAfterMonitorEdit()
            return true

        case .deleteBackward:
            if !state.query.isEmpty { state.query.removeLast() }
            state.focusAfterMonitorEdit()
            return true

        case .clearQuery:
            state.clear()
            // Hand the keyboard back so the next Esc reaches the panel's own ladder (which closes it)
            // instead of the text-field guard that only resigns first responder.
            if isOtherFieldFocused { NSApp.keyWindow?.makeFirstResponder(nil) }
            return true

        case .focusField:
            state.focus()
            return true

        case .moveSelection(let delta):
            (NSApp.keyWindow as? MenuBarPanel)?.input.keyboardNavigated()
            state.moveSelection(delta, in: results)
            return true

        case .toggleSelection:
            guard let device = state.selected(in: results) else { return false }
            withAnimation(AppleMotion.resolve(.snappy)) { _ = store.togglePrimary(device) }
            if device.isOnline { SoundFeedback.playSuccess() }
            return true

        case .selectBestMatch:
            state.selectBestMatch(in: results)
            return true

        case .expandSelection:
            guard let device = state.selected(in: results) else { return false }
            withAnimation(AppleMotion.resolve(.snappy)) { store.toggleExpanded(device.id) }
            return true

        case .runCommand:
            runCommand(state.query, store: store, state: state)
            return true
        }
    }

    /// The one context both the key monitor and the field's own Return build, so they agree.
    static func searchContext(state: PanelSearchState, store: HomeStore, results: [SmartDevice]) -> PanelSearchContext {
        PanelSearchContext(
            query: state.query,
            isSearching: state.isSearching,
            isFieldFocused: state.isFieldFocused,
            hasSelection: state.selected(in: results) != nil,
            hasExplicitSelection: state.isExplicitSelection,
            queryKind: state.isSearching
                ? PanelSearch.kind(of: state.query, devices: store.devices, scenes: store.scenes)
                : .filter,
            resultCount: results.count
        )
    }

    /// Return on an instruction: the pre-typed query goes through the same path as the assistant bar,
    /// so local parsing, demo mode, API keys and cloud consent all behave as before.
    static func runCommand(_ text: String, store: HomeStore, state: PanelSearchState = .shared) {
        let utterance = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !utterance.isEmpty else { return }
        state.end()
        store.presentAssistantBar()
        Task { @MainActor in
            await store.runAssistantCommand(utterance, preferDiffPreview: true)
        }
    }
}
