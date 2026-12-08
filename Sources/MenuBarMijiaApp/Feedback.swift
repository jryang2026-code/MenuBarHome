import AppKit
import Foundation

/// Optional success/failure sounds (#54). Off by default: a menu-bar utility should stay quiet
/// unless the user explicitly asks for audio feedback in Settings.
enum SoundFeedback {
    static let storageKey = "sound_feedback_enabled"

    static var isEnabled: Bool {
        UserDefaults.standard.bool(forKey: storageKey)
    }

    @MainActor
    static func playSuccess() {
        play(named: "Tink")
    }

    /// A nil write (e.g. declined confirmation) or a failed provider write is not a success.
    @MainActor
    static func playSuccess(after write: Task<Bool, Never>?) {
        guard let write, isEnabled else { return }
        Task { await afterSuccessfulWrite(write) { playSuccess() } }
    }

    @MainActor
    static func afterSuccessfulWrite(_ write: Task<Bool, Never>?, perform: @MainActor () -> Void) async {
        if await write?.value == true { perform() }
    }

    @MainActor
    static func playFailure() {
        play(named: "Submarine")
    }

    @MainActor
    private static func play(named name: String) {
        guard isEnabled else { return }
        NSSound(named: name)?.play()
    }
}
