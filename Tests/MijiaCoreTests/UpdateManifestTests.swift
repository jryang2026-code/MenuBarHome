import CryptoKit
import Foundation
import Testing
@testable import MijiaCore

struct UpdateManifestTests {
    @Test("A manifest signed for an older version is a release version mismatch")
    func rejectsManifestSignedForOlderVersion() throws {
        let signed = try signedUpdateManifest(version: "1.1.6", package: Data("dmg-1.1.6".utf8))
        let result = UpdateManifest.accept(
            manifestBytes: signed.bytes,
            signatureText: signed.signatureText,
            trustedPublicKeysBase64: [signed.publicKey],
            releaseVersion: "1.1.8",
            runningVersion: "1.1.5",
            packageName: "MenuBarHome-1.1.6.dmg",
            packageDigest: SHA256Digest.hash(signed.package)
        )
        #expect(result == .failure(.releaseVersionMismatch))
    }

    @Test("The installed version is not newer when it equals the signed version")
    func rejectsSameRunningVersion() throws {
        let signed = try signedUpdateManifest(version: "1.1.6")
        let result = accept(signed, releaseVersion: "1.1.6", runningVersion: "1.1.6")
        #expect(result == .failure(.notNewer))
    }

    @Test("Changing the version text under the old signature is signature invalid")
    func rejectsVersionTextChangedUnderOldSignature() throws {
        let signed = try signedUpdateManifest(version: "1.1.6")
        var text = String(decoding: signed.bytes, as: UTF8.self)
        let range = try #require(text.range(of: "\"version\":\"1.1.6\""))
        text.replaceSubrange(range, with: "\"version\":\"9.9.9\"")
        let result = UpdateManifest.accept(
            manifestBytes: Data(text.utf8),
            signatureText: signed.signatureText,
            trustedPublicKeysBase64: [signed.publicKey],
            releaseVersion: "9.9.9",
            runningVersion: "1.0.0",
            packageName: "MenuBarHome-1.1.6.dmg",
            packageDigest: SHA256Digest.hash(signed.package)
        )
        #expect(result == .failure(.signatureInvalid))
    }

    @Test("A valid signature with different package bytes is a hash mismatch")
    func rejectsPackageBytesThatDoNotMatchTheManifest() throws {
        let signed = try signedUpdateManifest(version: "1.1.6")
        let tampered = Data("tampered-dmg".utf8)
        let result = accept(signed, releaseVersion: "1.1.6", runningVersion: "1.1.5", packageBytes: tampered)
        #expect(result == .failure(.hashMismatch(
            expected: SHA256Digest.hash(signed.package).hex,
            actual: SHA256Digest.hash(tampered).hex
        )))
    }

    @Test("key_id must equal the public key that verified the manifest")
    func rejectsKeyIDThatDiffersFromThePublicKey() throws {
        let key = Curve25519.Signing.PrivateKey()
        let other = Curve25519.Signing.PrivateKey().publicKey.rawRepresentation.base64EncodedString()
        let signed = try signedUpdateManifest(version: "1.1.6", keyID: other, signingKey: key)
        let result = accept(signed, releaseVersion: "1.1.6", runningVersion: "1.1.5")
        #expect(result == .failure(.keyIDMismatch))
    }

    @Test("A manifest signed by the overlap key is accepted during a rotation window")
    func acceptsAOverlapKeyDuringRotation() throws {
        let overlapKey = Curve25519.Signing.PrivateKey()
        let signed = try signedUpdateManifest(version: "1.1.6", signingKey: overlapKey)
        let primaryKey = Curve25519.Signing.PrivateKey().publicKey.rawRepresentation.base64EncodedString()
        let result = UpdateManifest.accept(
            manifestBytes: signed.bytes,
            signatureText: signed.signatureText,
            trustedPublicKeysBase64: [primaryKey, signed.publicKey],
            releaseVersion: "1.1.6",
            runningVersion: "1.1.5",
            packageName: signed.packageName,
            packageDigest: SHA256Digest.hash(signed.package)
        )
        guard case .success(let verified) = result else {
            Issue.record("expected the overlap key to verify, got \(result)")
            return
        }
        #expect(verified.versionText == "1.1.6")
    }

    @Test("A trusted key_id does not excuse a signature made by another trusted key")
    func rejectsSignatureByAnotherTrustedKey() throws {
        let signingKey = Curve25519.Signing.PrivateKey()
        let primaryKey = Curve25519.Signing.PrivateKey().publicKey.rawRepresentation.base64EncodedString()
        let signed = try signedUpdateManifest(version: "1.1.6", keyID: primaryKey, signingKey: signingKey)
        let result = UpdateManifest.accept(
            manifestBytes: signed.bytes,
            signatureText: signed.signatureText,
            trustedPublicKeysBase64: [primaryKey, signed.publicKey],
            releaseVersion: "1.1.6",
            runningVersion: "1.1.5",
            packageName: signed.packageName,
            packageDigest: SHA256Digest.hash(signed.package)
        )
        #expect(result == .failure(.keyIDMismatch))
    }

    @Test("A signature from a key outside the trusted set is invalid")
    func rejectsSignatureFromUntrustedKey() throws {
        let signed = try signedUpdateManifest(version: "1.1.6")
        let untrusted = Curve25519.Signing.PrivateKey().publicKey.rawRepresentation.base64EncodedString()
        let result = UpdateManifest.accept(
            manifestBytes: signed.bytes,
            signatureText: signed.signatureText,
            trustedPublicKeysBase64: [untrusted],
            releaseVersion: "1.1.6",
            runningVersion: "1.1.5",
            packageName: signed.packageName,
            packageDigest: SHA256Digest.hash(signed.package)
        )
        #expect(result == .failure(.signatureInvalid))
    }

    @Test("A running version below min_from is below the minimum")
    func rejectsRunningVersionBelowMinimum() throws {
        let signed = try signedUpdateManifest(version: "1.1.6", minFrom: "1.1.0")
        let result = accept(signed, releaseVersion: "1.1.6", runningVersion: "1.0.9")
        #expect(result == .failure(.belowMinimum(current: "1.0.9", minimum: "1.1.0")))
    }

    @Test("An empty signature is signature missing")
    func rejectsEmptySignature() throws {
        let signed = try signedUpdateManifest(version: "1.1.6")
        let result = UpdateManifest.accept(
            manifestBytes: signed.bytes,
            signatureText: "",
            trustedPublicKeysBase64: [signed.publicKey],
            releaseVersion: "1.1.6",
            runningVersion: "1.1.5",
            packageName: signed.packageName,
            packageDigest: SHA256Digest.hash(signed.package)
        )
        #expect(result == .failure(.signatureMissing))
    }

    @Test("A DMG name that disagrees with the manifest version is malformed")
    func rejectsDMGNameThatDisagreesWithVersion() throws {
        let signed = try signedUpdateManifest(version: "1.1.6", dmgFile: "MenuBarHome-1.1.7.dmg")
        let result = accept(signed, releaseVersion: "1.1.6", runningVersion: "1.1.5")
        #expect(result == .failure(.malformed))
    }

    @Test("Success returns the signed version text and the package name")
    func successReturnsSignedVersionAndPackageName() throws {
        let signed = try signedUpdateManifest(version: "1.1.7")
        let result = accept(signed, releaseVersion: "1.1.7", runningVersion: "1.1.6")
        guard case .success(let verified) = result else {
            Issue.record("expected success, got \(result)")
            return
        }
        #expect(verified.versionText == "1.1.7")
        #expect(verified.packageName == "MenuBarHome-1.1.7.dmg")
        #expect(verified.version == AppVersion("1.1.7"))
    }

    @Test("A macOS-only manifest (DMG alone) is accepted; a partial Windows list is not")
    func macOSOnlyManifestIsAcceptedButPartialWindowsListIsNot() throws {
        let macOSOnly = try signedUpdateManifest(version: "1.1.8", windowsEntries: 0)
        guard case .success(let verified) = accept(macOSOnly, releaseVersion: "1.1.8", runningVersion: "1.1.7") else {
            Issue.record("expected a macOS-only manifest to verify")
            return
        }
        #expect(verified.packageName == "MenuBarHome-1.1.8.dmg")

        let exeOnly = try signedUpdateManifest(version: "1.1.8", windowsEntries: 1)
        #expect(accept(exeOnly, releaseVersion: "1.1.8", runningVersion: "1.1.7") == .failure(.malformed))
    }

    @Test("1.0.10 is newer than 1.0.9")
    func numericCompareTreatsOneZeroTenAsNewer() throws {
        let signed = try signedUpdateManifest(version: "1.0.10")
        let result = accept(signed, releaseVersion: "1.0.10", runningVersion: "1.0.9")
        guard case .success(let verified) = result else {
            Issue.record("expected 1.0.10 to be newer than 1.0.9, got \(result)")
            return
        }
        #expect(verified.versionText == "1.0.10")
    }

    @Test("Single-arch macOS DMGs verify against Ed25519-signed arch_packages and reject cross-arch substitution")
    func singleArchPackagesVerifyAndRejectCrossArchSubstitution() throws {
        let universal = Data("universal-dmg-payload".utf8)
        let arm64Pkg = Data("arm64-dmg-payload".utf8)
        let x86Pkg = Data("x86_64-dmg-payload-longer".utf8)
        let signed = try signedMacOSArchManifest(
            version: "1.6.0", universalPackage: universal, arm64Package: arm64Pkg, x86_64Package: x86Pkg
        )
        func verify(_ pkgName: String, _ bytes: Data, size: Int64? = nil, arch: MacArchitecture?) -> Result<UpdateManifest.VerifiedUpdate, UpdateManifest.Failure> {
            UpdateManifest.accept(
                manifestBytes: signed.bytes, signatureText: signed.signatureText, trustedPublicKeysBase64: [signed.publicKey],
                releaseVersion: "1.6.0", runningVersion: "1.5.0", packageName: pkgName,
                packageDigest: SHA256Digest.hash(bytes), packageSizeBytes: size, targetArchitecture: arch
            )
        }

        if case .success(let verified) = verify("MenuBarHome-1.6.0-arm64.dmg", arm64Pkg, size: Int64(arm64Pkg.count), arch: .arm64) {
            #expect(verified.packageName == "MenuBarHome-1.6.0-arm64.dmg")
            #expect(verified.versionText == "1.6.0")
        } else {
            Issue.record("expected arm64 arch package to succeed")
        }
        if case .success(let verified) = verify("MenuBarHome-1.6.0-x86_64.dmg", x86Pkg, size: Int64(x86Pkg.count), arch: .x86_64) {
            #expect(verified.packageName == "MenuBarHome-1.6.0-x86_64.dmg")
        } else {
            Issue.record("expected x86_64 arch package to succeed")
        }
        if case .success(let verified) = verify("MenuBarHome-1.6.0.dmg", universal, arch: .arm64) {
            #expect(verified.packageName == "MenuBarHome-1.6.0.dmg")
        } else {
            Issue.record("expected universal fallback to succeed")
        }

        // Cross-arch substitution, nil targetArchitecture, wrong size, and swapped bytes all fail closed.
        #expect(verify("MenuBarHome-1.6.0-x86_64.dmg", x86Pkg, arch: .arm64) == .failure(.architectureMismatch(expected: "arm64", actual: "x86_64")))
        #expect(verify("MenuBarHome-1.6.0-arm64.dmg", arm64Pkg, arch: nil) == .failure(.architectureMismatch(expected: nil, actual: "arm64")))
        #expect(verify("MenuBarHome-1.6.0-arm64.dmg", arm64Pkg, size: Int64(arm64Pkg.count + 1), arch: .arm64) == .failure(.malformed))
        #expect(verify("MenuBarHome-1.6.0-arm64.dmg", universal, arch: .arm64) == .failure(.hashMismatch(
            expected: SHA256Digest.hash(arm64Pkg).hex, actual: SHA256Digest.hash(universal).hex
        )))

        // Classic v1 manifest without arch_packages rejects arch DMG as unexpectedPackage.
        let v1Signed = try signedUpdateManifest(version: "1.6.0", package: universal)
        #expect(UpdateManifest.accept(
            manifestBytes: v1Signed.bytes, signatureText: v1Signed.signatureText, trustedPublicKeysBase64: [v1Signed.publicKey],
            releaseVersion: "1.6.0", runningVersion: "1.5.0", packageName: "MenuBarHome-1.6.0-arm64.dmg",
            packageDigest: SHA256Digest.hash(arm64Pkg), targetArchitecture: .arm64
        ) == .failure(.unexpectedPackage))
    }

    @Test("Malformed arch_packages fails closed for arch DMGs and falls back cleanly only to signed universal sha256")
    func malformedArchPackagesFailsClosedForArchAndAllowsOnlySignedUniversal() throws {
        let key = Curve25519.Signing.PrivateKey()
        let pub = key.publicKey.rawRepresentation.base64EncodedString()
        let universal = Data("signed-universal-bytes".utf8)
        let universalHex = SHA256Digest.hash(universal).hex
        let arm64Bytes = Data("arm64-bytes".utf8)
        let arm64Hex = SHA256Digest.hash(arm64Bytes).hex

        let malformedPayloads = [
            "\"arch_packages\":\"not-an-object\"",
            "\"arch_packages\":{}",
            "\"arch_packages\":{\"macos_arm64\":{\"file\":\"MenuBarHome-1.6.0.dmg\",\"sha256\":\"\(arm64Hex)\",\"size\":11}}",
            "\"arch_packages\":{\"macos_arm64\":{\"file\":\"MenuBarHome-1.6.0-arm64.dmg\",\"sha256\":\"not-hex\",\"size\":11}}",
            "\"arch_packages\":{\"macos_arm64\":{\"file\":\"MenuBarHome-1.6.0-arm64.dmg\",\"sha256\":\"\(arm64Hex)\",\"size\":0}}",
            "\"arch_packages\":{\"macos_arm64\":{\"file\":\"MenuBarHome-1.6.0-arm64.dmg\",\"sha256\":\"\(arm64Hex)\",\"size\":1.5}}",
            "\"arch_packages\":{\"macos_arm64\":{\"file\":\"MenuBarHome-1.6.0-arm64.dmg\",\"sha256\":\"\(arm64Hex)\",\"size\":9223372036854775808}}",
            "\"arch_packages\":{\"macos_arm64\":{\"file\":\"MenuBarHome-1.6.0-arm64.dmg\",\"sha256\":\"\(arm64Hex)\",\"size\":true}}",
            "\"arch_packages\":{\"macos_typo\":{\"file\":\"MenuBarHome-1.6.0-arm64.dmg\",\"sha256\":\"\(arm64Hex)\",\"size\":11}}",
        ]

        for fragment in malformedPayloads {
            let body = "{\"version\":\"1.6.0\",\"min_from\":\"1.0.0\",\"key_id\":\"\(pub)\","
                + "\"files\":[{\"platform\":\"macos\",\"file\":\"MenuBarHome-1.6.0.dmg\",\"sha256\":\"\(universalHex)\"}],\(fragment)}\n"
            let bytes = Data(body.utf8)
            let sig = try key.signature(for: bytes).base64EncodedString() + "\n"
            func check(_ pkgName: String, _ payload: Data) -> Result<UpdateManifest.VerifiedUpdate, UpdateManifest.Failure> {
                UpdateManifest.accept(
                    manifestBytes: bytes, signatureText: sig, trustedPublicKeysBase64: [pub],
                    releaseVersion: "1.6.0", runningVersion: "1.5.0", packageName: pkgName,
                    packageDigest: SHA256Digest.hash(payload), targetArchitecture: .arm64
                )
            }

            #expect(check("MenuBarHome-1.6.0-arm64.dmg", arm64Bytes) == .failure(.malformed), "expected .malformed for \(fragment)")
            if case .success(let verified) = check("MenuBarHome-1.6.0.dmg", universal) {
                #expect(verified.packageName == "MenuBarHome-1.6.0.dmg")
            } else {
                Issue.record("expected signed universal DMG fallback to succeed for \(fragment)")
            }
            #expect(check("MenuBarHome-1.6.0.dmg", Data("wrong".utf8)) == .failure(.hashMismatch(
                expected: universalHex, actual: SHA256Digest.hash(Data("wrong".utf8)).hex
            )))
        }

        // Unknown future top-level keys and non-macOS arch_packages entries are ignored cleanly.
        let futureBody = "{\"schema\":2,\"version\":\"1.6.0\",\"min_from\":\"1.0.0\",\"key_id\":\"\(pub)\","
            + "\"files\":[{\"platform\":\"macos\",\"file\":\"MenuBarHome-1.6.0.dmg\",\"sha256\":\"\(universalHex)\"}],"
            + "\"arch_packages\":{\"macos_arm64\":{\"file\":\"MenuBarHome-1.6.0-arm64.dmg\",\"sha256\":\"\(arm64Hex)\",\"size\":\(arm64Bytes.count)},"
            + "\"windows_arm64\":{\"file\":\"MenuBarHome-1.6.0-windows-arm64.msi\",\"sha256\":\"\(arm64Hex)\"}}}\n"
        let futureBytes = Data(futureBody.utf8)
        let futureSig = try key.signature(for: futureBytes).base64EncodedString() + "\n"
        let futureResult = UpdateManifest.accept(
            manifestBytes: futureBytes, signatureText: futureSig, trustedPublicKeysBase64: [pub],
            releaseVersion: "1.6.0", runningVersion: "1.5.0", packageName: "MenuBarHome-1.6.0-arm64.dmg",
            packageDigest: SHA256Digest.hash(arm64Bytes), packageSizeBytes: Int64(arm64Bytes.count), targetArchitecture: .arm64
        )
        if case .success(let verified) = futureResult {
            #expect(verified.packageName == "MenuBarHome-1.6.0-arm64.dmg")
        } else {
            Issue.record("expected forward-compatible manifest to succeed, got \(futureResult)")
        }
    }
}

struct SignedUpdateManifest: Sendable {
    let bytes: Data
    let signatureText: String
    let publicKey: String
    let package: Data
    let packageName: String
}

func signedUpdateManifest(
    version: String,
    minFrom: String = "1.0.0",
    package: Data = Data("dmg-bytes".utf8),
    exeDigest: String = String(repeating: "b", count: 64),
    msiDigest: String = String(repeating: "c", count: 64),
    windowsEntries: Int = 2,
    keyID: String? = nil,
    dmgFile: String? = nil,
    signingKey: Curve25519.Signing.PrivateKey? = nil
) throws -> SignedUpdateManifest {
    let key = signingKey ?? Curve25519.Signing.PrivateKey()
    let publicKey = key.publicKey.rawRepresentation.base64EncodedString()
    let dmgName = dmgFile ?? "MenuBarHome-\(version).dmg"
    let entries = [
        "{\"platform\":\"macos\",\"file\":\"\(dmgName)\",\"sha256\":\"\(SHA256Digest.hash(package).hex)\"}",
        "{\"platform\":\"windows\",\"file\":\"MenuBarHome-\(version)-windows-x64-setup.exe\",\"sha256\":\"\(exeDigest)\"}",
        "{\"platform\":\"windows\",\"file\":\"MenuBarHome-\(version)-windows-x64.msi\",\"sha256\":\"\(msiDigest)\"}",
    ].prefix(1 + windowsEntries)
    let body = "{\"version\":\"\(version)\",\"min_from\":\"\(minFrom)\",\"key_id\":\"\(keyID ?? publicKey)\",\"files\":["
        + entries.joined(separator: ",") + "]}\n"
    let bytes = Data(body.utf8)
    let signatureText = try key.signature(for: bytes).base64EncodedString() + "\n"
    return SignedUpdateManifest(
        bytes: bytes,
        signatureText: signatureText,
        publicKey: publicKey,
        package: package,
        packageName: "MenuBarHome-\(version).dmg"
    )
}

func signedMacOSArchManifest(
    version: String, minFrom: String = "1.0.0",
    universalPackage: Data = Data("universal-dmg".utf8),
    arm64Package: Data = Data("arm64-dmg".utf8),
    x86_64Package: Data = Data("x86_64-dmg".utf8),
    keyID: String? = nil, signingKey: Curve25519.Signing.PrivateKey? = nil
) throws -> SignedUpdateManifest {
    let key = signingKey ?? Curve25519.Signing.PrivateKey()
    let publicKey = key.publicKey.rawRepresentation.base64EncodedString()
    let body = "{\"version\":\"\(version)\",\"min_from\":\"\(minFrom)\",\"key_id\":\"\(keyID ?? publicKey)\","
        + "\"files\":[{\"platform\":\"macos\",\"file\":\"MenuBarHome-\(version).dmg\",\"sha256\":\"\(SHA256Digest.hash(universalPackage).hex)\"}],"
        + "\"arch_packages\":{\"macos_arm64\":{\"file\":\"MenuBarHome-\(version)-arm64.dmg\",\"sha256\":\"\(SHA256Digest.hash(arm64Package).hex)\",\"size\":\(arm64Package.count)},"
        + "\"macos_x86_64\":{\"file\":\"MenuBarHome-\(version)-x86_64.dmg\",\"sha256\":\"\(SHA256Digest.hash(x86_64Package).hex)\",\"size\":\(x86_64Package.count)}}}\n"
    let bytes = Data(body.utf8)
    let signatureText = try key.signature(for: bytes).base64EncodedString() + "\n"
    return SignedUpdateManifest(bytes: bytes, signatureText: signatureText, publicKey: publicKey, package: arm64Package, packageName: "MenuBarHome-\(version)-arm64.dmg")
}

private func accept(
    _ signed: SignedUpdateManifest,
    releaseVersion: String,
    runningVersion: String,
    packageBytes: Data? = nil
) -> Result<UpdateManifest.VerifiedUpdate, UpdateManifest.Failure> {
    UpdateManifest.accept(
        manifestBytes: signed.bytes,
        signatureText: signed.signatureText,
        trustedPublicKeysBase64: [signed.publicKey],
        releaseVersion: releaseVersion,
        runningVersion: runningVersion,
        packageName: signed.packageName,
        packageDigest: SHA256Digest.hash(packageBytes ?? signed.package)
    )
}
