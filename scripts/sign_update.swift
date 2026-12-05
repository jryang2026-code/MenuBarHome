#!/usr/bin/env swift
import CryptoKit
import Foundation

// 私钥格式（MENUBARMIJIA_UPDATE_SIGNING_KEY，二选一）：
//   1. 32 字节 raw seed 的 base64（推荐；44 字符）
//   2. PKCS#8 PEM（OpenSSL 导出的私钥；从 DER 尾部取 32 字节）
//
// 私钥只应保存在离线介质或发布机的 secret 里，绝不提交到仓库。生成一对新密钥可用：
//   swift -e 'import CryptoKit; let k = Curve25519.Signing.PrivateKey(); print("private:", k.rawRepresentation.base64EncodedString()); print("public:", k.publicKey.rawRepresentation.base64EncodedString())'
// 轮换与吊销流程见 docs/security/update-signing-key-rotation.md：本脚本签名时使用的私钥
// 必须对应 UpdateChecker.updateSigningPublicKeyBase64（当前签名密钥），过渡公钥只用于验签。

// 与 Sources/MijiaCore/UpdateChecker.swift 的 updateSigningPublicKeyBase64 保持一致；
// 轮换密钥时两处一起改，否则这里会拒绝签名。
let expectedPublicKeyBase64 = "rLwWXuP0sOZvgd/KusLTTmBXN9DAZ9EzPBNhFSn9yUo="
let keychainService = "com.jryang1997.release-signing.ed25519"
let keychainAccount = "update-seed-base64"

enum SigningError: Error, CustomStringConvertible {
    case usage
    case missingKey
    case invalidKey(String)
    case keyMismatch(String)
    case invalidPackage(String)
    case writeFailed(String)

    var description: String {
        switch self {
        case .usage:
            return "用法：swift scripts/sign_update.swift --min-from <x.y.z> <DMG> [<EXE> <MSI>] [--dmg-arm64 <ARM64_DMG> --dmg-x86-64 <X86_64_DMG>]；或 --verify <清单> <签名>"
        case .missingKey:
            return "缺少环境变量 MENUBARMIJIA_UPDATE_SIGNING_KEY（32 字节 seed 的 base64 或 PKCS#8 PEM）"
        case .invalidKey(let detail):
            return "私钥无效：\(detail)"
        case .keyMismatch(let detail):
            return "私钥与 App 内置公钥不匹配：\(detail)"
        case .invalidPackage(let detail):
            return "安装包无效：\(detail)"
        case .writeFailed(let detail):
            return "写入签名文件失败：\(detail)"
        }
    }
}

func decodeSeed(_ raw: String) throws -> Data {
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { throw SigningError.missingKey }

    if trimmed.contains("-----BEGIN") {
        let payload = trimmed
            .split(whereSeparator: { $0.isNewline })
            .filter { !$0.hasPrefix("-----") }
            .joined()
        guard let der = Data(base64Encoded: payload, options: .ignoreUnknownCharacters), der.count >= 32 else {
            throw SigningError.invalidKey("PKCS#8 PEM 不是合法的 base64 DER")
        }
        return Data(der.suffix(32))
    }

    guard let seed = Data(base64Encoded: trimmed, options: .ignoreUnknownCharacters), seed.count == 32 else {
        throw SigningError.invalidKey("必须是 32 字节 seed 的 base64 或 PKCS#8 PEM")
    }
    return seed
}

func readKeyFromKeychain() -> String? {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/security")
    process.arguments = [
        "find-generic-password",
        "-s", keychainService,
        "-a", keychainAccount,
        "-w"
    ]
    let out = Pipe()
    process.standardOutput = out
    process.standardError = Pipe()
    do {
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { return nil }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        guard let str = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !str.isEmpty else { return nil }
        return str
    } catch {
        return nil
    }
}

func isReleaseVersion(_ text: String) -> Bool {
    let parts = text.split(separator: ".", omittingEmptySubsequences: false)
    guard parts.count == 3 else { return false }
    return parts.allSatisfy { part in
        !part.isEmpty && part.utf8.allSatisfy { (48...57).contains($0) }
    }
}

func versionFromDMG(_ url: URL) throws -> String {
    let name = url.lastPathComponent
    let prefix = "MenuBarHome-"
    let suffix = ".dmg"
    guard name.hasPrefix(prefix), name.hasSuffix(suffix) else {
        throw SigningError.invalidPackage("DMG 文件名必须是 MenuBarHome-<version>.dmg")
    }
    let version = String(name.dropFirst(prefix.count).dropLast(suffix.count))
    guard isReleaseVersion(version) else {
        throw SigningError.invalidPackage("DMG 版本不是 x.y.z：\(version)")
    }
    return version
}

/// `--verify <manifest> <signature>`: checks a signed manifest against the built-in public key
/// without touching the private key, so a release can be re-checked right before it is published.
func verify(manifestPath: String, signaturePath: String) throws {
    let manifest = try Data(contentsOf: URL(fileURLWithPath: manifestPath))
    let signatureText = try String(contentsOf: URL(fileURLWithPath: signaturePath), encoding: .utf8)
    guard let signature = Data(base64Encoded: signatureText.trimmingCharacters(in: .whitespacesAndNewlines)),
          let keyData = Data(base64Encoded: expectedPublicKeyBase64) else {
        throw SigningError.invalidPackage("签名或内置公钥不是合法 base64")
    }
    let publicKey = try Curve25519.Signing.PublicKey(rawRepresentation: keyData)
    guard publicKey.isValidSignature(signature, for: manifest) else {
        throw SigningError.invalidPackage("签名与清单不匹配")
    }
    print("✅ 签名有效：\(manifestPath)")
}

func signManifestFile(at manifestURL: URL, using key: Curve25519.Signing.PrivateKey) throws -> URL {
    let manifestBytes: Data
    do {
        manifestBytes = try Data(contentsOf: manifestURL)
    } catch {
        throw SigningError.invalidPackage(error.localizedDescription)
    }
    let signature = try key.signature(for: manifestBytes)
    let signatureURL = URL(fileURLWithPath: manifestURL.path + ".ed25519.sig")
    do {
        try (signature.base64EncodedString() + "\n").write(to: signatureURL, atomically: true, encoding: .utf8)
    } catch {
        throw SigningError.writeFailed(error.localizedDescription)
    }
    return signatureURL
}

func main() throws {
    let arguments = Array(CommandLine.arguments.dropFirst())
    if arguments.count == 3, arguments[0] == "--verify" {
        try verify(manifestPath: arguments[1], signaturePath: arguments[2])
        return
    }
    guard arguments.count >= 3, arguments[0] == "--min-from" else { throw SigningError.usage }
    let minFrom = arguments[1]
    guard isReleaseVersion(minFrom) else {
        throw SigningError.invalidPackage("--min-from 必须是 x.y.z")
    }
    var positional: [String] = []
    var explicitArmPath: String?
    var explicitX86Path: String?
    var index = 2
    while index < arguments.count {
        switch arguments[index] {
        case "--dmg-arm64":
            guard index + 1 < arguments.count, explicitArmPath == nil else { throw SigningError.usage }
            explicitArmPath = arguments[index + 1]; index += 2
        case "--dmg-x86-64":
            guard index + 1 < arguments.count, explicitX86Path == nil else { throw SigningError.usage }
            explicitX86Path = arguments[index + 1]; index += 2
        case let flag where flag.hasPrefix("--"):
            throw SigningError.usage
        default:
            positional.append(arguments[index]); index += 1
        }
    }
    // 3 个位置参数：完整发布（DMG + EXE + MSI）；1 个位置参数：仅 macOS 发布（只有 DMG）。
    guard positional.count == 3 || positional.count == 1 else { throw SigningError.usage }
    guard (explicitArmPath == nil) == (explicitX86Path == nil) else {
        throw SigningError.invalidPackage("--dmg-arm64 与 --dmg-x86-64 必须成对提供")
    }
    let dmgURL = URL(fileURLWithPath: positional[0])
    let exeURL = positional.count == 3 ? URL(fileURLWithPath: positional[1]) : nil
    let msiURL = positional.count == 3 ? URL(fileURLWithPath: positional[2]) : nil
    guard let rawKey = ProcessInfo.processInfo.environment["MENUBARMIJIA_UPDATE_SIGNING_KEY"] ?? readKeyFromKeychain() else {
        throw SigningError.missingKey
    }

    let seed = try decodeSeed(rawKey)
    let key = try Curve25519.Signing.PrivateKey(rawRepresentation: seed)
    let publicKey = key.publicKey.rawRepresentation.base64EncodedString()
    guard publicKey == expectedPublicKeyBase64 else {
        throw SigningError.keyMismatch("私钥对应的公钥 \(publicKey) 与 App 内置公钥不一致，客户端会拒绝该更新")
    }

    let version = try versionFromDMG(dmgURL)
    let baseDir = dmgURL.deletingLastPathComponent()
    let arm64Name = "MenuBarHome-\(version)-arm64.dmg"
    let x86_64Name = "MenuBarHome-\(version)-x86_64.dmg"
    let arm64DMGURL: URL?
    let x86_64DMGURL: URL?
    if let explicitArmPath, let explicitX86Path {
        let armURL = URL(fileURLWithPath: explicitArmPath)
        let x86URL = URL(fileURLWithPath: explicitX86Path)
        guard armURL.lastPathComponent == arm64Name, x86URL.lastPathComponent == x86_64Name else {
            throw SigningError.invalidPackage("单架构 DMG 文件名必须是 \(arm64Name) 与 \(x86_64Name)")
        }
        arm64DMGURL = armURL; x86_64DMGURL = x86URL
    } else {
        let armURL = baseDir.appendingPathComponent(arm64Name)
        let x86URL = baseDir.appendingPathComponent(x86_64Name)
        let hasArm = FileManager.default.fileExists(atPath: armURL.path)
        let hasX86 = FileManager.default.fileExists(atPath: x86URL.path)
        guard hasArm == hasX86 else {
            throw SigningError.invalidPackage("目录中仅存在单个架构 DMG，必须同时提供 \(arm64Name) 与 \(x86_64Name)")
        }
        arm64DMGURL = hasArm ? armURL : nil; x86_64DMGURL = hasX86 ? x86URL : nil
    }

    let exeName = "MenuBarHome-\(version)-windows-x64-setup.exe"
    let msiName = "MenuBarHome-\(version)-windows-x64.msi"
    if let exeURL, let msiURL {
        guard exeURL.lastPathComponent == exeName, msiURL.lastPathComponent == msiName else {
            throw SigningError.invalidPackage("EXE 与 MSI 必须带上与 DMG 相同的版本")
        }
    }
    for package in [dmgURL, arm64DMGURL, x86_64DMGURL, exeURL, msiURL].compactMap({ $0 }) {
        let leftover = package.appendingPathExtension("ed25519.sig")
        if FileManager.default.fileExists(atPath: leftover.path) {
            throw SigningError.invalidPackage("目录里还有旧的安装包签名 \(leftover.lastPathComponent)，请先删除")
        }
    }
    let archManifestURL = baseDir.appendingPathComponent("MenuBarHome-\(version)-macos.update.json")
    if arm64DMGURL == nil {
        for stale in [archManifestURL, URL(fileURLWithPath: archManifestURL.path + ".ed25519.sig")]
            where FileManager.default.fileExists(atPath: stale.path) {
            throw SigningError.invalidPackage("目录中残留旧的单架构更新清单 \(stale.lastPathComponent)，请同时提供单架构 DMG 或先清理")
        }
    }

    let encoder = Process()
    encoder.executableURL = URL(fileURLWithPath: "/usr/bin/env")
    let manifestTool = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .appendingPathComponent("update_manifest.py")
    encoder.arguments = [
        "python3", manifestTool.path, "encode",
        "--min-from", minFrom,
        "--dmg", dmgURL.path,
    ]
    if let arm64DMGURL, let x86_64DMGURL {
        encoder.arguments? += ["--dmg-arm64", arm64DMGURL.path, "--dmg-x86-64", x86_64DMGURL.path]
    }
    if let exeURL, let msiURL {
        encoder.arguments? += ["--exe", exeURL.path, "--msi", msiURL.path]
    }
    var environment: [String: String] = [:]
    if let path = ProcessInfo.processInfo.environment["PATH"] {
        environment["PATH"] = path
    }
    encoder.environment = environment
    let encoderError = Pipe()
    encoder.standardError = encoderError
    encoder.standardOutput = FileHandle.nullDevice
    try encoder.run()
    encoder.waitUntilExit()
    if encoder.terminationStatus != 0 {
        let detail = String(data: encoderError.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        throw SigningError.invalidPackage(detail.isEmpty ? "update_manifest.py encode 失败" : detail)
    }

    let manifestURL = baseDir.appendingPathComponent("MenuBarHome-\(version).update.json")
    let signatureURL = try signManifestFile(at: manifestURL, using: key)
    print("✅ 已生成 \(manifestURL.path)")
    print("✅ 已生成 \(signatureURL.path)")
    if arm64DMGURL != nil {
        let archSigURL = try signManifestFile(at: archManifestURL, using: key)
        print("✅ 已生成 \(archManifestURL.path)")
        print("✅ 已生成 \(archSigURL.path)")
    }
    print("   公钥（与 App 内置值一致）：\(publicKey)")
}

do {
    try main()
} catch {
    try? FileHandle.standardError.write(contentsOf: Data("❌ \(error)\n".utf8))
    exit(1)
}
