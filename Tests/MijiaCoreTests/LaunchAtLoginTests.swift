import Foundation
import Observation
import StateTestSupport
import Testing
@testable import MijiaCore

/// #281: the first-run guide turns launch-at-login on by default, upgraded installs get one
/// skippable checklist row, and Settings only shows what macOS actually reports.
@Suite(.timeLimit(.minutes(1)))
struct LaunchAtLoginTests {
    @MainActor
    final class FakeSystem: LaunchAtLoginSystem {
        var status: LaunchAtLoginStatus = .notRegistered
        var registerCalls = 0
        var unregisterCalls = 0
        var openSettingsCalls = 0
        var registerError: Error?
        var unregisterError: Error?

        func register() throws {
            registerCalls += 1
            if let registerError { throw registerError }
            status = .enabled
        }

        func unregister() throws {
            unregisterCalls += 1
            if let unregisterError { throw unregisterError }
            status = .notRegistered
        }

        func openSystemSettings() {
            openSettingsCalls += 1
        }
    }

    enum FakeError: Error {
        case rejected
    }

    @MainActor
    static func makeStore(_ name: String) -> HomeStore {
        HomeStore(
            provider: MockHomeProvider(snapshot: SynthesizedHome(devices: [], scenes: [])),
            defaultsSuiteName: "test.launchAtLogin.\(name).\(UUID().uuidString)"
        )
    }

    @Test("New users register when they leave the connect step unless they cleared the checkbox")
    @MainActor
    func leavingConnectStepAppliesTheCheckbox() {
        let system = FakeSystem()
        let checkedStore = Self.makeStore("checked")
        LaunchAtLoginCoordinator(system: system, store: checkedStore).applyOnboardingChoiceIfNeeded()
        #expect(system.registerCalls == 1)
        #expect(system.unregisterCalls == 0)
        #expect(checkedStore.hasAppliedLaunchAtLoginOnboardingChoice)
        #expect(checkedStore.launchAtLoginStatus == .enabled)

        let uncheckedSystem = FakeSystem()
        let uncheckedStore = Self.makeStore("unchecked")
        uncheckedStore.launchAtLoginOnboardingChoice = false
        LaunchAtLoginCoordinator(system: uncheckedSystem, store: uncheckedStore).applyOnboardingChoiceIfNeeded()
        #expect(uncheckedSystem.registerCalls == 0)
        #expect(uncheckedStore.hasAppliedLaunchAtLoginOnboardingChoice)
        #expect(uncheckedStore.launchAtLoginStatus == .notRegistered)
    }

    @Test("A registration failure turns into an inline hint instead of a thrown error")
    @MainActor
    func registrationFailureIsReportedInline() {
        let system = FakeSystem()
        system.registerError = FakeError.rejected
        let store = Self.makeStore("failure")

        LaunchAtLoginCoordinator(system: system, store: store).applyOnboardingChoiceIfNeeded()

        #expect(system.registerCalls == 1)
        #expect(store.launchAtLoginRegistrationFailed)
        #expect(store.launchAtLoginPolicy.needsManualApproval)
        #expect(!store.launchAtLoginPolicy.settingsToggleIsOn)
    }

    @Test("Settings follows the system after both successful and failed changes")
    @MainActor
    func settingsFollowsTheSystem() {
        let system = FakeSystem()
        system.status = .enabled
        let store = Self.makeStore("settings")
        let coordinator = LaunchAtLoginCoordinator(system: system, store: store)
        coordinator.refresh()
        #expect(store.launchAtLoginPolicy.settingsToggleIsOn)

        coordinator.setEnabled(false)
        #expect(system.unregisterCalls == 1)
        #expect(!store.launchAtLoginPolicy.settingsToggleIsOn)

        system.registerError = FakeError.rejected
        coordinator.setEnabled(true)
        #expect(system.registerCalls == 1)
        #expect(!store.launchAtLoginPolicy.settingsToggleIsOn)
        #expect(store.launchAtLoginPolicy.needsManualApproval)
    }

    @Test("The store persists the onboarding choice but never guesses the system state")
    @MainActor
    func storePersistsChoiceWithoutGuessingSystemState() {
        let suite = "test.launchAtLogin.persist.\(UUID().uuidString)"
        let mock = MockHomeProvider(snapshot: SynthesizedHome(devices: [], scenes: []))
        let first = HomeStore(provider: mock, defaultsSuiteName: suite)
        #expect(first.launchAtLoginOnboardingChoice)
        #expect(!first.hasAppliedLaunchAtLoginOnboardingChoice)
        #expect(first.launchAtLoginStatus == .notRegistered)

        first.launchAtLoginOnboardingChoice = false
        first.markLaunchAtLoginOnboardingChoiceApplied()
        first.launchAtLoginStatus = .enabled

        let second = HomeStore(provider: mock, defaultsSuiteName: suite)
        #expect(!second.launchAtLoginOnboardingChoice)
        #expect(second.hasAppliedLaunchAtLoginOnboardingChoice)
        #expect(second.launchAtLoginStatus == .notRegistered)
    }

    @Test("A real Mi login registers the default-checked launch at login")
    @MainActor
    func realMiLoginRegistersLaunchAtLogin() {
        let suite = "test.launchAtLogin.mi-login.\(UUID().uuidString)"
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
        let system = FakeSystem()
        let store = HomeStore(provider: MockHomeProvider(), defaultsSuiteName: suite)
        store.launchAtLoginSystem = system
        store.homeBackend = .xiaomiCloud
        store.completeMiLogin(MiSession(
            userId: "28100001",
            cUserId: "c",
            ssecurity: "s",
            serviceToken: "t",
            region: "cn"
        ))
        defer { store.logoutMiAccount() }

        #expect(system.registerCalls == 1)
        #expect(store.hasAppliedLaunchAtLoginOnboardingChoice)
        #expect(store.hasCompletedOnboarding)
        #expect(store.launchAtLoginStatus == .enabled)
    }

    @Test("A real Home Assistant connection registers the default-checked launch at login")
    @MainActor
    func realHAConnectionRegistersLaunchAtLogin() {
        let suite = "test.launchAtLogin.ha-connect.\(UUID().uuidString)"
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
        let system = FakeSystem()
        let store = HomeStore(provider: MockHomeProvider(), defaultsSuiteName: suite)
        store.launchAtLoginSystem = system

        store.updateConnection(serverURL: "http://127.0.0.1:1", token: "test-token")

        #expect(system.registerCalls == 1)
        #expect(store.hasAppliedLaunchAtLoginOnboardingChoice)
        #expect(store.hasCompletedOnboarding)
        #expect(store.launchAtLoginStatus == .enabled)
    }

    @Test("A real Mi login does not register after the checkbox was cleared")
    @MainActor
    func uncheckedRealMiLoginDoesNotRegister() {
        let suite = "test.launchAtLogin.mi-login-unchecked.\(UUID().uuidString)"
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
        let system = FakeSystem()
        let store = HomeStore(provider: MockHomeProvider(), defaultsSuiteName: suite)
        store.launchAtLoginSystem = system
        store.launchAtLoginOnboardingChoice = false

        store.completeMiLogin(MiSession(
            userId: "28100002",
            cUserId: "c",
            ssecurity: "s",
            serviceToken: "t",
            region: "cn"
        ))
        defer { store.logoutMiAccount() }

        #expect(system.registerCalls == 0)
        #expect(store.hasAppliedLaunchAtLoginOnboardingChoice)
        #expect(store.launchAtLoginStatus == .notRegistered)
    }

    @Test("A demo visit does not burn the one-shot onboarding choice")
    @MainActor
    func demoVisitDoesNotApplyLaunchAtLogin() {
        let suite = "test.launchAtLogin.demo.\(UUID().uuidString)"
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
        let system = FakeSystem()
        let store = HomeStore(provider: MockHomeProvider(), defaultsSuiteName: suite)
        store.launchAtLoginSystem = system

        store.switchBackend(.demo)
        #expect(store.hasConfiguredHomeSource)
        #expect(!store.hasAppliedLaunchAtLoginOnboardingChoice)
        #expect(system.registerCalls == 0)

        store.switchBackend(.xiaomiCloud)
        store.launchAtLoginOnboardingChoice = false
        store.completeMiLogin(MiSession(
            userId: "28100003",
            cUserId: "c",
            ssecurity: "s",
            serviceToken: "t",
            region: "cn"
        ))
        defer { store.logoutMiAccount() }

        #expect(system.registerCalls == 0)
        #expect(system.unregisterCalls == 1)
        #expect(!store.launchAtLoginStatus.isEnabled)
    }

    @Test("Closing an old install's checklist does not register by itself")
    @MainActor
    func oldInstallCompletionDoesNotRegister() {
        let system = FakeSystem()
        let store = Self.makeStore("old-completion")
        store.launchAtLoginSystem = system
        store.hasCompletedOnboarding = true

        store.completeOnboarding()

        #expect(system.registerCalls == 0)
        #expect(!store.hasAppliedLaunchAtLoginOnboardingChoice)
    }

    @Test("A failed onboarding registration stays visible after a relaunch")
    @MainActor
    func registrationFailurePersists() {
        let suite = "test.launchAtLogin.failure-persist.\(UUID().uuidString)"
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
        let mock = MockHomeProvider(snapshot: SynthesizedHome(devices: [], scenes: []))
        let system = FakeSystem()
        system.registerError = FakeError.rejected
        let first = HomeStore(provider: mock, defaultsSuiteName: suite)
        first.launchAtLoginSystem = system

        first.completeOnboarding()

        #expect(first.launchAtLoginRegistrationFailed)
        #expect(first.launchAtLoginPolicy.needsManualApproval)

        let second = HomeStore(provider: mock, defaultsSuiteName: suite)
        #expect(second.launchAtLoginRegistrationFailed)
        #expect(second.launchAtLoginPolicy.needsManualApproval)
    }

    /// Answers each background read only when the test says so; a main-actor `status` read is a bug.
    /// Pair it with `defer { system.close() }` so a failed wait never strands a read.
    @MainActor
    @Observable
    final class GatedSystem: LaunchAtLoginSystem {
        var systemState: LaunchAtLoginStatus = .notRegistered
        private(set) var blockingReads = 0
        private var waiters: [CheckedContinuation<LaunchAtLoginStatus, Never>] = []
        var pendingReads: Int { waiters.count }
        private(set) var startedReads = 0
        private(set) var finishedReads = 0
        private var isClosed = false

        var status: LaunchAtLoginStatus {
            blockingReads += 1
            return systemState
        }

        func readStatus() async -> LaunchAtLoginStatus {
            startedReads += 1
            defer { finishedReads += 1 }
            // Overlapping reads are the bug: answer at once so a test fails on the count, not by hanging.
            // The yield keeps a runaway read loop from starving the main actor, and with it the time limit.
            guard !isClosed, waiters.isEmpty else {
                await Task.yield()
                return systemState
            }
            return await withCheckedContinuation { waiters.append($0) }
        }

        func answer(with status: LaunchAtLoginStatus) throws {
            try #require(!waiters.isEmpty, "no read is waiting for an answer")
            waiters.removeFirst().resume(returning: status)
        }

        /// Lets every read finish, including later ones.
        func close() {
            isClosed = true
            let parked = waiters
            waiters.removeAll()
            for waiter in parked { waiter.resume(returning: systemState) }
        }

        func register() throws { systemState = .enabled }
        func unregister() throws { systemState = .notRegistered }
        func openSystemSettings() {}
    }

    /// A refresh the test can wait for with `awaitState`: awaiting `Task.value` ignores the time limit.
    @MainActor
    @Observable
    final class BackgroundRead {
        private(set) var isFinished = false

        init(_ system: GatedSystem, _ store: HomeStore) {
            Task {
                await LaunchAtLoginCoordinator(system: system, store: store).refreshInBackground()
                isFinished = true
            }
        }

        func waitUntilFinished() async throws {
            try await awaitState { isFinished }
        }
    }

    @MainActor
    private static func startRead(_ system: GatedSystem, _ store: HomeStore) async throws -> BackgroundRead {
        let expected = system.pendingReads + 1
        let read = BackgroundRead(system, store)
        try await awaitState { system.pendingReads >= expected }
        return read
    }

    @Test("Opening the panel reads the login item without blocking and publishes the answer")
    @MainActor
    func backgroundRefreshPublishesWithoutBlocking() async throws {
        let system = GatedSystem()
        defer { system.close() }
        let store = Self.makeStore("background")
        store.launchAtLoginRegistrationFailed = true

        let read = try await Self.startRead(system, store)
        #expect(store.launchAtLoginStatus == .notRegistered)
        try system.answer(with: .enabled)
        try await read.waitUntilFinished()

        #expect(store.launchAtLoginStatus == .enabled)
        #expect(!store.launchAtLoginRegistrationFailed)
        #expect(system.blockingReads == 0)
    }

    @Test("A timeout preserves the last status and a late reply cannot overwrite a successful retry")
    @MainActor
    func timeoutAllowsRetry() async throws {
        let store = Self.makeStore("timeout-retry")
        let slow = GatedSystem()
        defer { slow.close() }
        let coordinator = LaunchAtLoginCoordinator(system: slow, store: store)
        store.launchAtLoginStatus = .requiresApproval
        store.launchAtLoginRegistrationFailed = true
        store.launchAtLoginReader.timeout = .zero
        await coordinator.refreshInBackground()
        try await awaitState { slow.pendingReads == 1 }
        #expect(store.launchAtLoginReadState == .failed)
        #expect(store.launchAtLoginStatus == .requiresApproval)
        #expect(store.launchAtLoginRegistrationFailed)

        store.launchAtLoginReader.timeout = .seconds(5)
        let fresh = FakeSystem()
        fresh.status = .enabled
        await LaunchAtLoginCoordinator(system: fresh, store: store).refreshInBackground()
        #expect(store.launchAtLoginReadState == .available)
        #expect(store.launchAtLoginStatus == .enabled)
        try slow.answer(with: .notRegistered)
        try await awaitState { slow.finishedReads == 1 }
        #expect(store.launchAtLoginStatus == .enabled)
        #expect(!store.launchAtLoginRegistrationFailed)
    }

    @Test("Two stalled system calls bound retries until a slot is released")
    @MainActor
    func limitsTimedOutReads() async throws {
        let store = Self.makeStore("timeout-limit")
        let first = GatedSystem()
        let second = GatedSystem()
        defer { first.close(); second.close() }
        store.launchAtLoginReader.timeout = .zero
        for system in [first, second] {
            await LaunchAtLoginCoordinator(system: system, store: store).refreshInBackground()
            try await awaitState { system.pendingReads == 1 }
        }
        let coordinator = LaunchAtLoginCoordinator(system: second, store: store)
        for _ in 0..<50 { await coordinator.refreshInBackground() }
        #expect(second.startedReads == 1)
        #expect(store.launchAtLoginReadState == .failed)
        try first.answer(with: .enabled)
        try await awaitState { first.finishedReads == 1 }
        store.launchAtLoginReader.timeout = .seconds(5)
        await LaunchAtLoginCoordinator(system: FakeSystem(), store: store).refreshInBackground()
        #expect(store.launchAtLoginReadState == .available)
        #expect(store.launchAtLoginStatus == .notRegistered)
    }

    @Test("A background read overtaken by the Settings toggle is dropped")
    @MainActor
    func overtakenBackgroundRefreshIsDropped() async throws {
        let system = GatedSystem()
        defer { system.close() }
        let store = Self.makeStore("overtaken")

        let beforeToggle = try await Self.startRead(system, store)
        LaunchAtLoginCoordinator(system: system, store: store).setEnabled(true)
        #expect(store.launchAtLoginStatus == .enabled)
        try system.answer(with: .notRegistered)
        try await beforeToggle.waitUntilFinished()
        #expect(store.launchAtLoginStatus == .enabled, "the user's change outlives the older read")
    }

    @Test("Opening the panel repeatedly during a slow read runs one read at a time and ends on the newest state")
    @MainActor
    func repeatedBackgroundRefreshesShareOneFollowUpRead() async throws {
        let system = GatedSystem()
        defer { system.close() }
        let store = Self.makeStore("repeated")
        let coordinator = LaunchAtLoginCoordinator(system: system, store: store)

        let first = try await Self.startRead(system, store)
        for _ in 0..<50 { await coordinator.refreshInBackground() }
        try #require(system.startedReads == 1, "a slow service never holds more than one read")

        try system.answer(with: .enabled)
        try await awaitState { system.startedReads >= 2 }
        #expect(store.launchAtLoginStatus == .notRegistered, "an answer older than the last open is dropped")
        try #require(system.pendingReads == 1)

        // The follow-up can be overtaken too, and then it earns exactly one more read.
        await coordinator.refreshInBackground()
        try system.answer(with: .enabled)
        try await awaitState { system.startedReads >= 3 }
        try system.answer(with: .requiresApproval)
        try await first.waitUntilFinished()
        #expect(store.launchAtLoginStatus == .requiresApproval)
        #expect(system.startedReads == 3)

        let next = try await Self.startRead(system, store)
        try system.answer(with: .notFound)
        try await next.waitUntilFinished()
        #expect(store.launchAtLoginStatus == .notFound, "a later open reads again")
        #expect(system.blockingReads == 0)
    }

    @Test("The Settings toggle answers for every open before it, so no follow-up read is owed")
    @MainActor
    func settingsChangeCancelsTheFollowUpRead() async throws {
        let system = GatedSystem()
        defer { system.close() }
        let store = Self.makeStore("toggle-during-read")
        let coordinator = LaunchAtLoginCoordinator(system: system, store: store)

        let read = try await Self.startRead(system, store)
        await coordinator.refreshInBackground()
        coordinator.setEnabled(true)
        try system.answer(with: .notRegistered)
        try await read.waitUntilFinished()
        #expect(store.launchAtLoginStatus == .enabled)
        #expect(system.startedReads == 1)
    }
}
