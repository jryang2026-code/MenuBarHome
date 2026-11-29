#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation
import os

/// One-shot 1.4.x → 1.5.0 upgrade cleanup (PC).
///
/// Idempotent and non-blocking: removes retired secrets, retired files/directories, verified orphan
/// helper processes inside app-support `bin/` or `TVBridge/`, retired UserDefaults keys, and macOS
/// Spotlight items. Sets `doneKey` only when every required step succeeded so an unreadable Keychain
/// or unverifiable helper process retries on the next launch without touching preserved data.
public enum UpgradeCleanup150 {
    public static let doneKey = "upgrade_cleanup_1_5_0_done"
    private static let logger = Logger(subsystem: "com.jryang1997.MenuBarMijia", category: "UpgradeCleanup150")

    private static let retiredAssistantPresets: [String] = [
        "openrouter_jev", "native_jev", "deepseek", "siliconflow", "dashscope", "zhipu_glm",
        "moonshot_kimi", "openai", "gemini", "groq", "ollama", "custom",
    ]

    /// Confirmed retired UserDefaults keys (legacy plaintext fallbacks + removed P1/P2/P3/P5/P6/P7 features).
    /// Never includes `ha_fallback_token`, `mi_session_fallback_v1`, or `assistant_habit_learning_enabled`.
    static let retiredUserDefaultsKeys: [String] = [
        "lg_webos_client_key", "keychain_fallback_assistant_api_key",
        "assistant_base_url", "assistant_model", "assistant_custom_key_endpoint",
        "assistant_ask_when_unsure", "assistant_cloud_consent_v1", "assistant_prefer_local_foundation_v1",
        "assistant_habit_share_enabled", "assistant_on_device_speech",
        "raycast_bridge_token_v1", "raycast_integration_enabled", "spotlight_index_enabled",
        "focus_filter_profile_v1", "focus_filter_query_ticket_v1",
        "focus_filter_applied_query_ticket_v1", "focus_filter_explicit_write_sequence_v1",
        "tvBridge.config.v1", "external_display_ddc_enabled",
        "lg_webos_enabled", "lg_webos_host", "lg_webos_mac", "lg_webos_name", "lg_webos_room",
        "weekly_health_report_enabled_v1", "weekly_health_report_delivered_at_v1",
        "offline_day_history_v1", "diagnostics_error_timestamps",
        "plug_energy_price_v1", "plug_energy_history_v1", "plug_energy_history_v1_migrated",
        "assistant_scheduled_commands_v1", "assistant_paused_scheduled_commands_v1",
        "automation_rules_v1", "automation_context_stack_v1",
        "automation_trigger_last_fired_v1", "automation_run_history_v1",
        "generic_camera_sources_v1", "generic_camera_plaintext_consent_v1",
        "camera_pip_auto_open_ids_v1", "camera_pip_pinned_switches_v1",
    ] + retiredAssistantPresets.flatMap { ["keychain_fallback_assistant_api_key_\($0)", "assistant_key_source_\($0)"] }

    public static func isRetiredVaultAccount(_ account: String) -> Bool {
        account.hasPrefix("assistant_api_key") || account == "lg_webos_client_key"
            || account.hasPrefix("lg_certificate_sha256_") || account.hasPrefix("tvBridge.cred.")
            || account.hasPrefix("generic-camera:")
    }

    public static func isRetiredUserDefaultsKey(_ key: String) -> Bool {
        key.hasPrefix("keychain_fallback_assistant_api_key") || key.hasPrefix("assistant_key_source_")
            || key.hasPrefix("plug_energy_history_v1::") || retiredUserDefaultsKeys.contains(key)
    }

    public struct ProcessSnapshot: Equatable, Sendable {
        public let pid: Int32
        public let executablePath: String
        public let startSeconds: UInt64?
        public let startMicroseconds: UInt64?
        public init(pid: Int32, executablePath: String, startSeconds: UInt64? = nil, startMicroseconds: UInt64? = nil) {
            self.pid = pid; self.executablePath = executablePath
            self.startSeconds = startSeconds; self.startMicroseconds = startMicroseconds
        }
    }

    public enum ProcessInspection: Equatable, Sendable { case notRunning, running(ProcessSnapshot), unverifiable }

    public struct ProcessControl: Sendable {
        public var inspect: @Sendable (Int32) -> ProcessInspection
        public var listOwnedProcessesInDirectory: @Sendable (URL, Set<String>) -> [ProcessSnapshot]?
        public var terminate: @Sendable (Int32, @escaping @Sendable () -> Bool) async -> Bool
        public init(
            inspect: @escaping @Sendable (Int32) -> ProcessInspection,
            listOwnedProcessesInDirectory: @escaping @Sendable (URL, Set<String>) -> [ProcessSnapshot]?,
            terminate: @escaping @Sendable (Int32, @escaping @Sendable () -> Bool) async -> Bool
        ) {
            self.inspect = inspect; self.listOwnedProcessesInDirectory = listOwnedProcessesInDirectory
            self.terminate = terminate
        }
        public static let live = ProcessControl(
            inspect: { UpgradeCleanup150.liveInspect(pid: $0) },
            listOwnedProcessesInDirectory: { UpgradeCleanup150.liveListOwnedProcesses(in: $0, allowedNames: $1) },
            terminate: { await UpgradeCleanup150.liveTerminate(pid: $0, whileOwned: $1) }
        )
    }

    public struct Environment: @unchecked Sendable {
        public var vault: CredentialVault
        public var defaults: UserDefaults
        public var defaultsKeys: @Sendable () -> [String]
        public var appSupportDirectory: URL?
        public var processControl: ProcessControl
        public var clearSpotlight: @Sendable () async -> Bool
        public init(
            vault: CredentialVault = .shared, defaults: UserDefaults = .standard,
            defaultsKeys: (@Sendable () -> [String])? = nil,
            appSupportDirectory: URL? = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first,
            processControl: ProcessControl = .live,
            clearSpotlight: @escaping @Sendable () async -> Bool = { true }
        ) {
            self.vault = vault; self.defaults = defaults
            let capturedDefaults = UncheckedUserDefaults(defaults)
            self.defaultsKeys = defaultsKeys ?? { Array(capturedDefaults.defaults.dictionaryRepresentation().keys) }
            self.appSupportDirectory = appSupportDirectory
            self.processControl = processControl; self.clearSpotlight = clearSpotlight
        }
    }

    public struct Outcome: Equatable, Sendable {
        public let completed: Bool
        public let skippedAlreadyDone: Bool
        public let removedSecrets: Int
        public let removedPaths: [String]
        public let terminatedPIDs: [Int32]
        public let failures: [String]
    }

    @discardableResult
    public static func run(environment: Environment = Environment()) async -> Outcome {
        if environment.defaults.bool(forKey: doneKey) {
            return Outcome(completed: true, skippedAlreadyDone: true, removedSecrets: 0, removedPaths: [], terminatedPIDs: [], failures: [])
        }
        var failures: [String] = [], removedSecrets = 0, removedPaths: [String] = [], terminatedPIDs: [Int32] = []

        switch environment.vault.removeAccounts(matching: isRetiredVaultAccount) {
        case .updated(let count): removedSecrets = count
        case .unchanged: break
        case .unavailable:
            failures.append("vault_unavailable")
            logger.notice("1.5.0 cleanup skipped unreadable Keychain vault; will retry next launch")
        case .writeFailed:
            failures.append("vault_write_failed")
            logger.notice("1.5.0 cleanup failed to write Keychain vault; will retry next launch")
        }

        var defaultTargets = Set(retiredUserDefaultsKeys)
        for key in environment.defaultsKeys() where isRetiredUserDefaultsKey(key) { defaultTargets.insert(key) }
        for key in defaultTargets where environment.defaults.object(forKey: key) != nil {
            environment.defaults.removeObject(forKey: key)
        }

        if let appSupport = environment.appSupportDirectory {
            let mijiaDir = appSupport.appendingPathComponent("MenuBarMijia", isDirectory: true)
            switch entryKind(at: mijiaDir) {
            case .directory:
                cleanRaycastSnapshots(in: mijiaDir, removedPaths: &removedPaths, failures: &failures)
                await cleanHelperDirectory(
                    at: mijiaDir.appendingPathComponent("TVBridge", isDirectory: true),
                    allowedBinaryNames: ["mbh-tv-bridge"], readGo2RTCMetadata: false,
                    processControl: environment.processControl,
                    removedPaths: &removedPaths, terminatedPIDs: &terminatedPIDs, failures: &failures
                )
                await cleanHelperDirectory(
                    at: mijiaDir.appendingPathComponent("bin", isDirectory: true),
                    allowedBinaryNames: ["go2rtc", "ffmpeg-silent"], readGo2RTCMetadata: true,
                    processControl: environment.processControl,
                    removedPaths: &removedPaths, terminatedPIDs: &terminatedPIDs, failures: &failures
                )
            case .missing: break
            case .symlink: logger.notice("1.5.0 cleanup refused symlinked MenuBarMijia directory")
            case .file, .other: failures.append("stat_failed:MenuBarMijia")
            }
            let homeDir = appSupport.appendingPathComponent("MenuBarHome", isDirectory: true)
            switch entryKind(at: homeDir) {
            case .directory:
                let eventsDir = homeDir.appendingPathComponent("CameraEvents", isDirectory: true)
                switch entryKind(at: eventsDir) {
                case .missing, .symlink: break
                case .directory:
                    if removeDirectoryNoFollow(at: eventsDir) { removedPaths.append(eventsDir.path) }
                    else { failures.append("rmdir_failed:CameraEvents") }
                case .file, .other: failures.append("unexpected_type:CameraEvents")
                }
            case .missing: break
            case .symlink: logger.notice("1.5.0 cleanup refused symlinked MenuBarHome directory")
            case .file, .other: failures.append("stat_failed:MenuBarHome")
            }
        } else {
            failures.append("app_support_unavailable")
        }

        let spotlightOK = await environment.clearSpotlight()
        if !spotlightOK { failures.append("spotlight_clear_failed") }

        let completed = failures.isEmpty
        if completed { environment.defaults.set(true, forKey: doneKey) }
        return Outcome(completed: completed, skippedAlreadyDone: false, removedSecrets: removedSecrets,
                       removedPaths: removedPaths, terminatedPIDs: terminatedPIDs, failures: failures)
    }

    // MARK: - Filesystem (No Symlink Following)

    private enum EntryKind { case missing, file, directory, symlink, other }

    private static func entryKind(at url: URL) -> EntryKind {
        var st = stat()
        guard lstat(url.path, &st) == 0 else { return errno == ENOENT ? .missing : .other }
        switch st.st_mode & S_IFMT {
        case S_IFLNK: return .symlink
        case S_IFDIR: return .directory
        case S_IFREG: return .file
        default: return .other
        }
    }

    private static func cleanRaycastSnapshots(in mijiaDir: URL, removedPaths: inout [String], failures: inout [String]) {
        func removeFile(_ url: URL) {
            switch entryKind(at: url) {
            case .missing, .symlink: return
            case .file:
                if unlink(url.path) == 0 || errno == ENOENT { removedPaths.append(url.path) }
                else { failures.append("unlink_failed:\(url.lastPathComponent)") }
            case .directory, .other: failures.append("unexpected_type:\(url.lastPathComponent)")
            }
        }
        removeFile(mijiaDir.appendingPathComponent("raycast-snapshot.json"))
        guard let entries = try? FileManager.default.contentsOfDirectory(atPath: mijiaDir.path) else {
            failures.append("readdir_failed:MenuBarMijia")
            return
        }
        for name in entries where name.hasPrefix(".raycast-snapshot.tmp-") {
            removeFile(mijiaDir.appendingPathComponent(name))
        }
    }

    private static func removeDirectoryNoFollow(at dir: URL) -> Bool {
        guard entryKind(at: dir) == .directory,
              let children = try? FileManager.default.contentsOfDirectory(atPath: dir.path) else { return false }
        var ok = true
        for name in children {
            let child = dir.appendingPathComponent(name)
            switch entryKind(at: child) {
            case .missing: continue
            case .directory: if !removeDirectoryNoFollow(at: child) { ok = false }
            case .file, .symlink, .other:
                if unlink(child.path) != 0 && errno != ENOENT { ok = false }
            }
        }
        if ok && rmdir(dir.path) != 0 && errno != ENOENT { ok = false }
        return ok
    }

    // MARK: - Helper Process Verification & Termination

    private struct RecordedProcess {
        let pid: Int32; var executablePath: String?; let startSeconds: UInt64?; let startMicroseconds: UInt64?
    }

    private struct PIDFilePayload: Decodable {
        let pid: Int32; let executablePath: String; let startSeconds: UInt64; let startMicroseconds: UInt64
    }

    private static func terminateVerified(_ snap: ProcessSnapshot, using control: ProcessControl) async -> Bool {
        await control.terminate(snap.pid) {
            guard case .running(let current) = control.inspect(snap.pid) else { return false }
            return current == snap
        }
    }

    private static func cleanHelperDirectory(
        at dir: URL, allowedBinaryNames: Set<String>, readGo2RTCMetadata: Bool,
        processControl: ProcessControl, removedPaths: inout [String],
        terminatedPIDs: inout [Int32], failures: inout [String]
    ) async {
        switch entryKind(at: dir) {
        case .missing, .symlink: return
        case .directory: break
        case .file, .other: failures.append("unexpected_type:\(dir.lastPathComponent)"); return
        }

        let canonicalDir = canonicalDirectoryPath(dir)
        var blocked = false, handledPIDs: Set<Int32> = []

        if readGo2RTCMetadata {
            for candidate in readGo2RTCRecordedProcesses(in: dir) {
                handledPIDs.insert(candidate.pid)
                if candidate.pid <= 1 || candidate.pid == getpid() {
                    blocked = true; failures.append("process_not_owned:\(dir.lastPathComponent)"); continue
                }
                switch processControl.inspect(candidate.pid) {
                case .notRunning: continue
                case .unverifiable:
                    blocked = true; failures.append("process_unverifiable:\(dir.lastPathComponent)")
                case .running(let snap):
                    guard matchesOwnedHelper(
                        snap, canonicalDir: canonicalDir, allowedNames: allowedBinaryNames,
                        expectedPath: candidate.executablePath,
                        expectedStartSeconds: candidate.startSeconds,
                        expectedStartMicroseconds: candidate.startMicroseconds
                    ) else {
                        blocked = true; failures.append("process_not_owned:\(dir.lastPathComponent)"); continue
                    }
                    if await terminateVerified(snap, using: processControl) { terminatedPIDs.append(snap.pid) }
                    else { blocked = true; failures.append("process_terminate_failed:\(dir.lastPathComponent)") }
                }
            }
        }

        if let scanned = processControl.listOwnedProcessesInDirectory(dir, allowedBinaryNames) {
            for snap in scanned where !handledPIDs.contains(snap.pid) {
                guard snap.pid > 1, snap.pid != getpid(),
                      matchesOwnedHelper(snap, canonicalDir: canonicalDir, allowedNames: allowedBinaryNames,
                                         expectedPath: nil, expectedStartSeconds: nil, expectedStartMicroseconds: nil) else { continue }
                if await terminateVerified(snap, using: processControl) { terminatedPIDs.append(snap.pid) }
                else { blocked = true; failures.append("process_terminate_failed:\(dir.lastPathComponent)") }
            }
        } else if allowedBinaryNames.contains(where: {
            entryKind(at: dir.appendingPathComponent($0)) == .file
                || entryKind(at: dir.appendingPathComponent("bin").appendingPathComponent($0)) == .file
        }) {
            blocked = true; failures.append("process_scan_unavailable:\(dir.lastPathComponent)")
        }

        guard !blocked else { return }
        if removeDirectoryNoFollow(at: dir) { removedPaths.append(dir.path) }
        else { failures.append("rmdir_failed:\(dir.lastPathComponent)") }
    }

    private static func readSmallRegularFileNoFollow(at url: URL, maxBytes: Int = 8192) -> Data? {
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var st = stat()
        guard fstat(fd, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG, st.st_uid == geteuid(),
              st.st_size > 0, Int(st.st_size) <= maxBytes else { return nil }
        return try? handle.read(upToCount: maxBytes)
    }

    /// `XiaomiCameraBridge.encodeField` stored `binary_path` in `go2rtc.owner` as Base64 UTF-8.
    static func decodeOwnerBinaryPath(_ raw: String) -> String? {
        if raw.hasPrefix("/") { return raw }
        guard let data = Data(base64Encoded: raw),
              let decoded = String(data: data, encoding: .utf8),
              decoded.hasPrefix("/") else { return nil }
        return decoded
    }

    private static func readGo2RTCRecordedProcesses(in binDir: URL) -> [RecordedProcess] {
        var byPID: [Int32: RecordedProcess] = [:]
        if let pidData = readSmallRegularFileNoFollow(at: binDir.appendingPathComponent("go2rtc.pid")) {
            if let decoded = try? JSONDecoder().decode(PIDFilePayload.self, from: pidData), decoded.pid > 0 {
                byPID[decoded.pid] = RecordedProcess(
                    pid: decoded.pid, executablePath: decoded.executablePath,
                    startSeconds: decoded.startSeconds, startMicroseconds: decoded.startMicroseconds
                )
            } else if let text = String(data: pidData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
                      let pid = Int32(text), pid > 0 {
                byPID[pid] = RecordedProcess(pid: pid, executablePath: nil, startSeconds: nil, startMicroseconds: nil)
            }
        }
        if let ownerData = readSmallRegularFileNoFollow(at: binDir.appendingPathComponent("go2rtc.owner")),
           let text = String(data: ownerData, encoding: .utf8) {
            var fields: [String: String] = [:]
            for rawLine in text.split(separator: "\n", omittingEmptySubsequences: true) {
                let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
                guard let eq = line.firstIndex(of: "=") else { continue }
                let key = String(line[..<eq]), val = String(line[line.index(after: eq)...])
                if !key.isEmpty, !val.isEmpty { fields[key] = val }
            }
            if let rawPID = fields["pid"], let pid = Int32(rawPID), pid > 0 {
                let path = fields["binary_path"].flatMap(decodeOwnerBinaryPath)
                if var existing = byPID[pid] {
                    if existing.executablePath == nil { existing.executablePath = path; byPID[pid] = existing }
                } else {
                    byPID[pid] = RecordedProcess(pid: pid, executablePath: path, startSeconds: nil, startMicroseconds: nil)
                }
            }
        }
        return byPID.values.sorted { $0.pid < $1.pid }
    }

    static func canonicalDirectoryPath(_ dir: URL) -> String {
        let resolved = dir.resolvingSymlinksInPath().standardizedFileURL.path
        return resolved.hasSuffix("/") ? resolved : resolved + "/"
    }

    static func matchesOwnedHelper(
        _ snapshot: ProcessSnapshot, canonicalDir: String, allowedNames: Set<String>,
        expectedPath: String?, expectedStartSeconds: UInt64?, expectedStartMicroseconds: UInt64?
    ) -> Bool {
        let rawExe = snapshot.executablePath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !rawExe.isEmpty else { return false }
        let resolvedExe = URL(fileURLWithPath: rawExe).resolvingSymlinksInPath().standardizedFileURL.path
        guard resolvedExe.hasPrefix(canonicalDir),
              allowedNames.contains(URL(fileURLWithPath: resolvedExe).lastPathComponent) else { return false }
        if let expectedPath, !expectedPath.isEmpty {
            let resolvedExpected = URL(fileURLWithPath: expectedPath).resolvingSymlinksInPath().standardizedFileURL.path
            if resolvedExpected != resolvedExe { return false }
        }
        if let expectedStartSeconds, let expectedStartMicroseconds {
            guard snapshot.startSeconds == expectedStartSeconds,
                  snapshot.startMicroseconds == expectedStartMicroseconds else { return false }
        }
        return true
    }

    // MARK: - Live Darwin Process Inspection & Termination

    private static func liveInspect(pid: Int32) -> ProcessInspection {
        #if canImport(Darwin)
        guard pid > 1, pid != getpid() else { return .unverifiable }
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        var before = proc_bsdinfo()
        if proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &before, size) != size {
            return (kill(pid, 0) != 0 && errno == ESRCH) ? .notRunning : .unverifiable
        }
        guard before.pbi_uid == geteuid() else { return .unverifiable }
        var buffer = [UInt8](repeating: 0, count: Int(MAXPATHLEN) * 4)
        guard proc_pidpath(pid, &buffer, UInt32(buffer.count)) > 0,
              let end = buffer.firstIndex(of: 0) else { return .unverifiable }
        var after = proc_bsdinfo()
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &after, size) == size,
              after.pbi_start_tvsec == before.pbi_start_tvsec,
              after.pbi_start_tvusec == before.pbi_start_tvusec,
              after.pbi_uid == before.pbi_uid else { return .unverifiable }
        return .running(ProcessSnapshot(
            pid: pid, executablePath: String(decoding: buffer[..<end], as: UTF8.self),
            startSeconds: after.pbi_start_tvsec, startMicroseconds: after.pbi_start_tvusec
        ))
        #else
        return .unverifiable
        #endif
    }

    private static func liveListOwnedProcesses(in dir: URL, allowedNames: Set<String>) -> [ProcessSnapshot]? {
        #if canImport(Darwin)
        let bytesNeeded = proc_listpids(UInt32(PROC_ALL_PIDS), 0, nil, 0)
        guard bytesNeeded > 0 else { return nil }
        var pids = [pid_t](repeating: 0, count: Int(bytesNeeded) / MemoryLayout<pid_t>.size + 64)
        let bytesRead = pids.withUnsafeMutableBytes {
            proc_listpids(UInt32(PROC_ALL_PIDS), 0, $0.baseAddress, Int32($0.count))
        }
        guard bytesRead > 0 else { return nil }
        let canonicalDir = canonicalDirectoryPath(dir), selfPID = getpid()
        return pids.prefix(Int(bytesRead) / MemoryLayout<pid_t>.size).compactMap { pid in
            guard pid > 1, pid != selfPID, case .running(let snap) = liveInspect(pid: pid),
                  matchesOwnedHelper(snap, canonicalDir: canonicalDir, allowedNames: allowedNames,
                                     expectedPath: nil, expectedStartSeconds: nil, expectedStartMicroseconds: nil)
            else { return nil }
            return snap
        }
        #else
        return nil
        #endif
    }

    private static func liveTerminate(pid: Int32, whileOwned: @escaping @Sendable () -> Bool) async -> Bool {
        guard whileOwned() else { return true }
        _ = kill(pid, SIGTERM)
        for _ in 0..<15 { guard whileOwned() else { return true }; try? await Task.sleep(for: .milliseconds(50)) }
        guard whileOwned() else { return true }
        _ = kill(pid, SIGKILL)
        for _ in 0..<10 { guard whileOwned() else { return true }; try? await Task.sleep(for: .milliseconds(50)) }
        return !whileOwned()
    }
}
