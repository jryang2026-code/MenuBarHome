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
    private(set) var terminatedPIDs: [Int32] = []

    var control: UpgradeCleanup150.ProcessControl {
        UpgradeCleanup150.ProcessControl(
            inspect: { [self] pid in lock.withLock { inspections[pid] ?? .notRunning } },
            listOwnedProcessesInDirectory: { [self] dir, _ in
                lock.withLock { scannedByDirName?[dir.lastPathComponent] ?? (scannedByDirName == nil ? nil : []) }
            },
            terminate: { [self] pid, whileOwned in
                guard whileOwned() else { return true }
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

private func defaultsKeysProvider(_ defaults: InMemoryUserDefaults) -> @Sendable () -> [String] {
    nonisolated(unsafe) let box = defaults
    return { Array(box.storedValues().keys) }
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
        let tvBridgeBin = tvBridge.appendingPathComponent("bin/mbh-tv-bridge")
        let keepFiles = [
            mijia.appendingPathComponent("canonical-devices.json"),
            mijia.appendingPathComponent("mi-topology/cache.json"),
            external.appendingPathComponent("victim.txt"),
        ]
        let dropFiles = [
            mijia.appendingPathComponent("raycast-snapshot.json"),
            mijia.appendingPathComponent(".raycast-snapshot.tmp-12-1"),
            go2rtcPath, bin.appendingPathComponent("go2rtc.yaml"), bin.appendingPathComponent("go2rtc.log"),
            tvBridgeBin, events.appendingPathComponent("events.json"), events.appendingPathComponent("snapshot-1.jpeg"),
        ]
        for f in keepFiles + dropFiles { try writeFile(f, "data") }
        try writeFile(bin.appendingPathComponent("go2rtc.pid"),
                      #"{"pid":4242,"executablePath":"\#(go2rtcPath.path)","startSeconds":100,"startMicroseconds":200}"#)
        try writeFile(bin.appendingPathComponent("go2rtc.owner"), "pid=4242\nbinary_path=\(Data(go2rtcPath.path.utf8).base64EncodedString())\n")
        try FileManager.default.createSymbolicLink(at: bin.appendingPathComponent("escape-link"), withDestinationURL: external)

        let proc = FakeProcessControl()
        let tvSnap = UpgradeCleanup150.ProcessSnapshot(pid: 7777, executablePath: tvBridgeBin.path, startSeconds: 300, startMicroseconds: 400)
        proc.inspections[4242] = .running(.init(pid: 4242, executablePath: go2rtcPath.path, startSeconds: 100, startMicroseconds: 200))
        proc.inspections[7777] = .running(tvSnap)
        proc.scannedByDirName = ["TVBridge": [tvSnap]]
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
        #expect(Set(proc.terminatedPIDs) == [4242, 7777])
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

    @Test("PID outside bin/, mismatched start time, or unverifiable is never killed and keeps the binary")
    func foreignOrUnverifiablePIDIsNotKilledAndBinaryKept() async throws {
        for scenario in ["foreignPath", "startTimeMismatch", "unverifiable"] {
            let root = try makeTempRoot()
            defer { try? FileManager.default.removeItem(at: root) }
            let bin = root.appendingPathComponent("MenuBarMijia/bin", isDirectory: true)
            let go2rtcPath = bin.appendingPathComponent("go2rtc")
            try writeFile(go2rtcPath, "bin")
            if scenario == "startTimeMismatch" {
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
    }

    @Test("Never follows symlinked bin/ out of app support; Spotlight failure leaves done unset without throwing")
    func symlinkRefusalAndSpotlightRetry() async throws {
        let root = try makeTempRoot(), outside = try makeTempRoot()
        defer { try? FileManager.default.removeItem(at: root); try? FileManager.default.removeItem(at: outside) }
        let outsideFile = outside.appendingPathComponent("keep.txt")
        try writeFile(outsideFile, "safe")
        let mijia = root.appendingPathComponent("MenuBarMijia", isDirectory: true)
        try FileManager.default.createDirectory(at: mijia, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: mijia.appendingPathComponent("bin"), withDestinationURL: outside)

        let defaults = InMemoryUserDefaults(), spotlight = CounterBox()
        spotlight.nextResult = false
        let env = UpgradeCleanup150.Environment(
            vault: CredentialVault(storage: MemoryVaultStorage().storage), defaults: defaults,
            defaultsKeys: defaultsKeysProvider(defaults), appSupportDirectory: root,
            processControl: FakeProcessControl().control, clearSpotlight: { spotlight.tick() }
        )
        let failed = await UpgradeCleanup150.run(environment: env)
        #expect(!failed.completed && failed.failures == ["spotlight_clear_failed"])
        #expect(!defaults.bool(forKey: UpgradeCleanup150.doneKey))
        #expect(FileManager.default.fileExists(atPath: outsideFile.path))

        spotlight.nextResult = true
        let ok = await UpgradeCleanup150.run(environment: env)
        #expect(ok.completed && defaults.bool(forKey: UpgradeCleanup150.doneKey))
        #expect(FileManager.default.fileExists(atPath: outsideFile.path))
    }
}
