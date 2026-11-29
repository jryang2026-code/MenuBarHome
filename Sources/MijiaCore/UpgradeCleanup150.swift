#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
@_silgen_name("openat")
private func glibcOpenAt(_ dirfd: Int32, _ path: UnsafePointer<CChar>, _ oflag: Int32) -> Int32
#endif
import Foundation
import os

@inline(__always)
private func posixOpenAt(_ dirfd: Int32, _ path: String, _ oflag: Int32) -> Int32 {
    #if canImport(Glibc)
    path.withCString { glibcOpenAt(dirfd, $0, oflag) }
    #else
    openat(dirfd, path, oflag)
    #endif
}

/// One-shot 1.4.x → 1.5.0 upgrade cleanup (PC).
///
/// Idempotent and non-blocking: removes retired secrets, retired files/directories (via held
/// `O_NOFOLLOW` directory descriptors), verified orphan helper processes, retired UserDefaults keys,
/// and macOS Spotlight items. Sets `doneKey` only when every required step succeeded.
public enum UpgradeCleanup150 {
    public static let doneKey = "upgrade_cleanup_1_5_0_done"
    private static let logger = Logger(subsystem: "com.jryang1997.MenuBarMijia", category: "UpgradeCleanup150")
    private static let trustedBundledAppNames: Set<String> = ["MenuBarHome.app", "MenuBarMijia.app"]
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
        public let parentPID: Int32
        public init(
            pid: Int32, executablePath: String,
            startSeconds: UInt64? = nil, startMicroseconds: UInt64? = nil, parentPID: Int32 = 1
        ) {
            self.pid = pid; self.executablePath = executablePath
            self.startSeconds = startSeconds; self.startMicroseconds = startMicroseconds
            self.parentPID = parentPID
        }
    }

    public enum ProcessInspection: Equatable, Sendable { case notRunning, running(ProcessSnapshot), unverifiable }
    public enum ProcessOwnershipCheck: Equatable, Sendable { case owned, gone, unverifiable }

    public struct ProcessControl: Sendable {
        public var inspect: @Sendable (Int32) -> ProcessInspection
        public var listOwnedProcessesInDirectory: @Sendable (URL, Set<String>) -> [ProcessSnapshot]?
        public var terminate: @Sendable (Int32, @escaping @Sendable () -> ProcessOwnershipCheck) async -> Bool
        public init(
            inspect: @escaping @Sendable (Int32) -> ProcessInspection,
            listOwnedProcessesInDirectory: @escaping @Sendable (URL, Set<String>) -> [ProcessSnapshot]?,
            terminate: @escaping @Sendable (Int32, @escaping @Sendable () -> ProcessOwnershipCheck) async -> Bool
        ) {
            self.inspect = inspect; self.listOwnedProcessesInDirectory = listOwnedProcessesInDirectory
            self.terminate = terminate
        }
        public static let live = ProcessControl(
            inspect: { UpgradeCleanup150.liveInspect(pid: $0) },
            listOwnedProcessesInDirectory: { UpgradeCleanup150.liveListOwnedProcesses(in: $0, allowedNames: $1) },
            terminate: { await UpgradeCleanup150.liveTerminate(pid: $0, checkOwnership: $1) }
        )
    }

    public struct Environment: @unchecked Sendable {
        public var vault: CredentialVault
        public var defaults: UserDefaults
        public var defaultsKeys: @Sendable () -> [String]
        public var appSupportDirectory: URL?
        public var currentAppBundleURL: URL?
        public var processControl: ProcessControl
        public var clearSpotlight: @Sendable () async -> Bool
        public init(
            vault: CredentialVault = .shared, defaults: UserDefaults = .standard,
            defaultsKeys: (@Sendable () -> [String])? = nil,
            appSupportDirectory: URL? = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first,
            currentAppBundleURL: URL? = Bundle.main.bundleURL.pathExtension == "app" ? Bundle.main.bundleURL : nil,
            processControl: ProcessControl = .live,
            clearSpotlight: @escaping @Sendable () async -> Bool = { true }
        ) {
            self.vault = vault; self.defaults = defaults
            let capturedDefaults = UncheckedUserDefaults(defaults)
            self.defaultsKeys = defaultsKeys ?? { Array(capturedDefaults.defaults.dictionaryRepresentation().keys) }
            self.appSupportDirectory = appSupportDirectory; self.currentAppBundleURL = currentAppBundleURL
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
            let appSupportFD = open(appSupport.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
            if appSupportFD < 0 {
                if errno != ENOENT { failures.append("stat_failed:ApplicationSupport") }
            } else {
                defer { close(appSupportFD) }
                let mijiaDir = appSupport.appendingPathComponent("MenuBarMijia", isDirectory: true)
                switch openDirNoFollow(parentFD: appSupportFD, name: "MenuBarMijia") {
                case .opened(let mijiaFD):
                    defer { close(mijiaFD) }
                    cleanRaycastSnapshots(inFD: mijiaFD, displayDir: mijiaDir, removedPaths: &removedPaths, failures: &failures)
                    await cleanHelperDirectory(
                        parentFD: mijiaFD, name: "TVBridge",
                        displayURL: mijiaDir.appendingPathComponent("TVBridge", isDirectory: true),
                        allowedBinaryNames: ["mbh-tv-bridge"], readGo2RTCMetadata: false,
                        currentAppBundleURL: environment.currentAppBundleURL,
                        processControl: environment.processControl,
                        removedPaths: &removedPaths, terminatedPIDs: &terminatedPIDs, failures: &failures
                    )
                    await cleanHelperDirectory(
                        parentFD: mijiaFD, name: "bin",
                        displayURL: mijiaDir.appendingPathComponent("bin", isDirectory: true),
                        allowedBinaryNames: ["go2rtc", "ffmpeg", "ffmpeg-silent"], readGo2RTCMetadata: true,
                        currentAppBundleURL: environment.currentAppBundleURL,
                        processControl: environment.processControl,
                        removedPaths: &removedPaths, terminatedPIDs: &terminatedPIDs, failures: &failures
                    )
                case .missing: break
                case .symlink: logger.notice("1.5.0 cleanup refused symlinked MenuBarMijia directory")
                case .notDirectory, .failed: failures.append("stat_failed:MenuBarMijia")
                }

                let homeDir = appSupport.appendingPathComponent("MenuBarHome", isDirectory: true)
                switch openDirNoFollow(parentFD: appSupportFD, name: "MenuBarHome") {
                case .opened(let homeFD):
                    defer { close(homeFD) }
                    switch openDirNoFollow(parentFD: homeFD, name: "CameraEvents") {
                    case .opened(let eventsFD):
                        let ok = removeDirectoryContentsNoFollow(fd: eventsFD)
                        close(eventsFD)
                        if ok && (unlinkat(homeFD, "CameraEvents", AT_REMOVEDIR) == 0 || errno == ENOENT) {
                            removedPaths.append(homeDir.appendingPathComponent("CameraEvents", isDirectory: true).path)
                        } else {
                            failures.append("rmdir_failed:CameraEvents")
                        }
                    case .missing, .symlink: break
                    case .notDirectory, .failed: failures.append("unexpected_type:CameraEvents")
                    }
                case .missing: break
                case .symlink: logger.notice("1.5.0 cleanup refused symlinked MenuBarHome directory")
                case .notDirectory, .failed: failures.append("stat_failed:MenuBarHome")
                }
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

    // MARK: - Filesystem (Held FD, No Symlink Following)

    private enum EntryKind { case missing, file, directory, symlink, other }
    private enum DirOpenResult { case opened(Int32), missing, symlink, notDirectory, failed }

    private static func entryKind(inFD parentFD: Int32, name: String) -> EntryKind {
        var st = stat()
        guard fstatat(parentFD, name, &st, AT_SYMLINK_NOFOLLOW) == 0 else {
            return errno == ENOENT ? .missing : .other
        }
        switch st.st_mode & S_IFMT {
        case S_IFLNK: return .symlink
        case S_IFDIR: return .directory
        case S_IFREG: return .file
        default: return .other
        }
    }

    private static func openDirNoFollow(parentFD: Int32, name: String) -> DirOpenResult {
        let fd = posixOpenAt(parentFD, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        if fd >= 0 { return .opened(fd) }
        let err = errno
        if err == ENOENT { return .missing }
        if err == ELOOP { return .symlink }
        if err == ENOTDIR { return entryKind(inFD: parentFD, name: name) == .symlink ? .symlink : .notDirectory }
        return .failed
    }

    private static func listDirectoryEntries(fd: Int32) -> [String]? {
        let dupFD = dup(fd)
        guard dupFD >= 0 else { return nil }
        guard let dirPtr = fdopendir(dupFD) else { close(dupFD); return nil }
        defer { closedir(dirPtr) }
        rewinddir(dirPtr)
        var names: [String] = []
        while true {
            errno = 0
            guard let entry = readdir(dirPtr) else { return errno == 0 ? names : nil }
            var dName = entry.pointee.d_name
            let name = withUnsafeBytes(of: &dName) { raw -> String in
                guard let base = raw.baseAddress else { return "" }
                return String(cString: base.assumingMemoryBound(to: CChar.self))
            }
            if name != "." && name != ".." { names.append(name) }
        }
    }

    private static func cleanRaycastSnapshots(
        inFD mijiaFD: Int32, displayDir: URL, removedPaths: inout [String], failures: inout [String]
    ) {
        func removeFile(_ name: String) {
            switch entryKind(inFD: mijiaFD, name: name) {
            case .missing, .symlink: return
            case .file:
                if unlinkat(mijiaFD, name, 0) == 0 || errno == ENOENT {
                    removedPaths.append(displayDir.appendingPathComponent(name).path)
                } else {
                    failures.append("unlink_failed:\(name)")
                }
            case .directory, .other: failures.append("unexpected_type:\(name)")
            }
        }
        removeFile("raycast-snapshot.json")
        guard let entries = listDirectoryEntries(fd: mijiaFD) else {
            failures.append("readdir_failed:MenuBarMijia")
            return
        }
        for name in entries where name.hasPrefix(".raycast-snapshot.tmp-") { removeFile(name) }
    }

    private static func removeDirectoryContentsNoFollow(fd: Int32) -> Bool {
        guard let children = listDirectoryEntries(fd: fd) else { return false }
        var ok = true
        for name in children {
            switch entryKind(inFD: fd, name: name) {
            case .missing: continue
            case .directory:
                switch openDirNoFollow(parentFD: fd, name: name) {
                case .opened(let childFD):
                    let childOK = removeDirectoryContentsNoFollow(fd: childFD)
                    close(childFD)
                    if !childOK || (unlinkat(fd, name, AT_REMOVEDIR) != 0 && errno != ENOENT) { ok = false }
                case .missing: continue
                case .symlink:
                    if unlinkat(fd, name, 0) != 0 && errno != ENOENT { ok = false }
                case .notDirectory, .failed: ok = false
                }
            case .file, .symlink, .other:
                if unlinkat(fd, name, 0) != 0 && errno != ENOENT { ok = false }
            }
        }
        return ok
    }

    private static func canonicalPath(forFD fd: Int32, fallback: URL) -> String {
        #if canImport(Darwin)
        var buf = [UInt8](repeating: 0, count: Int(MAXPATHLEN))
        if fcntl(fd, F_GETPATH, &buf) == 0, let end = buf.firstIndex(of: 0), end > 0 {
            let raw = String(decoding: buf[..<end], as: UTF8.self)
            return canonicalDirectoryPath(URL(fileURLWithPath: raw, isDirectory: true))
        }
        #endif
        return canonicalDirectoryPath(fallback)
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
            switch control.inspect(snap.pid) {
            case .notRunning: return .gone
            case .unverifiable: return .unverifiable
            case .running(let current):
                return (current == snap && current.parentPID == 1) ? .owned : .gone
            }
        }
    }

    private static func hasHelperBinaryFile(inFD helperFD: Int32, allowedBinaryNames: Set<String>) -> Bool {
        if allowedBinaryNames.contains(where: { entryKind(inFD: helperFD, name: $0) == .file }) { return true }
        guard case .opened(let nestedBinFD) = openDirNoFollow(parentFD: helperFD, name: "bin") else { return false }
        defer { close(nestedBinFD) }
        return allowedBinaryNames.contains(where: { entryKind(inFD: nestedBinFD, name: $0) == .file })
    }

    private static func cleanHelperDirectory(
        parentFD: Int32, name: String, displayURL: URL,
        allowedBinaryNames: Set<String>, readGo2RTCMetadata: Bool,
        currentAppBundleURL: URL?, processControl: ProcessControl,
        removedPaths: inout [String], terminatedPIDs: inout [Int32], failures: inout [String]
    ) async {
        let helperFD: Int32
        switch openDirNoFollow(parentFD: parentFD, name: name) {
        case .missing, .symlink: return
        case .notDirectory, .failed: failures.append("unexpected_type:\(name)"); return
        case .opened(let fd): helperFD = fd
        }
        defer { close(helperFD) }

        let canonicalDir = canonicalPath(forFD: helperFD, fallback: displayURL)
        var blocked = false, handledPIDs: Set<Int32> = []

        if readGo2RTCMetadata {
            for candidate in readGo2RTCRecordedProcesses(inFD: helperFD) {
                handledPIDs.insert(candidate.pid)
                if candidate.pid <= 1 || candidate.pid == getpid() {
                    blocked = true; failures.append("process_not_owned:\(name)"); continue
                }
                switch processControl.inspect(candidate.pid) {
                case .notRunning: continue
                case .unverifiable:
                    blocked = true; failures.append("process_unverifiable:\(name)")
                case .running(let snap):
                    guard matchesOwnedHelper(
                        snap, canonicalDir: canonicalDir, allowedNames: allowedBinaryNames,
                        expectedPath: candidate.executablePath,
                        expectedStartSeconds: candidate.startSeconds,
                        expectedStartMicroseconds: candidate.startMicroseconds,
                        allowBundledResourcePath: true, currentAppBundleURL: currentAppBundleURL
                    ) else {
                        blocked = true
                        let reason = snap.parentPID != 1 ? "process_has_live_parent" : "process_not_owned"
                        failures.append("\(reason):\(name)")
                        continue
                    }
                    if await terminateVerified(snap, using: processControl) { terminatedPIDs.append(snap.pid) }
                    else { blocked = true; failures.append("process_terminate_failed:\(name)") }
                }
            }
        }

        let scanDir = URL(fileURLWithPath: canonicalDir, isDirectory: true)
        if let scanned = processControl.listOwnedProcessesInDirectory(scanDir, allowedBinaryNames) {
            for snap in scanned where !handledPIDs.contains(snap.pid) {
                guard snap.pid > 1, snap.pid != getpid(),
                      matchesHelperPath(snap, canonicalDir: canonicalDir, allowedNames: allowedBinaryNames) else { continue }
                guard snap.parentPID == 1 else {
                    blocked = true; failures.append("process_has_live_parent:\(name)"); continue
                }
                if await terminateVerified(snap, using: processControl) { terminatedPIDs.append(snap.pid) }
                else { blocked = true; failures.append("process_terminate_failed:\(name)") }
            }
        } else if hasHelperBinaryFile(inFD: helperFD, allowedBinaryNames: allowedBinaryNames) {
            blocked = true; failures.append("process_scan_unavailable:\(name)")
        }

        guard !blocked else { return }
        if removeDirectoryContentsNoFollow(fd: helperFD),
           unlinkat(parentFD, name, AT_REMOVEDIR) == 0 || errno == ENOENT {
            removedPaths.append(displayURL.path)
        } else {
            failures.append("rmdir_failed:\(name)")
        }
    }

    private static func readSmallRegularFileNoFollow(inFD dirFD: Int32, name: String, maxBytes: Int = 8192) -> Data? {
        let fd = posixOpenAt(dirFD, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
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

    private static func readGo2RTCRecordedProcesses(inFD binFD: Int32) -> [RecordedProcess] {
        var byPID: [Int32: RecordedProcess] = [:]
        if let pidData = readSmallRegularFileNoFollow(inFD: binFD, name: "go2rtc.pid") {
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
        if let ownerData = readSmallRegularFileNoFollow(inFD: binFD, name: "go2rtc.owner"),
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

    private static func isTrustedBundledBinaryPath(
        _ resolvedExe: String, allowedNames: Set<String>, currentAppBundleURL: URL?
    ) -> Bool {
        let exeURL = URL(fileURLWithPath: resolvedExe)
        guard allowedNames.contains(exeURL.lastPathComponent) else { return false }
        let binDir = exeURL.deletingLastPathComponent()
        let resourcesDir = binDir.deletingLastPathComponent()
        let contentsDir = resourcesDir.deletingLastPathComponent()
        let bundleDir = contentsDir.deletingLastPathComponent()
        guard binDir.lastPathComponent == "bin", resourcesDir.lastPathComponent == "Resources",
              contentsDir.lastPathComponent == "Contents" else { return false }
        if let currentAppBundleURL,
           bundleDir.path == currentAppBundleURL.resolvingSymlinksInPath().standardizedFileURL.path {
            return true
        }
        return trustedBundledAppNames.contains(bundleDir.lastPathComponent)
    }

    private static func matchesHelperPath(
        _ snapshot: ProcessSnapshot, canonicalDir: String, allowedNames: Set<String>
    ) -> Bool {
        let rawExe = snapshot.executablePath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !rawExe.isEmpty else { return false }
        let resolvedExe = URL(fileURLWithPath: rawExe).resolvingSymlinksInPath().standardizedFileURL.path
        return resolvedExe.hasPrefix(canonicalDir)
            && allowedNames.contains(URL(fileURLWithPath: resolvedExe).lastPathComponent)
    }

    static func matchesOwnedHelper(
        _ snapshot: ProcessSnapshot, canonicalDir: String, allowedNames: Set<String>,
        expectedPath: String?, expectedStartSeconds: UInt64?, expectedStartMicroseconds: UInt64?,
        allowBundledResourcePath: Bool = false, currentAppBundleURL: URL? = nil
    ) -> Bool {
        guard snapshot.parentPID == 1 else { return false }
        let rawExe = snapshot.executablePath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !rawExe.isEmpty else { return false }
        let resolvedExe = URL(fileURLWithPath: rawExe).resolvingSymlinksInPath().standardizedFileURL.path
        let inCanonicalDir = resolvedExe.hasPrefix(canonicalDir)
            && allowedNames.contains(URL(fileURLWithPath: resolvedExe).lastPathComponent)
        let inTrustedBundle = allowBundledResourcePath && expectedPath != nil
            && isTrustedBundledBinaryPath(resolvedExe, allowedNames: allowedNames, currentAppBundleURL: currentAppBundleURL)
        guard inCanonicalDir || inTrustedBundle else { return false }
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
            startSeconds: after.pbi_start_tvsec, startMicroseconds: after.pbi_start_tvusec,
            parentPID: Int32(after.pbi_ppid)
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
                  matchesHelperPath(snap, canonicalDir: canonicalDir, allowedNames: allowedNames) else { return nil }
            return snap
        }
        #else
        return nil
        #endif
    }

    static func liveTerminate(
        pid: Int32, checkOwnership: @escaping @Sendable () -> ProcessOwnershipCheck
    ) async -> Bool {
        func sendAndWait(_ sig: Int32, polls: Int) async -> ProcessOwnershipCheck {
            let before = checkOwnership()
            guard before == .owned else { return before }
            _ = kill(pid, sig)
            for _ in 0..<polls {
                let state = checkOwnership()
                if state != .owned { return state }
                try? await Task.sleep(for: .milliseconds(50))
            }
            return checkOwnership()
        }
        let afterTerm = await sendAndWait(SIGTERM, polls: 15)
        if afterTerm != .owned { return afterTerm == .gone }
        return await sendAndWait(SIGKILL, polls: 10) == .gone
    }
}
