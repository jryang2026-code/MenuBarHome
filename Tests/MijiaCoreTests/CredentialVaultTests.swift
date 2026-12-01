import Foundation
import Security
import Testing
import KeychainTestSupport
@testable import MijiaCore

/// In-memory stand-in for the per-account Keychain items written by releases up to 1.1.0.
final class MemoryLegacyItems: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [String: Data]
    private var unreadable: Set<String>
    private(set) var deleted: [String] = []

    init(_ items: [String: Data], unreadable: Set<String> = []) {
        self.items = items
        self.unreadable = unreadable
    }

    var remaining: [String: Data] { lock.withLock { items } }
    var deletedAccounts: [String] { lock.withLock { deleted } }

    func allow(_ account: String) {
        lock.withLock { _ = unreadable.remove(account) }
    }

    var legacy: CredentialVault.LegacyItems {
        CredentialVault.LegacyItems(
            accounts: { [self] in lock.withLock { items.keys.sorted() } },
            read: { [self] account in lock.withLock { unreadable.contains(account) ? nil : items[account] } },
            delete: { [self] account in
                lock.withLock {
                    items[account] = nil
                    deleted.append(account)
                }
            }
        )
    }
}

/// #16: every credential sits in one Keychain item that is read once per process, so an upgrade signed with the
/// free self-signed certificate asks macOS at most once instead of once per read of every credential.
struct CredentialVaultTests {
    @Test("Credentials are read from the Keychain once per process, however often they are used")
    func readsTheKeychainOnce() throws {
        let seeded = try #require(CredentialVault.encode(["ha": Data("t".utf8), "mi": Data("s".utf8)]))
        let storage = MemoryVaultStorage(blob: seeded)
        let vault = CredentialVault(storage: storage.storage)

        for _ in 0..<20 {
            #expect(vault.data(for: "ha") == Data("t".utf8))
            #expect(vault.data(for: "mi") == Data("s".utf8))
            #expect(vault.lookup("absent") == .missing)
        }
        #expect(storage.reads == 1)
        #expect(vault.isLoaded)
    }

    @Test("Saving the value that is already stored does not touch the Keychain")
    func unchangedSaveSkipsWrite() throws {
        let storage = MemoryVaultStorage()
        let vault = CredentialVault(storage: storage.storage)
        try #require(vault.set(Data("v".utf8), for: "a"))
        #expect(storage.writes == 1)
        #expect(vault.set(Data("v".utf8), for: "a"))
        #expect(vault.set(nil, for: "never-saved"))
        #expect(storage.writes == 1)
    }

    @Test("All accounts share one item and survive each other's writes")
    func accountsShareOneItem() throws {
        let storage = MemoryVaultStorage()
        let vault = CredentialVault(storage: storage.storage)
        try #require(vault.set(Data("token".utf8), for: "ha_access_token"))
        try #require(vault.set(Data("key".utf8), for: "lg_webos_client_key"))
        try #require(vault.set(nil, for: "ha_access_token"))

        #expect(storage.storedItems == ["lg_webos_client_key": Data("key".utf8)])
        // A second process sees exactly what the first one stored.
        let relaunched = CredentialVault(storage: storage.storage)
        #expect(relaunched.data(for: "lg_webos_client_key") == Data("key".utf8))
        #expect(relaunched.lookup("ha_access_token") == .missing)
    }

    @Test("An unreadable vault reads as signed out, is not re-prompted on reads, and is never overwritten")
    func unreadableVaultIsNeverOverwritten() throws {
        let seeded = try #require(CredentialVault.encode(["ha": Data("t".utf8)]))
        let storage = MemoryVaultStorage(blob: seeded)
        storage.readResult = .unavailable
        let vault = CredentialVault(storage: storage.storage)

        #expect(vault.lookup("ha") == .unavailable)
        #expect(vault.data(for: "ha") == nil)
        #expect(storage.reads == 1, "a declined prompt must not be followed by another one on the next read")
        #expect(!vault.isLoaded)

        // A save retries the read once, and still refuses to replace credentials it could not read.
        #expect(!vault.set(Data("new".utf8), for: "other"))
        #expect(!vault.insertIfMissing(Data("legacy".utf8), for: "other"))
        #expect(storage.writes == 0)
        #expect(storage.rawBlob == seeded)

        // Once the user allows access, a save goes through and keeps the existing credentials.
        storage.readResult = nil
        #expect(vault.set(Data("new".utf8), for: "other"))
        #expect(storage.storedItems == ["ha": Data("t".utf8), "other": Data("new".utf8)])
    }

    @Test("A vault that cannot be decoded is treated as unreadable rather than replaced")
    func undecodableVaultIsKept() {
        let garbage = Data("not-a-vault".utf8)
        let storage = MemoryVaultStorage(blob: garbage)
        let vault = CredentialVault(storage: storage.storage)
        #expect(vault.lookup("ha") == .unavailable)
        #expect(!vault.set(Data("x".utf8), for: "ha"))
        #expect(storage.rawBlob == garbage)
    }

    @Test("1.1.0 per-account items move into the vault and are deleted only after it is written")
    func adoptsLegacyItems() {
        let storage = MemoryVaultStorage()
        let legacy = MemoryLegacyItems(["ha_access_token": Data("t".utf8), "mi_session": Data("s".utf8)])
        let vault = CredentialVault(storage: storage.storage, legacy: legacy.legacy)

        #expect(vault.data(for: "ha_access_token") == Data("t".utf8))
        #expect(storage.storedItems == ["ha_access_token": Data("t".utf8), "mi_session": Data("s".utf8)])
        #expect(legacy.remaining.isEmpty)

        // The next launch reads only the vault.
        let relaunched = CredentialVault(storage: storage.storage, legacy: MemoryLegacyItems([:]).legacy)
        #expect(relaunched.data(for: "mi_session") == Data("s".utf8))
    }

    @Test("Old items stay in place when the vault cannot be written")
    func legacyItemsSurviveFailedVaultWrite() {
        let storage = MemoryVaultStorage()
        storage.writeSucceeds = false
        let legacy = MemoryLegacyItems(["ha_access_token": Data("t".utf8)])
        let vault = CredentialVault(storage: storage.storage, legacy: legacy.legacy)

        #expect(vault.data(for: "ha_access_token") == Data("t".utf8), "the session still works from memory")
        #expect(legacy.deletedAccounts.isEmpty)
        #expect(legacy.remaining == ["ha_access_token": Data("t".utf8)])
    }

    @Test("When one old item cannot be read, it stays unavailable and blocks partial writes until readable")
    func partialLegacyReadRetriesLater() {
        let storage = MemoryVaultStorage()
        let legacy = MemoryLegacyItems(
            ["ha_access_token": Data("t".utf8), "mi_session": Data("s".utf8)],
            unreadable: ["mi_session"]
        )
        let vault = CredentialVault(storage: storage.storage, legacy: legacy.legacy)

        #expect(vault.data(for: "ha_access_token") == Data("t".utf8))
        #expect(vault.lookup("mi_session") == .unavailable)
        #expect(vault.lookup("absent") == .missing)
        #expect(!vault.isLoaded)
        #expect(!vault.set(Data("override".utf8), for: "mi_session"))
        #expect(!vault.set(Data("new".utf8), for: "other"))
        #expect(storage.rawBlob == nil)
        #expect(legacy.deletedAccounts.isEmpty)

        // Once the declined legacy item is allowed, a save completes migration and removes old items.
        legacy.allow("mi_session")
        #expect(vault.set(Data("new".utf8), for: "other"))
        #expect(vault.isLoaded)
        #expect(vault.data(for: "mi_session") == Data("s".utf8))
        #expect(storage.storedItems == [
            "ha_access_token": Data("t".utf8),
            "mi_session": Data("s".utf8),
            "other": Data("new".utf8)
        ])
        #expect(legacy.remaining.isEmpty)
    }

    @Test("Keychain storage updates in place and keeps the old value when the update is refused")
    func keychainStorageKeepsValueOnRefusedUpdate() throws {
        let storage = CredentialVault.Storage.keychainItem(
            service: "test", account: "test",
            updateItem: { _, _ in errSecInteractionNotAllowed },
            addItem: { _ in
                Issue.record("a refused update must never fall back to adding an item")
                return errSecSuccess
            }
        )
        #expect(!storage.write(Data("replacement".utf8)))
    }

    @Test("A read-only recovery and explicit lookup preserve legacy slots until a successful write")
    func recoveredLegacySlotsSurviveUntilMutationCommits() {
        let storage = MemoryVaultStorage()
        let original = Data("old-token".utf8)
        let legacy = MemoryLegacyItems([KeychainHelper.tokenAccount: original])
        let vault = CredentialVault(storage: storage.storage, legacy: legacy.legacy)

        #expect(vault.reloadForIdentityRecovery())
        #expect(vault.lookup(KeychainHelper.tokenAccount, retryingUnavailable: true) == .value(original))
        #expect(storage.writes == 0 && legacy.deletedAccounts.isEmpty)
        #expect(vault.mutateSlot(KeychainHelper.tokenAccount) { _ in .keep } == .unchanged)

        storage.writeSucceeds = false
        #expect(vault.mutateSlot(KeychainHelper.tokenAccount) { _ in .replace(nil) } == .writeFailed)
        #expect(legacy.remaining[KeychainHelper.tokenAccount] == original)
        storage.writeSucceeds = true
        #expect(vault.mutateSlot(KeychainHelper.tokenAccount) { _ in .replace(nil) } == .updated)
        #expect(storage.storedItems == [:] && legacy.remaining.isEmpty)
        #expect(vault.lookup(KeychainHelper.tokenAccount) == .missing)
    }

    @Test("Bulk removal re-reads storage fresh so entries added after cache build survive and cache refreshes")
    func removeAccountsPreservesConcurrentBackingStoreWrites() throws {
        let seeded = try #require(CredentialVault.encode([
            "ha_access_token": Data("old-ha".utf8),
            "assistant_api_key": Data("retired".utf8),
        ]))
        let storage = MemoryVaultStorage(blob: seeded)
        let vault = CredentialVault(storage: storage.storage)
        #expect(vault.lookup("ha_access_token") == .value(Data("old-ha".utf8)))
        #expect(storage.reads == 1)

        // Simulate another app process writing new credentials after this process built its cache.
        let otherProcess = CredentialVault(storage: storage.storage)
        try #require(otherProcess.setAll([
            "ha_access_token": Data("new-ha".utf8),
            "mi_session_x": Data("new-mi".utf8),
        ]))
        let readsBeforeCleanup = storage.reads
        let writesBeforeCleanup = storage.writes

        let outcome = vault.removeAccounts(matching: UpgradeCleanup150.isRetiredVaultAccount)
        #expect(outcome == .updated(1))
        #expect(storage.reads == readsBeforeCleanup + 1)
        #expect(storage.writes == writesBeforeCleanup + 1)
        #expect(storage.storedItems == [
            "ha_access_token": Data("new-ha".utf8),
            "mi_session_x": Data("new-mi".utf8),
        ])
        // In-process cache reflects the written fresh dictionary without another Keychain read.
        #expect(vault.lookup("ha_access_token") == .value(Data("new-ha".utf8)))
        #expect(vault.lookup("mi_session_x") == .value(Data("new-mi".utf8)))
        #expect(vault.lookup("assistant_api_key") == .missing)
        #expect(storage.reads == readsBeforeCleanup + 1)
    }

    @Test("Bulk removal aborts without writing when fresh read is unavailable or undecodable")
    func removeAccountsAbortsOnUnreadableOrUndecodableFreshRead() throws {
        let seeded = try #require(CredentialVault.encode([
            "ha_access_token": Data("ha".utf8),
            "assistant_api_key": Data("retired".utf8),
        ]))
        let cases: [CredentialVault.Storage.ReadResult] = [
            .unavailable,
            .found(Data("not-a-vault".utf8)),
            .found(Data(#"{"version":2,"items":{}}"#.utf8)),
        ]
        for freshFailure in cases {
            let storage = MemoryVaultStorage(blob: seeded)
            let vault = CredentialVault(storage: storage.storage)
            #expect(vault.lookup("ha_access_token") == .value(Data("ha".utf8)))

            storage.readResult = freshFailure
            #expect(vault.removeAccounts(matching: UpgradeCleanup150.isRetiredVaultAccount) == .unavailable)
            #expect(storage.writes == 0)
            #expect(storage.rawBlob == seeded)
        }
    }

    @Test("Bulk removal skips writing when no accounts match in fresh storage")
    func removeAccountsSkipsWriteWhenNothingMatches() throws {
        let protected = [
            "ha_access_token": Data("ha".utf8),
            "mi_session_x": Data("mi".utf8),
        ]
        let protectedBlob = try #require(CredentialVault.encode(protected))
        let storage = MemoryVaultStorage(blob: protectedBlob)
        let vault = CredentialVault(storage: storage.storage)
        #expect(vault.lookup("ha_access_token") == .value(Data("ha".utf8)))

        #expect(vault.removeAccounts(matching: UpgradeCleanup150.isRetiredVaultAccount) == .unchanged)
        #expect(storage.writes == 0)
        #expect(storage.storedItems == protected)

        // Even if the stale cache still had a retired key, skip writing when fresh storage already dropped it.
        let staleSeeded = try #require(CredentialVault.encode([
            "ha_access_token": Data("ha".utf8),
            "assistant_api_key": Data("retired".utf8),
        ]))
        let staleStorage = MemoryVaultStorage(blob: staleSeeded)
        let staleVault = CredentialVault(storage: staleStorage.storage)
        #expect(staleVault.lookup("assistant_api_key") == .value(Data("retired".utf8)))

        let otherProcess = CredentialVault(storage: staleStorage.storage)
        try #require(otherProcess.setAll(["assistant_api_key": nil, "mi_session_x": Data("mi".utf8)]))
        let writesBeforeCleanup = staleStorage.writes

        #expect(staleVault.removeAccounts(matching: UpgradeCleanup150.isRetiredVaultAccount) == .unchanged)
        #expect(staleStorage.writes == writesBeforeCleanup)
        #expect(staleVault.lookup("mi_session_x") == .value(Data("mi".utf8)))
        #expect(staleVault.lookup("assistant_api_key") == .missing)
    }

    @Test("setAll merges over fresh storage so concurrent updates from another vault survive")
    func setAllPreservesConcurrentWritesFromAnotherVault() throws {
        let seeded = try #require(CredentialVault.encode([
            "ha_access_token": Data("t1".utf8),
            "mi_session": Data("s1".utf8),
        ]))
        let storage = MemoryVaultStorage(blob: seeded)
        let vaultA = CredentialVault(storage: storage.storage)
        let vaultB = CredentialVault(storage: storage.storage)

        #expect(vaultA.lookup("ha_access_token") == .value(Data("t1".utf8)))
        #expect(vaultB.setAll(["ha_access_token": Data("t2".utf8)]))

        #expect(vaultA.setAll(["mi_session": Data("s2".utf8)]))
        #expect(storage.storedItems == [
            "ha_access_token": Data("t2".utf8),
            "mi_session": Data("s2".utf8),
        ])
        #expect(vaultA.lookup("ha_access_token") == .value(Data("t2".utf8)))
        #expect(vaultA.lookup("mi_session") == .value(Data("s2".utf8)))
    }

    @Test("setAll does not resurrect a token cleared by another vault or removed from storage")
    func setAllDoesNotResurrectTokenClearedByAnotherVault() throws {
        let seeded = try #require(CredentialVault.encode([
            "ha_access_token": Data("t1".utf8),
        ]))
        let storage = MemoryVaultStorage(blob: seeded)
        let vaultA = CredentialVault(storage: storage.storage)
        let vaultB = CredentialVault(storage: storage.storage)

        // Vault B caches the old token before A clears it.
        #expect(vaultB.lookup("ha_access_token") == .value(Data("t1".utf8)))
        #expect(vaultA.setAll(["ha_access_token": nil]))

        #expect(vaultB.setAll(["mi_session": Data("s1".utf8)]))
        #expect(storage.storedItems == ["mi_session": Data("s1".utf8)])
        #expect(vaultB.lookup("ha_access_token") == .missing)
        #expect(vaultB.lookup("mi_session") == .value(Data("s1".utf8)))

        // When the backing item itself disappears (.notFound) after load, a stale write starts from empty.
        let disappearingStorage = MemoryVaultStorage(blob: seeded)
        let staleVault = CredentialVault(storage: disappearingStorage.storage)
        #expect(staleVault.lookup("ha_access_token") == .value(Data("t1".utf8)))
        disappearingStorage.readResult = .notFound
        #expect(staleVault.setAll(["mi_session": Data("s2".utf8)]))
        #expect(disappearingStorage.storedItems == ["mi_session": Data("s2".utf8)])
        #expect(staleVault.lookup("ha_access_token") == .missing)
    }

    @Test("setAll skips writing and refreshes in-memory state when unchanged relative to fresh storage")
    func setAllSkipsWriteAndRefreshesMemoryWhenUnchangedRelativeToFreshRead() throws {
        let seeded = try #require(CredentialVault.encode([
            "ha_access_token": Data("t1".utf8),
        ]))
        let storage = MemoryVaultStorage(blob: seeded)
        let vaultA = CredentialVault(storage: storage.storage)
        let vaultB = CredentialVault(storage: storage.storage)

        #expect(vaultA.lookup("ha_access_token") == .value(Data("t1".utf8)))
        #expect(vaultB.setAll([
            "ha_access_token": Data("t2".utf8),
            "mi_session": Data("s1".utf8),
        ]))
        let readsBefore = storage.reads
        let writesBefore = storage.writes

        #expect(vaultA.setAll(["ha_access_token": Data("t2".utf8)]))
        #expect(storage.writes == writesBefore)
        #expect(storage.reads == readsBefore + 1)
        #expect(vaultA.lookup("ha_access_token") == .value(Data("t2".utf8)))
        #expect(vaultA.lookup("mi_session") == .value(Data("s1".utf8)))
        #expect(storage.reads == readsBefore + 1)
    }

    @Test("Stale setAll and insertIfMissing fail closed when fresh storage is unavailable or corrupt")
    func staleWriteFailsClosedWhenStorageBecomesUnavailableOrCorrupt() throws {
        let seeded = try #require(CredentialVault.encode([
            "ha_access_token": Data("t1".utf8),
        ]))
        let failures: [CredentialVault.Storage.ReadResult] = [
            .unavailable,
            .found(Data("not-a-vault".utf8)),
            .found(Data(#"{"version":2,"items":{}}"#.utf8)),
        ]
        for failure in failures {
            let setStorage = MemoryVaultStorage(blob: seeded)
            let setLegacy = MemoryLegacyItems(["legacy_account": Data("old".utf8)])
            let setVault = CredentialVault(storage: setStorage.storage, legacy: setLegacy.legacy)
            #expect(setVault.lookup("ha_access_token") == .value(Data("t1".utf8)))
            #expect(setVault.isLoaded)

            setStorage.readResult = failure
            #expect(!setVault.setAll(["mi_session": Data("s1".utf8)]))
            #expect(!setVault.isLoaded)
            #expect(setVault.lookup("ha_access_token") == .unavailable)
            #expect(setStorage.writes == 0)
            #expect(setStorage.rawBlob == seeded)
            #expect(setLegacy.deletedAccounts.isEmpty)

            let insertStorage = MemoryVaultStorage(blob: seeded)
            let insertLegacy = MemoryLegacyItems(["legacy_account": Data("old".utf8)])
            let insertVault = CredentialVault(storage: insertStorage.storage, legacy: insertLegacy.legacy)
            #expect(insertVault.lookup("ha_access_token") == .value(Data("t1".utf8)))
            #expect(insertVault.isLoaded)

            insertStorage.readResult = failure
            #expect(!insertVault.insertIfMissing(Data("s1".utf8), for: "mi_session"))
            #expect(!insertVault.isLoaded)
            #expect(insertVault.lookup("ha_access_token") == .unavailable)
            #expect(insertStorage.writes == 0)
            #expect(insertStorage.rawBlob == seeded)
            #expect(insertLegacy.deletedAccounts.isEmpty)
        }
    }

    @Test("insertIfMissing checks fresh storage before inserting and refreshes in-memory state")
    func insertIfMissingDecidesAgainstFreshStorage() throws {
        let seeded = try #require(CredentialVault.encode(["other": Data("o".utf8)]))
        let storage = MemoryVaultStorage(blob: seeded)
        let vaultA = CredentialVault(storage: storage.storage)
        let vaultB = CredentialVault(storage: storage.storage)

        // Vault B caches a snapshot where key "k" is missing before A inserts it.
        #expect(vaultB.lookup("k") == .missing)
        #expect(vaultA.insertIfMissing(Data("from-a".utf8), for: "k"))
        let readsBefore = storage.reads
        let writesBefore = storage.writes

        #expect(vaultB.insertIfMissing(Data("from-b".utf8), for: "k"))
        #expect(storage.writes == writesBefore)
        #expect(storage.reads == readsBefore + 1)
        #expect(storage.storedItems == [
            "other": Data("o".utf8),
            "k": Data("from-a".utf8),
        ])
        #expect(vaultB.lookup("k") == .value(Data("from-a".utf8)))
        #expect(storage.reads == readsBefore + 1)

        // Symmetric case: vault C remembers "k" as present, A removes it and adds "n"; C inserts against fresh storage.
        let vaultC = CredentialVault(storage: storage.storage)
        #expect(vaultC.lookup("k") == .value(Data("from-a".utf8)))
        #expect(vaultA.setAll(["k": nil, "n": Data("from-a-2".utf8)]))

        #expect(vaultC.insertIfMissing(Data("from-c".utf8), for: "k"))
        #expect(storage.storedItems == [
            "other": Data("o".utf8),
            "k": Data("from-c".utf8),
            "n": Data("from-a-2".utf8),
        ])
        #expect(vaultC.lookup("k") == .value(Data("from-c".utf8)))
        #expect(vaultC.lookup("n") == .value(Data("from-a-2".utf8)))
    }

    @Test("Failed legacy adoption write preserves legacy items until a subsequent setAll commits")
    func failedLegacyAdoptionWritePreservesLegacyAcrossSetAll() {
        let storage = MemoryVaultStorage()
        storage.writeSucceeds = false
        let initialLegacy = [
            "ha_access_token": Data("t".utf8),
            "mi_session": Data("s".utf8),
        ]
        let legacy = MemoryLegacyItems(initialLegacy)
        let vault = CredentialVault(storage: storage.storage, legacy: legacy.legacy)

        #expect(vault.lookup("ha_access_token") == .value(Data("t".utf8)))
        #expect(vault.lookup("mi_session") == .value(Data("s".utf8)))
        #expect(!vault.isLoaded)
        #expect(storage.rawBlob == nil)
        #expect(legacy.deletedAccounts.isEmpty)

        // A second failing write loses nothing and deletes no legacy items.
        #expect(!vault.setAll(["assistant": Data("x".utf8)]))
        #expect(storage.rawBlob == nil)
        #expect(legacy.deletedAccounts.isEmpty)
        #expect(legacy.remaining == initialLegacy)
        #expect(vault.lookup("ha_access_token") == .value(Data("t".utf8)))
        #expect(vault.lookup("mi_session") == .value(Data("s".utf8)))

        storage.writeSucceeds = true
        #expect(vault.setAll(["assistant": Data("x".utf8)]))
        #expect(vault.isLoaded)
        #expect(storage.storedItems == [
            "ha_access_token": Data("t".utf8),
            "mi_session": Data("s".utf8),
            "assistant": Data("x".utf8),
        ])
        #expect(legacy.remaining.isEmpty)
        #expect(Set(legacy.deletedAccounts) == Set(initialLegacy.keys))
    }

    @Test("Failed legacy adoption write preserves legacy items until a subsequent insertIfMissing commits")
    func failedLegacyAdoptionWritePreservesLegacyAcrossInsertIfMissing() {
        let storage = MemoryVaultStorage()
        storage.writeSucceeds = false
        let initialLegacy = [
            "ha_access_token": Data("t".utf8),
            "mi_session": Data("s".utf8),
        ]
        let legacy = MemoryLegacyItems(initialLegacy)
        let vault = CredentialVault(storage: storage.storage, legacy: legacy.legacy)

        #expect(vault.lookup("ha_access_token") == .value(Data("t".utf8)))
        #expect(vault.lookup("mi_session") == .value(Data("s".utf8)))
        #expect(!vault.isLoaded)

        // A second failing write loses nothing and deletes no legacy items.
        #expect(!vault.insertIfMissing(Data("x".utf8), for: "assistant"))
        #expect(storage.rawBlob == nil)
        #expect(legacy.deletedAccounts.isEmpty)
        #expect(legacy.remaining == initialLegacy)
        #expect(vault.lookup("ha_access_token") == .value(Data("t".utf8)))
        #expect(vault.lookup("mi_session") == .value(Data("s".utf8)))

        storage.writeSucceeds = true
        // A no-op insert for an already-present legacy key keeps pending legacy adoption intact.
        #expect(vault.insertIfMissing(Data("other".utf8), for: "ha_access_token"))
        #expect(storage.rawBlob == nil)
        #expect(legacy.deletedAccounts.isEmpty)
        #expect(!vault.isLoaded)

        #expect(vault.insertIfMissing(Data("x".utf8), for: "assistant"))
        #expect(vault.isLoaded)
        #expect(storage.storedItems == [
            "ha_access_token": Data("t".utf8),
            "mi_session": Data("s".utf8),
            "assistant": Data("x".utf8),
        ])
        #expect(legacy.remaining.isEmpty)
        #expect(Set(legacy.deletedAccounts) == Set(initialLegacy.keys))
    }

    @Test("Failed legacy adoption write preserves legacy items until a subsequent mutateSlot commits")
    func failedLegacyAdoptionWritePreservesLegacyAcrossMutateSlot() {
        let storage = MemoryVaultStorage()
        storage.writeSucceeds = false
        let initialLegacy = [
            "ha_access_token": Data("t".utf8),
            "mi_session": Data("s".utf8),
        ]
        let legacy = MemoryLegacyItems(initialLegacy)
        let vault = CredentialVault(storage: storage.storage, legacy: legacy.legacy)

        #expect(vault.lookup("ha_access_token") == .value(Data("t".utf8)))
        #expect(vault.lookup("mi_session") == .value(Data("s".utf8)))
        #expect(!vault.isLoaded)

        // A second failing write loses nothing and deletes no legacy items.
        #expect(vault.mutateSlot("assistant") { _ in .replace(Data("x".utf8)) } == .writeFailed)
        #expect(storage.rawBlob == nil)
        #expect(legacy.deletedAccounts.isEmpty)
        #expect(legacy.remaining == initialLegacy)
        #expect(vault.lookup("ha_access_token") == .value(Data("t".utf8)))
        #expect(vault.lookup("mi_session") == .value(Data("s".utf8)))

        storage.writeSucceeds = true
        // `.keep` leaves pending legacy adoption intact until a real write commits.
        #expect(vault.mutateSlot("ha_access_token") { _ in .keep } == .unchanged)
        #expect(storage.rawBlob == nil)
        #expect(legacy.deletedAccounts.isEmpty)
        #expect(!vault.isLoaded)

        #expect(vault.mutateSlot("assistant") { _ in .replace(Data("x".utf8)) } == .updated)
        #expect(vault.isLoaded)
        #expect(storage.storedItems == [
            "ha_access_token": Data("t".utf8),
            "mi_session": Data("s".utf8),
            "assistant": Data("x".utf8),
        ])
        #expect(legacy.remaining.isEmpty)
        #expect(Set(legacy.deletedAccounts) == Set(initialLegacy.keys))
    }

    @Test("Pending legacy adoption yields to a vault another instance wrote", arguments: 0..<3)
    func pendingLegacyAdoptionMergesOverVaultWrittenByAnotherInstance(write: Int) throws {
        let storage = MemoryVaultStorage()
        storage.writeSucceeds = false
        let legacy = MemoryLegacyItems(["ha_access_token": Data("old".utf8)])
        let stale = CredentialVault(storage: storage.storage, legacy: legacy.legacy)
        #expect(stale.lookup("ha_access_token") == .value(Data("old".utf8)))

        storage.writeSucceeds = true
        let other = CredentialVault(storage: storage.storage, legacy: legacy.legacy)
        try #require(other.setAll(["ha_access_token": Data("new".utf8), "other": Data("keep".utf8)]))

        switch write {
        case 0: #expect(stale.setAll(["assistant": Data("x".utf8)]))
        case 1: #expect(stale.insertIfMissing(Data("x".utf8), for: "assistant"))
        default: #expect(stale.mutateSlot("assistant") { _ in .replace(Data("x".utf8)) } == .updated)
        }
        #expect(storage.storedItems == [
            "ha_access_token": Data("new".utf8),
            "other": Data("keep".utf8),
            "assistant": Data("x".utf8),
        ])
        #expect(stale.lookup("ha_access_token") == .value(Data("new".utf8)))
    }

    @Test("Pending legacy adoption writes and deletes nothing while the vault cannot be read")
    func pendingLegacyAdoptionFailsClosedWhenVaultIsUnreadable() {
        for failure in [CredentialVault.Storage.ReadResult.unavailable, .found(Data("not-a-vault".utf8))] {
            let storage = MemoryVaultStorage()
            storage.writeSucceeds = false
            let legacy = MemoryLegacyItems(["ha_access_token": Data("old".utf8)])
            let vault = CredentialVault(storage: storage.storage, legacy: legacy.legacy)
            #expect(vault.lookup("ha_access_token") == .value(Data("old".utf8)))

            storage.writeSucceeds = true
            storage.readResult = failure
            #expect(!vault.setAll(["assistant": Data("x".utf8)]))
            #expect(!vault.insertIfMissing(Data("x".utf8), for: "assistant"))
            #expect(vault.mutateSlot("assistant") { _ in .replace(Data("x".utf8)) } == .unavailable)
            #expect(storage.rawBlob == nil)
            #expect(legacy.deletedAccounts.isEmpty)
        }
    }
}
