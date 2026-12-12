import Foundation

/// The parts of `SMAppService.Status` the app reacts to. Declared here so `MijiaCore` stays free of
/// ServiceManagement and keeps building on Linux (#281, ADR-0003).
public enum LaunchAtLoginStatus: String, CaseIterable, Equatable, Sendable {
    case notRegistered
    case enabled
    case requiresApproval
    case notFound

    public var isEnabled: Bool { self == .enabled }
}

public enum LaunchAtLoginAction: Equatable, Sendable {
    case register
    case unregister
}

/// Pure policy for the connect-step checkbox and the Settings toggle (#281).
public struct LaunchAtLoginPolicy: Equatable, Sendable {
    public var status: LaunchAtLoginStatus
    public var onboardingChoice: Bool
    public var appliedOnboardingChoice: Bool
    public var registrationFailed: Bool

    public init(
        status: LaunchAtLoginStatus = .notRegistered,
        onboardingChoice: Bool = true,
        appliedOnboardingChoice: Bool = false,
        registrationFailed: Bool = false
    ) {
        self.status = status
        self.onboardingChoice = onboardingChoice
        self.appliedOnboardingChoice = appliedOnboardingChoice
        self.registrationFailed = registrationFailed
    }

    /// Settings binds its toggle here, so it never shows a state macOS is not in.
    public var settingsToggleIsOn: Bool { status.isEnabled }

    /// Registration failed (common on ad-hoc builds) or macOS waits for manual approval.
    /// Both turn into one inline sentence and the System Settings button.
    public var needsManualApproval: Bool {
        registrationFailed || status == .requiresApproval
    }

    /// Leaving the guide's connect step applies the checkbox exactly as shown.
    public var leaveConnectStepAction: LaunchAtLoginAction {
        onboardingChoice ? .register : .unregister
    }
}

@MainActor
public protocol LaunchAtLoginSystem {
    var status: LaunchAtLoginStatus { get }
    /// The same answer as `status` without holding the main actor: the live read is a synchronous
    /// XPC round trip to the system's login-item service.
    func readStatus() async -> LaunchAtLoginStatus
    func register() throws
    func unregister() throws
    func openSystemSettings()
}

extension LaunchAtLoginSystem {
    public func readStatus() async -> LaunchAtLoginStatus { status }
}

public enum LaunchAtLoginReadState: Sendable {
    case pending, available, failed
}

@MainActor
final class LaunchAtLoginReader {
    private(set) var outstanding = 0
    var timeout: Duration = .seconds(5)

    func read(_ system: LaunchAtLoginSystem) async -> LaunchAtLoginStatus? {
        guard outstanding < 2 else { return nil }
        outstanding += 1
        return await withCheckedContinuation { continuation in
            var pending: CheckedContinuation<LaunchAtLoginStatus?, Never>? = continuation
            let deadline = Task { [timeout] in
                do { try await Task.sleep(for: timeout) } catch { return }
                pending?.resume(returning: nil)
                pending = nil
            }
            Task {
                let result = await system.readStatus()
                outstanding -= 1
                deadline.cancel()
                pending?.resume(returning: result)
                pending = nil
            }
        }
    }
}

/// Applies the guide's choice to macOS and keeps the store's view of the system status honest.
/// The protocol keeps the ServiceManagement call out of core so tests drive the same paths.
@MainActor
public final class LaunchAtLoginCoordinator {
    public let store: HomeStore
    private let system: LaunchAtLoginSystem

    public init(system: LaunchAtLoginSystem, store: HomeStore) {
        self.system = system
        self.store = store
    }

    /// Reads the real login-item state. Call when a window appears or the app becomes active.
    public func refresh() {
        store.launchAtLoginReadGeneration &+= 1
        store.needsLaunchAtLoginRead = false
        apply(system.status)
    }

    /// Coalesce refreshes and ignore results overtaken by a newer request or a settings change.
    public func refreshInBackground() async {
        store.launchAtLoginReadGeneration &+= 1
        store.needsLaunchAtLoginRead = true
        guard !store.isReadingLaunchAtLogin else { return }
        store.isReadingLaunchAtLogin = true
        defer { store.isReadingLaunchAtLogin = false }
        while store.needsLaunchAtLoginRead {
            store.needsLaunchAtLoginRead = false
            let generation = store.launchAtLoginReadGeneration
            if store.launchAtLoginReadState == .failed { store.launchAtLoginReadState = .pending }
            let status = await store.launchAtLoginReader.read(system)
            guard generation == store.launchAtLoginReadGeneration else { continue }
            if let status { apply(status) } else { store.launchAtLoginReadState = .failed }
        }
    }

    private func apply(_ status: LaunchAtLoginStatus) {
        if store.launchAtLoginStatus != status { store.launchAtLoginStatus = status }
        if store.launchAtLoginReadState != .available { store.launchAtLoginReadState = .available }
        if status.isEnabled, store.launchAtLoginRegistrationFailed {
            store.launchAtLoginRegistrationFailed = false
        }
    }

    /// The guide calls this when the user leaves the connect step.
    public func applyOnboardingChoiceIfNeeded() {
        guard !store.hasAppliedLaunchAtLoginOnboardingChoice else {
            refresh()
            return
        }
        store.markLaunchAtLoginOnboardingChoiceApplied()
        switch store.launchAtLoginPolicy.leaveConnectStepAction {
        case .register: register()
        case .unregister: unregister()
        }
    }

    /// Settings binds its toggle here. The store is updated from the system after the attempt.
    public func setEnabled(_ enabled: Bool) {
        if enabled { register() } else { unregister() }
    }

    public func openSystemSettings() {
        system.openSystemSettings()
    }

    private func register() {
        do {
            try system.register()
        } catch {
            // Some ad-hoc builds throw even though the item is already in place. Trust the status.
            store.launchAtLoginRegistrationFailed = !system.status.isEnabled
            refresh()
            return
        }
        store.launchAtLoginRegistrationFailed = false
        refresh()
    }

    private func unregister() {
        do {
            try system.unregister()
        } catch {
            // Turning off an item that was never on is not a failure.
            store.launchAtLoginRegistrationFailed = system.status.isEnabled
            refresh()
            return
        }
        store.launchAtLoginRegistrationFailed = false
        refresh()
    }
}
