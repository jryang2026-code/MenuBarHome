import Foundation
#if canImport(Darwin)
import Darwin
#endif

public enum MacArchitecture: String, CaseIterable, Equatable, Hashable, Sendable {
    case arm64
    case x86_64

    public var manifestKey: String { "macos_\(rawValue)" }

    public func packageFileName(version: String) -> String { "MenuBarHome-\(version)-\(rawValue).dmg" }

    public static func packageArchitecture(forFileName fileName: String, version: String) -> MacArchitecture? {
        allCases.first { fileName == $0.packageFileName(version: version) }
    }

    /// Native hardware architecture of the running Mac (returns `.arm64` under Rosetta 2 on Apple Silicon).
    public static var current: MacArchitecture {
        #if os(macOS)
        #if arch(arm64)
        return .arm64
        #elseif arch(x86_64)
        return isProcessTranslatedUnderRosetta() ? .arm64 : .x86_64
        #else
        return .arm64
        #endif
        #elseif arch(arm64)
        return .arm64
        #else
        return .x86_64
        #endif
    }

    public static func isProcessTranslatedUnderRosetta() -> Bool {
        #if os(macOS)
        var translated: Int32 = 0
        var size = MemoryLayout<Int32>.size
        if sysctlbyname("sysctl.proc_translated", &translated, &size, nil, 0) == 0 {
            return translated == 1
        }
        #endif
        return false
    }
}

public enum UpdateManifest {
    public struct VerifiedUpdate: Equatable, Sendable {
        public let version: AppVersion
        public let versionText: String
        public let packageName: String

        fileprivate init(version: AppVersion, versionText: String, packageName: String) {
            self.version = version
            self.versionText = versionText
            self.packageName = packageName
        }
    }

    public enum Failure: Error, Equatable, Sendable {
        case signatureMissing
        case malformed
        case signatureInvalid
        case keyIDMismatch
        case releaseVersionMismatch
        case notNewer
        case belowMinimum(current: String, minimum: String)
        case architectureMismatch(expected: String?, actual: String)
        case unexpectedPackage
        case hashMismatch(expected: String, actual: String)
    }

    /// Accepts a manifest only when its signature verifies under one of `trustedPublicKeysBase64`
    /// and its `key_id` names that same key. More than one key is a rotation overlap window;
    /// see `docs/security/update-signing-key-rotation.md`.
    public static func accept(
        manifestBytes: Data,
        signatureText: String,
        trustedPublicKeysBase64: [String],
        releaseVersion: String,
        runningVersion: String,
        packageName: String,
        packageDigest: SHA256Digest,
        packageSizeBytes: Int64? = nil,
        targetArchitecture: MacArchitecture? = .current
    ) -> Result<VerifiedUpdate, Failure> {
        let signature = signatureText.trimmingCharacters(in: .whitespacesAndNewlines)
        if signature.isEmpty {
            return .failure(.signatureMissing)
        }
        if manifestBytes.count > 4096 || signature.utf8.count > 256 {
            return .failure(.malformed)
        }
        let verifyingKeys = trustedPublicKeysBase64.filter {
            UpdateSignature.verify(
                signatureBase64: signature,
                publicKeyBase64: $0,
                data: manifestBytes
            )
        }
        guard !verifyingKeys.isEmpty else {
            return .failure(.signatureInvalid)
        }
        guard let parsed = parse(manifestBytes) else {
            return .failure(.malformed)
        }
        guard verifyingKeys.contains(parsed.keyID) else {
            return .failure(.keyIDMismatch)
        }
        guard parsed.versionText == releaseVersion else {
            return .failure(.releaseVersionMismatch)
        }
        guard let signedVersion = AppVersion(parsed.versionText),
              let running = AppVersion(runningVersion),
              running < signedVersion else {
            return .failure(.notNewer)
        }
        guard let floor = AppVersion(parsed.minFrom) else {
            return .failure(.malformed)
        }
        guard running >= floor else {
            return .failure(.belowMinimum(current: runningVersion, minimum: parsed.minFrom))
        }

        if let pkgArch = MacArchitecture.packageArchitecture(forFileName: packageName, version: parsed.versionText) {
            guard targetArchitecture == pkgArch else {
                return .failure(.architectureMismatch(expected: targetArchitecture?.rawValue, actual: pkgArch.rawValue))
            }
            if parsed.archPackagesMalformed { return .failure(.malformed) }
            guard let archEntry = parsed.archPackages[pkgArch], archEntry.file == packageName else {
                return .failure(.unexpectedPackage)
            }
            guard packageDigest.hex == archEntry.sha256 else {
                return .failure(.hashMismatch(expected: archEntry.sha256, actual: packageDigest.hex))
            }
            if let packageSizeBytes, packageSizeBytes != archEntry.size { return .failure(.malformed) }
            return .success(VerifiedUpdate(version: signedVersion, versionText: parsed.versionText, packageName: packageName))
        }

        guard let entry = parsed.files.first(where: { $0.file == packageName }) else {
            return .failure(.unexpectedPackage)
        }
        guard packageDigest.hex == entry.sha256 else {
            return .failure(.hashMismatch(expected: entry.sha256, actual: packageDigest.hex))
        }
        return .success(VerifiedUpdate(
            version: signedVersion,
            versionText: parsed.versionText,
            packageName: packageName
        ))
    }

    static func isReleaseVersionText(_ text: String) -> Bool {
        let parts = text.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3 else { return false }
        return parts.allSatisfy { part in
            !part.isEmpty && part.utf8.allSatisfy { (48...57).contains($0) }
        }
    }

    private struct ParsedFile {
        let file: String
        let sha256: String
    }

    private struct ParsedArchPackage {
        let file: String
        let sha256: String
        let size: Int64
    }

    private struct Parsed {
        let versionText: String
        let minFrom: String
        let keyID: String
        let files: [ParsedFile]
        let archPackages: [MacArchitecture: ParsedArchPackage]
        let archPackagesMalformed: Bool
    }

    private static let maxArchPackageBytes: Int64 = 256 * 1024 * 1024

    private static func parse(_ data: Data) -> Parsed? {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        let requiredKeys: Set<String> = ["version", "min_from", "key_id", "files"]
        guard requiredKeys.isSubset(of: object.keys),
              let version = object["version"] as? String,
              isReleaseVersionText(version),
              let minFrom = object["min_from"] as? String,
              isReleaseVersionText(minFrom),
              let keyID = object["key_id"] as? String,
              let rawFiles = object["files"] as? [[String: Any]],
              // 3 files: a full release. 1 file: a macOS-only release (or the companion macOS arch manifest).
              // Order is fixed either way, so the universal DMG is always first.
              rawFiles.count == 3 || rawFiles.count == 1,
              let signedVersion = AppVersion(version),
              let floor = AppVersion(minFrom),
              floor <= signedVersion else {
            return nil
        }
        let expected: [(platform: String, file: String)] = [
            ("macos", "MenuBarHome-\(version).dmg"),
            ("windows", "MenuBarHome-\(version)-windows-x64-setup.exe"),
            ("windows", "MenuBarHome-\(version)-windows-x64.msi"),
        ]
        var files: [ParsedFile] = []
        for (index, raw) in rawFiles.enumerated() {
            guard Set(raw.keys) == ["platform", "file", "sha256"],
                  let platform = raw["platform"] as? String,
                  let name = raw["file"] as? String,
                  let sha256 = raw["sha256"] as? String,
                  platform == expected[index].platform,
                  name == expected[index].file,
                  isLowercaseSHA256(sha256) else {
                return nil
            }
            files.append(ParsedFile(file: name, sha256: sha256))
        }

        let (archPackages, archPackagesMalformed) = parseArchPackages(object["arch_packages"], version: version)
        return Parsed(
            versionText: version,
            minFrom: minFrom,
            keyID: keyID,
            files: files,
            archPackages: archPackages,
            archPackagesMalformed: archPackagesMalformed
        )
    }

    private static func parseArchPackages(
        _ rawValue: Any?,
        version: String
    ) -> (packages: [MacArchitecture: ParsedArchPackage], malformed: Bool) {
        guard let rawValue else {
            return ([:], false)
        }
        guard let dict = rawValue as? [String: Any], !dict.isEmpty else {
            return ([:], true)
        }
        var parsed: [MacArchitecture: ParsedArchPackage] = [:]
        for (key, entryAny) in dict {
            guard let entry = entryAny as? [String: Any] else {
                return ([:], true)
            }
            guard let arch = MacArchitecture.allCases.first(where: { $0.manifestKey == key }) else {
                // Unknown future platform keys (e.g. windows_arm64) are ignored as long as they are objects,
                // while unknown macOS_* keys fail closed so typos cannot silently mask an arch entry.
                if key.hasPrefix("macos") {
                    return ([:], true)
                }
                continue
            }
            let requiredEntryKeys: Set<String> = ["file", "sha256", "size"]
            guard requiredEntryKeys.isSubset(of: entry.keys),
                  let file = entry["file"] as? String,
                  file == arch.packageFileName(version: version),
                  let sha256 = entry["sha256"] as? String,
                  isLowercaseSHA256(sha256),
                  let size = positiveInt64(entry["size"]),
                  size <= maxArchPackageBytes else {
                return ([:], true)
            }
            parsed[arch] = ParsedArchPackage(file: file, sha256: sha256, size: size)
        }
        return (parsed, false)
    }

    private static func positiveInt64(_ raw: Any?) -> Int64? {
        guard let raw, !String(describing: type(of: raw)).contains("Bool") else { return nil }
        if let value = raw as? Int64 { return value > 0 ? value : nil }
        if let value = raw as? Int { return value > 0 ? Int64(value) : nil }
        if let value = raw as? UInt64 { return value > 0 && value <= UInt64(Int64.max) ? Int64(value) : nil }
        if let number = raw as? NSNumber {
            let d = number.doubleValue
            guard d.isFinite, d > 0, d.rounded(.towardZero) == d, d < 9_223_372_036_854_775_808.0 else { return nil }
            let i = number.int64Value
            return i > 0 ? i : nil
        }
        return nil
    }

    private static func isLowercaseSHA256(_ text: String) -> Bool {
        text.utf8.count == 64 && text.utf8.allSatisfy { byte in
            (48...57).contains(byte) || (97...102).contains(byte)
        }
    }
}
