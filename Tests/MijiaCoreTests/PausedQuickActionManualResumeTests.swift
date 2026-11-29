import Foundation
import KeychainTestSupport
import PreferencesTestSupport
import StateTestSupport
import Testing
@testable import MijiaCore

/// Audit follow-up of #389: the fail-safe that keeps a paused group bound to the HA server it lost
/// must not leave users without a way out. A pause marker written before #389 can have no scope at
/// all, so auto-resume never clears it; these tests pin the manual path next to that fail-safe.
@MainActor
@Suite(.timeLimit(.minutes(1)))
struct PausedQuickActionManualResumeTests {
    private static let haURL = "http://192.168.1.50:8123"
    private static let haToken = "ha-token-manual-resume"
    private static let light = SmartDevice(
        id: "ha-light", name: "Hall", roomId: "hall", roomName: "Hall",
        model: "ha.light", isOnline: true,
        kind: .light(LightSpec(entityId: "light.hall", isOn: true))
    )

    /// Seeds what a release before #389 persisted: a paused group with no scope, a device group
    /// preference that still lists its member, and a live HA snapshot so the member is available.
    private static func makeStore(
        defaults: InMemoryUserDefaults, pausedIDs: [String] = ["group:hall"]
    ) async throws -> HomeStore {
        let vault = CredentialVault(storage: MemoryVaultStorage().storage)
        defaults.set(haURL, forKey: "ha_server_url")
        defaults.set(HomeBackend.homeAssistant.rawValue, forKey: "home_backend")
        _ = KeychainHelper.saveToken(haToken, defaults: defaults, vault: vault)
        defaults.set(#"[{"id":"hall","name":"Hall"}]"#, forKey: "device_groups")
        defaults.set("{\"\(light.id)\":\"hall\"}", forKey: ViewPreferenceKeys.groupMap)
        defaults.set(pausedIDs, forKey: HomeStore.pausedQuickActionsKey)
        var snapshot = SynthesizedHome(devices: [light])
        snapshot.isInitialLoadComplete = true
        let store = HomeStore(provider: MockHomeProvider(snapshot: snapshot), credentialVault: vault, defaults: defaults)
        try await store.waitForTestSnapshot()
        store.toastAutoDismissInterval = nil
        return store
    }

    @Test("A group paused before #389 stays paused and stays listed for manual release")
    func legacyEmptyScopeGroupStaysPaused() async throws {
        let store = try await Self.makeStore(defaults: InMemoryUserDefaults())

        store.revalidatePausedItems()

        // Fail-safe first: no scope means no proof which HA server it was paused for.
        #expect(store.pausedQuickActionIDs.contains("group:hall"))
        #expect(store.pausedQuickActionRequiresManualResume("group:hall"))
        #expect(store.pausedQuickActionsRequiringManualResume.map(\.id) == ["group:hall"])
        #expect(store.pausedQuickActionsRequiringManualResume.first?.title == "Hall")
    }

    @Test("Manual resume releases a legacy group and clears its pause markers")
    func manualResumeClearsLegacyPause() async throws {
        let defaults = InMemoryUserDefaults()
        let store = try await Self.makeStore(defaults: defaults)
        #expect(store.pausedQuickActionRequiresManualResume("group:hall"))

        #expect(store.resumePausedQuickAction(id: "group:hall"))

        #expect(!store.pausedQuickActionIDs.contains("group:hall"))
        #expect(store.pausedQuickActionScopes["group:hall"] == nil)
        #expect(store.pausedQuickActionsRequiringManualResume.isEmpty)
        #expect(defaults.stringArray(forKey: HomeStore.pausedQuickActionsKey) == nil)
    }

    @Test("Manual resume keeps the pause while a group member is still unavailable")
    func manualResumeRefusesUnavailableMembers() async throws {
        let store = try await Self.makeStore(defaults: InMemoryUserDefaults())
        // Closing the light type hides the only member: the same availability rule auto-resume uses.
        let picked = Set(DeviceCategoryID.allCases).subtracting([.light])
        let preview = store.previewDeviceCategorySelection(picked)
        #expect(store.applyDeviceCategorySelection(
            picked, pauseConfirmed: true,
            expectedPauseItemKeys: preview.pauseItemKeys, expectedGeneration: preview.generation
        ) == .applied)

        #expect(!store.resumePausedQuickAction(id: "group:hall"))

        #expect(store.pausedQuickActionIDs.contains("group:hall"))
        #expect(store.toastNotice?.isError == true)
    }

    @Test("Manual resume clears a marker whose device group was deleted")
    func manualResumeClearsDeletedGroup() async throws {
        let defaults = InMemoryUserDefaults()
        let store = try await Self.makeStore(defaults: defaults)
        // The group was deleted after it was paused, so there is nothing left to check availability for.
        defaults.removeObject(forKey: "device_groups")
        defaults.removeObject(forKey: ViewPreferenceKeys.groupMap)
        #expect(store.pausedQuickActionRequiresManualResume("group:hall"))

        #expect(store.resumePausedQuickAction(id: "group:hall"))

        #expect(!store.pausedQuickActionIDs.contains("group:hall"))
        #expect(store.pausedQuickActionsRequiringManualResume.isEmpty)
        #expect(defaults.stringArray(forKey: HomeStore.pausedQuickActionsKey) == nil)
    }

    @Test("Manual resume clears a marker whose group lost every member")
    func manualResumeClearsEmptyGroup() async throws {
        let defaults = InMemoryUserDefaults()
        let store = try await Self.makeStore(defaults: defaults)
        // The group row survives with no members, so there is nothing left to check availability for.
        defaults.removeObject(forKey: ViewPreferenceKeys.groupMap)
        #expect(store.pausedQuickActionRequiresManualResume("group:hall"))

        #expect(store.resumePausedQuickAction(id: "group:hall"))

        #expect(!store.pausedQuickActionIDs.contains("group:hall"))
        #expect(store.pausedQuickActionsRequiringManualResume.isEmpty)
        #expect(defaults.stringArray(forKey: HomeStore.pausedQuickActionsKey) == nil)
    }

    @Test("Revalidation drops group markers that have nothing left to resume")
    func revalidationClearsStaleGroupMarkers() async throws {
        // A group deleted after it was paused and one that lost its last member leave the same marker:
        // stale bookkeeping the settings list would otherwise keep offering a Resume Now button for.
        let deletedDefaults = InMemoryUserDefaults()
        let deletedStore = try await Self.makeStore(defaults: deletedDefaults)
        deletedDefaults.removeObject(forKey: "device_groups")
        deletedDefaults.removeObject(forKey: ViewPreferenceKeys.groupMap)

        let emptiedDefaults = InMemoryUserDefaults()
        let emptiedStore = try await Self.makeStore(defaults: emptiedDefaults)
        emptiedDefaults.removeObject(forKey: ViewPreferenceKeys.groupMap)

        deletedStore.revalidatePausedItems()
        emptiedStore.revalidatePausedItems()

        #expect(deletedStore.pausedQuickActionIDs.isEmpty)
        #expect(emptiedStore.pausedQuickActionIDs.isEmpty)
        #expect(deletedDefaults.stringArray(forKey: HomeStore.pausedQuickActionsKey) == nil)
        #expect(emptiedDefaults.stringArray(forKey: HomeStore.pausedQuickActionsKey) == nil)
    }

    @Test("Revalidation keeps a group marker while the group store is unreadable")
    func revalidationKeepsMarkerOnUnreadableGroupStore() async throws {
        let defaults = InMemoryUserDefaults()
        let store = try await Self.makeStore(defaults: defaults)
        // Nothing proves the group is gone, so the marker stays until the user releases it.
        defaults.set("{not json", forKey: "device_groups")

        store.revalidatePausedItems()

        #expect(store.pausedQuickActionIDs.contains("group:hall"))
        #expect(store.pausedQuickActionRequiresManualResume("group:hall"))
    }

    @Test("Manual resume keeps a group marker while the group store is unreadable")
    func manualResumeRefusesCorruptGroupStore() async throws {
        let defaults = InMemoryUserDefaults()
        let store = try await Self.makeStore(defaults: defaults)
        // An unreadable store cannot prove the group is gone, so the missing group is not a deletion.
        defaults.set("{not json", forKey: "device_groups")

        #expect(!store.resumePausedQuickAction(id: "group:hall"))

        #expect(store.pausedQuickActionIDs.contains("group:hall"))
        #expect(store.toastNotice?.isError == true)
    }
}
