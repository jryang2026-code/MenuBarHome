import Foundation
import KeychainTestSupport
import PreferencesTestSupport
import Testing
@testable import MijiaCore

private final class FakeProcessControl: @unchecked Sendable {
    private let lock = NSLock()
    var inspections: [Int32: UpgradeCleanup150.ProcessInspection] = [:]
    var scannedByDirName: [String: [UpgradeCleanup150.ProcessSnapshot]]? = [:]
    var terminateSucceeds = true
    var onTerminate: (@Sendable (Int32) -> Void)?
    private(set) var terminatedPIDs: [Int32] = []

    var control: UpgradeCleanup150.ProcessControl {
        UpgradeCleanup150.ProcessControl(
            inspect: { [self] pid in lock.withLock { inspections[pid] ?? .notRunning } },
            listOwnedProcessesInDirectory: { [self] dir, _ in
                lock.withLock { scannedByDirName?[dir.lastPathComponent] ?? (scannedByDirName == nil ? nil : []) }
            },
            terminate: { [self] pid, checkOwnership in
                switch checkOwnership() {
                case .gone: return true
                case .unverifiable: return false
                case .owned: break
                }
                let hook = lock.withLock { onTerminate }
                hook?(pid)
                return lock.withLock {
                    terminatedPIDs.append(pid)
                    if terminateSucceeds { inspections[pid] = .notRunning }
                    return terminateSucceeds
                }
            }
        )
    }
}

private final class CounterBox: @unchecked Sendable {
    private let lock = NSLock()
    private var _count = 0
    var nextResult = true
    var count: Int { lock.withLock { _count } }
    func tick() -> Bool { lock.withLock { _count += 1; return nextResult } }
}

private final class CheckedLegacyItems: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [String: Data]
    var failDeletes: Set<String>
    init(_ items: [String: Data], failDeletes: Set<String> = []) { self.items = items; self.failDeletes = failDeletes }
    var remaining: [String: Data] { lock.withLock { items } }
    func clearFailures() { lock.withLock { failDeletes.removeAll() } }
    var legacy: CredentialVault.LegacyItems {
        CredentialVault.LegacyItems(
            accounts: { [self] in lock.withLock { items.keys.sorted() } },
            read: { [self] acc in lock.withLock { items[acc] } },
            delete: { [self] acc in lock.withLock { if !failDeletes.contains(acc) { items[acc] = nil } } },
            deleteResult: { [self] acc in
                lock.withLock {
                    if failDeletes.contains(acc) { return false }
                    items[acc] = nil
                    return true
                }
            }
        )
    }
}

private struct DefaultsBox: @unchecked Sendable { let value: InMemoryUserDefaults }

private func defaultsKeysProvider(_ defaults: InMemoryUserDefaults) -> @Sendable () -> [String] {
    let box = DefaultsBox(value: defaults)
    return { Array(box.value.storedValues().keys) }
}

private func makeTempRoot() throws -> URL {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("mmh-pc-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    return root
}

private func writeFile(_ url: URL, _ content: String = "x") throws {
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data(content.utf8).write(to: url)
}

@Suite("UpgradeCleanup150Tests", .timeLimit(.minutes(1)))
struct UpgradeCleanup150Tests {
    @Test("Removes exact retired secrets, files, defaults, verified helpers and Spotlight; preserves HA/Mi and protected files; idempotent")
    func removesRetiredItemsAndPreservesProtected() async throws {
        let root = try makeTempRoot(), external = try makeTempRoot()
        defer { try? FileManager.default.removeItem(at: root); try? FileManager.default.removeItem(at: external) }

        let keepVault = ["ha_access_token", "ha_token", "mi_session", "mi_session_cn_10001"]
        let dropVault = [
            "assistant_api_key", "assistant_api_key_openrouter_jev", "assistant_api_key_custom",
            "lg_webos_client_key", "lg_certificate_sha256_deadbeef", "tvBridge.cred.tv-1234", "generic-camera:cam-1",
        ]
        let seeded = try #require(CredentialVault.encode(Dictionary(uniqueKeysWithValues: (keepVault + dropVault).map { ($0, Data($0.utf8)) })))
        let storage = MemoryVaultStorage(blob: seeded)
        let standalone = MemoryLegacyItems([
            "lg_webos_client_key": Data("legacy-lg".utf8),
            "tvBridge.cred.old": Data("legacy-tv".utf8),
            "mi_session_sg_2": Data("legacy-mi-keep".utf8),
        ])
        let vault = CredentialVault(storage: storage.storage, legacy: standalone.legacy)

        let defaults = InMemoryUserDefaults()
        defaults.set("keep-ha", forKey: "ha_fallback_token")
        defaults.set(Data("keep-mi".utf8), forKey: "mi_session_fallback_v1")
        defaults.set(true, forKey: "assistant_habit_learning_enabled")
        defaults.set("classic", forKey: "panel_theme")
        let dropDefaults = [
            "keychain_fallback_assistant_api_key", "keychain_fallback_assistant_api_key_deepseek",
            "lg_webos_client_key", "automation_rules_v1", "assistant_scheduled_commands_v1",
            "plug_energy_history_v1::home1", "weekly_health_report_delivered_at_v1",
        ]
        for k in dropDefaults { defaults.set("drop", forKey: k) }

        let mijia = root.appendingPathComponent("MenuBarMijia", isDirectory: true)
        let bin = mijia.appendingPathComponent("bin", isDirectory: true)
        let tvBridge = mijia.appendingPathComponent("TVBridge", isDirectory: true)
        let events = root.appendingPathComponent("MenuBarHome/CameraEvents", isDirectory: true)
        let go2rtcPath = bin.appendingPathComponent("go2rtc")
        let ffmpegPath = bin.appendingPathComponent("ffmpeg")
        let tvBridgeBin = tvBridge.appendingPathComponent("bin/mbh-tv-bridge")
        let keepFiles = [
            mijia.appendingPathComponent("canonical-devices.json"),
            mijia.appendingPathComponent("mi-topology/cache.json"),
            external.appendingPathComponent("victim.txt"),
        ]
        let dropFiles = [
            mijia.appendingPathComponent("raycast-snapshot.json"),
            mijia.appendingPathComponent(".raycast-snapshot.tmp-12-1"),
            go2rtcPath, ffmpegPath, bin.appendingPathComponent("go2rtc.yaml"), bin.appendingPathComponent("go2rtc.log"),
            tvBridgeBin, events.appendingPathComponent("events.json"), events.appendingPathComponent("snapshot-1.jpeg"),
        ]
        for f in keepFiles + dropFiles { try writeFile(f, "data") }
        try writeFile(bin.appendingPathComponent("go2rtc.pid"),
                      #"{"pid":4242,"executablePath":"\#(go2rtcPath.path)","startSeconds":100,"startMicroseconds":200}"#)
        try writeFile(bin.appendingPathComponent("go2rtc.owner"), "pid=4242\nbinary_path=\(Data(go2rtcPath.path.utf8).base64EncodedString())\n")
        try FileManager.default.createSymbolicLink(at: bin.appendingPathComponent("escape-link"), withDestinationURL: external)

        let proc = FakeProcessControl()
        let tvSnap = UpgradeCleanup150.ProcessSnapshot(pid: 7777, executablePath: tvBridgeBin.path, startSeconds: 300, startMicroseconds: 400)
        let ffmpegSnap = UpgradeCleanup150.ProcessSnapshot(pid: 5555, executablePath: ffmpegPath.path, startSeconds: 500, startMicroseconds: 600)
        proc.inspections[4242] = .running(.init(pid: 4242, executablePath: go2rtcPath.path, startSeconds: 100, startMicroseconds: 200))
        proc.inspections[5555] = .running(ffmpegSnap)
        proc.inspections[7777] = .running(tvSnap)
        proc.scannedByDirName = ["TVBridge": [tvSnap], "bin": [ffmpegSnap]]
        let spotlight = CounterBox()
        let env = UpgradeCleanup150.Environment(
            vault: vault, defaults: defaults, defaultsKeys: defaultsKeysProvider(defaults),
            appSupportDirectory: root, processControl: proc.control, clearSpotlight: { spotlight.tick() }
        )

        let first = await UpgradeCleanup150.run(environment: env)
        #expect(first.completed && !first.skippedAlreadyDone)
        #expect(defaults.bool(forKey: UpgradeCleanup150.doneKey))
        #expect(storage.writes == 1)
        #expect(storage.storedItems?.keys.sorted() == keepVault.sorted())
        #expect(standalone.remaining.keys.sorted() == ["mi_session_sg_2"])
        #expect(defaults.string(forKey: "ha_fallback_token") == "keep-ha")
        #expect(defaults.data(forKey: "mi_session_fallback_v1") == Data("keep-mi".utf8))
        #expect(defaults.bool(forKey: "assistant_habit_learning_enabled"))
        #expect(defaults.string(forKey: "panel_theme") == "classic")
        for k in dropDefaults { #expect(defaults.object(forKey: k) == nil) }
        #expect(Set(proc.terminatedPIDs) == [4242, 5555, 7777])
        for p in [mijia.appendingPathComponent("raycast-snapshot.json"), mijia.appendingPathComponent(".raycast-snapshot.tmp-12-1"), bin, tvBridge, events] {
            #expect(!FileManager.default.fileExists(atPath: p.path))
        }
        for p in keepFiles { #expect(FileManager.default.fileExists(atPath: p.path)) }
        #expect(spotlight.count == 1)

        let second = await UpgradeCleanup150.run(environment: env)
        #expect(second.completed && second.skippedAlreadyDone)
        #expect(storage.writes == 1 && spotlight.count == 1)
    }

    @Test("Unreadable vault skips rewrite and leaves done flag unset until next readable launch")
    func unreadableVaultDoesNotMarkDoneOrCorrupt() async throws {
        let root = try makeTempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let seeded = try #require(CredentialVault.encode(["ha_access_token": Data("ha".utf8), "assistant_api_key": Data("ai".utf8)]))
        let storage = MemoryVaultStorage(blob: seeded)
        storage.readResult = .unavailable
        let defaults = InMemoryUserDefaults()
        let proc = FakeProcessControl()

        let blocked = await UpgradeCleanup150.run(environment: .init(
            vault: CredentialVault(storage: storage.storage), defaults: defaults,
            defaultsKeys: defaultsKeysProvider(defaults), appSupportDirectory: root, processControl: proc.control
        ))
        #expect(!blocked.completed && blocked.failures.contains("vault_unavailable"))
        #expect(!defaults.bool(forKey: UpgradeCleanup150.doneKey))
        #expect(storage.writes == 0 && storage.rawBlob == seeded)

        storage.readResult = nil
        let retried = await UpgradeCleanup150.run(environment: .init(
            vault: CredentialVault(storage: storage.storage), defaults: defaults,
            defaultsKeys: defaultsKeysProvider(defaults), appSupportDirectory: root, processControl: proc.control
        ))
        #expect(retried.completed && defaults.bool(forKey: UpgradeCleanup150.doneKey))
        #expect(storage.storedItems == ["ha_access_token": Data("ha".utf8)])
    }

    @Test("Foreign, live-parent, mismatched start time, or unverifiable PID is never killed and keeps the binary")
    func foreignOrUnverifiablePIDIsNotKilledAndBinaryKept() async throws {
        for scenario in ["foreignPath", "startTimeMismatch", "liveParent", "unverifiable"] {
            let root = try makeTempRoot()
            defer { try? FileManager.default.removeItem(at: root) }
            let bin = root.appendingPathComponent("MenuBarMijia/bin", isDirectory: true)
            let go2rtcPath = bin.appendingPathComponent("go2rtc")
            try writeFile(go2rtcPath, "bin")
            if scenario == "startTimeMismatch" || scenario == "liveParent" {
                try writeFile(bin.appendingPathComponent("go2rtc.pid"),
                              #"{"pid":9999,"executablePath":"\#(go2rtcPath.path)","startSeconds":100,"startMicroseconds":200}"#)
            } else {
                try writeFile(bin.appendingPathComponent("go2rtc.owner"),
                              "pid=9999\nbinary_path=\(Data(go2rtcPath.path.utf8).base64EncodedString())\n")
            }

            let proc = FakeProcessControl()
            proc.inspections[9999] = switch scenario {
            case "foreignPath": .running(.init(pid: 9999, executablePath: "/opt/homebrew/bin/go2rtc", startSeconds: 1, startMicroseconds: 2))
            case "startTimeMismatch": .running(.init(pid: 9999, executablePath: go2rtcPath.path, startSeconds: 999, startMicroseconds: 200))
            case "liveParent": .running(.init(pid: 9999, executablePath: go2rtcPath.path, startSeconds: 100, startMicroseconds: 200, parentPID: 8888))
            default: .unverifiable
            }
            let defaults = InMemoryUserDefaults()
            let outcome = await UpgradeCleanup150.run(environment: .init(
                vault: CredentialVault(storage: MemoryVaultStorage().storage), defaults: defaults,
                defaultsKeys: defaultsKeysProvider(defaults), appSupportDirectory: root, processControl: proc.control
            ))
            #expect(!outcome.completed && proc.terminatedPIDs.isEmpty)
            #expect(FileManager.default.fileExists(atPath: go2rtcPath.path))
            #expect(!defaults.bool(forKey: UpgradeCleanup150.doneKey))
        }
        // Unverifiable mid-termination never treats the process as exited.
        #expect(await UpgradeCleanup150.liveTerminate(pid: 999_999) { .unverifiable } == false)
    }

    @Test("Held FD resists mid-flight parent symlink swap; handles bundled go2rtc and pre-1.1.0 checked delete retry")
    func parentSymlinkSwapBundledGo2RTCAndLegacyRetry() async throws {
        let root = try makeTempRoot(), outside = try makeTempRoot()
        defer { try? FileManager.default.removeItem(at: root); try? FileManager.default.removeItem(at: outside) }
        let outsideVictim = outside.appendingPathComponent("bin/victim.txt")
        try writeFile(outsideVictim, "safe")

        let mijia = root.appendingPathComponent("MenuBarMijia", isDirectory: true)
        let tvBin = mijia.appendingPathComponent("TVBridge/mbh-tv-bridge")
        let binDir = mijia.appendingPathComponent("bin", isDirectory: true)
        try writeFile(tvBin, "tv")
        let bundledGo2RTC = "/Applications/MenuBarHome.app/Contents/Resources/bin/go2rtc"
        try writeFile(binDir.appendingPathComponent("go2rtc.pid"),
                      #"{"pid":6161,"executablePath":"\#(bundledGo2RTC)","startSeconds":77,"startMicroseconds":88}"#)

        let proc = FakeProcessControl()
        let tvSnap = UpgradeCleanup150.ProcessSnapshot(pid: 6060, executablePath: tvBin.path, startSeconds: 11, startMicroseconds: 22)
        proc.inspections[6060] = .running(tvSnap)
        proc.inspections[6161] = .running(.init(pid: 6161, executablePath: bundledGo2RTC, startSeconds: 77, startMicroseconds: 88))
        proc.scannedByDirName = ["TVBridge": [tvSnap]]
        let movedMijia = root.appendingPathComponent("MenuBarMijia.moved", isDirectory: true)
        proc.onTerminate = { pid in
            guard pid == 6060 else { return }
            try? FileManager.default.moveItem(at: mijia, to: movedMijia)
            try? FileManager.default.createSymbolicLink(at: mijia, withDestinationURL: outside)
        }

        let storage = MemoryVaultStorage()
        let checkedLegacy = CheckedLegacyItems(
            ["ha_access_token": Data("ha".utf8), "assistant_api_key": Data("ai".utf8)],
            failDeletes: ["assistant_api_key"]
        )
        let vault = CredentialVault(storage: storage.storage, legacy: checkedLegacy.legacy)
        let defaults = InMemoryUserDefaults(), spotlight = CounterBox()
        spotlight.nextResult = false
        let env = UpgradeCleanup150.Environment(
            vault: vault, defaults: defaults, defaultsKeys: defaultsKeysProvider(defaults),
            appSupportDirectory: root, processControl: proc.control, clearSpotlight: { spotlight.tick() }
        )

        let first = await UpgradeCleanup150.run(environment: env)
        #expect(!first.completed && first.failures.contains("vault_write_failed") && first.failures.contains("spotlight_clear_failed"))
        #expect(storage.writes == 1 && storage.storedItems == ["ha_access_token": Data("ha".utf8)])
        #expect(Set(proc.terminatedPIDs) == [6060, 6161])
        #expect(FileManager.default.fileExists(atPath: outsideVictim.path))
        #expect(!defaults.bool(forKey: UpgradeCleanup150.doneKey))

        checkedLegacy.clearFailures()
        spotlight.nextResult = true
        let second = await UpgradeCleanup150.run(environment: env)
        #expect(second.completed && defaults.bool(forKey: UpgradeCleanup150.doneKey))
        #expect(checkedLegacy.remaining.isEmpty && storage.writes == 1)
        #expect(FileManager.default.fileExists(atPath: outsideVictim.path))
    }

    @Test("Cleanup preserves protected credentials added after cache build and leaves done flag unset on undecodable fresh read")
    func cachedVaultReReadsFreshBeforeCleanupAndFailsClosedOnCorruptFreshRead() async throws {
        let root = try makeTempRoot()
        defer { try? FileManager.default.removeItem(at: root) }

        let seeded = try #require(CredentialVault.encode([
            "ha_access_token": Data("old-ha".utf8),
            "assistant_api_key": Data("retired".utf8),
        ]))
        let storage = MemoryVaultStorage(blob: seeded)
        let vault = CredentialVault(storage: storage.storage)
        #expect(vault.lookup("ha_access_token") == .value(Data("old-ha".utf8)))

        let otherProcess = CredentialVault(storage: storage.storage)
        try #require(otherProcess.setAll([
            "mi_session_x": Data("fresh-mi".utf8),
            "ha_access_token": Data("fresh-ha".utf8),
        ]))
        let writesBeforeCleanup = storage.writes
        let defaults = InMemoryUserDefaults()
        let proc = FakeProcessControl()

        let ok = await UpgradeCleanup150.run(environment: .init(
            vault: vault, defaults: defaults, defaultsKeys: defaultsKeysProvider(defaults),
            appSupportDirectory: root, processControl: proc.control
        ))
        #expect(ok.completed && defaults.bool(forKey: UpgradeCleanup150.doneKey))
        #expect(storage.writes == writesBeforeCleanup + 1)
        #expect(storage.storedItems == [
            "ha_access_token": Data("fresh-ha".utf8),
            "mi_session_x": Data("fresh-mi".utf8),
        ])
        #expect(vault.lookup("mi_session_x") == .value(Data("fresh-mi".utf8)))

        // Undecodable fresh read after cache was built aborts write and keeps doneKey unset.
        let corruptStorage = MemoryVaultStorage(blob: seeded)
        let cachedVault = CredentialVault(storage: corruptStorage.storage)
        #expect(cachedVault.lookup("ha_access_token") == .value(Data("old-ha".utf8)))
        corruptStorage.readResult = .found(Data("corrupt-blob".utf8))
        let retryDefaults = InMemoryUserDefaults()

        let failed = await UpgradeCleanup150.run(environment: .init(
            vault: cachedVault, defaults: retryDefaults, defaultsKeys: defaultsKeysProvider(retryDefaults),
            appSupportDirectory: root, processControl: proc.control
        ))
        #expect(!failed.completed && failed.failures.contains("vault_unavailable"))
        #expect(!retryDefaults.bool(forKey: UpgradeCleanup150.doneKey))
        #expect(corruptStorage.writes == 0 && corruptStorage.rawBlob == seeded)
    }
}
