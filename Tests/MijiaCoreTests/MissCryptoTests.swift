import CryptoKit
import Foundation
import Testing
@testable import MijiaCore

/// Known-answer vectors for the MISS payload crypto (ADR-0027 phase 0). ChaCha20 vectors are
/// RFC 8439 and were re-derived with OpenSSL `chacha20`; X25519 is RFC 7748 §6.1; HSalsa20 and
/// `crypto_box_beforenm` are the NaCl `core1`/`core2` test values.
struct MissCryptoTests {
    private func hex(_ text: String) -> Data { try! MissCrypto.decodeHex(text) }
    private let sequentialKey = Data(0..<32)

    @Test func chacha20MatchesRFC8439ZeroKeyBlock() {
        let out = MissCrypto.chacha20(key: Data(count: 32), nonce: Data(count: 12), counter: 0, input: Data(count: 64))
        #expect(MissCrypto.encodeHex(out) == "76b8e0ada0f13d90405d6ae55386bd28bdd219b8a08ded1aa836efcc8b770dc7"
            + "da41597c5157488d7724e03fb8d84a376a43b8f41518a11cc387b669b2ee6586")
    }

    @Test func chacha20MatchesRFC8439Section242() {
        let plaintext = Data("Ladies and Gentlemen of the class of '99: If I could offer you only one tip for the future, sunscreen would be it.".utf8)
        let out = MissCrypto.chacha20(key: sequentialKey, nonce: hex("000000000000004a00000000"), counter: 1, input: plaintext)
        #expect(MissCrypto.encodeHex(out) == "6e2e359a2568f98041ba0728dd0d6981e97e7aec1d4360c20a27afccfd9fae0b"
            + "f91b65c5524733ab8f593dabcd62b3571639d624e65152ab8f530c359f0861d8"
            + "07ca0dbf500d6a6156a38e088a22b65e52bc514d16ccf806818ce91ab77937365a"
            + "f90bbf74a35be6b40b8eedf2785e42874d")
    }

    @Test func hsalsa20MatchesNaClCore2() {
        let out = MissCrypto.hsalsa20(
            key: hex("1b27556473e985d462cd51197a9a46c76009549eac6474f206c4ee0844f68389"),
            nonce: hex("69696ee955b62b73cd62bda875fc73d6")
        )
        #expect(MissCrypto.encodeHex(out) == "dc908dda0b9344a953629b733820778880f3ceb421bb61b91cbd4c3e66256ce4")
    }

    @Test func sharedKeyMatchesNaClBoxBeforenm() throws {
        let alice = try Curve25519.KeyAgreement.PrivateKey(
            rawRepresentation: hex("77076d0a7318a57d3c16c17251b26645df4c2f87ebc0992ab177fba51db92c2a")
        )
        let bob = hex("de9edb7d7b7dc1b4d35b61c2ece435373f8343c85b78674dadfc7e146f882b4f")
        let key = try MissCrypto.sharedKey(devicePublicKey: bob, clientPrivateKey: alice)
        #expect(MissCrypto.encodeHex(key) == "1b27556473e985d462cd51197a9a46c76009549eac6474f206c4ee0844f68389")
    }

    @Test func missWireFormatPrefixesNonceAndUsesCounterZero() throws {
        let plaintext = Data(#"MISS {"videoquality":2,"enableaudio":0} + enough bytes to cross a 64-byte block"#.utf8)
        let wire = try MissCrypto.encode(plaintext, key: sequentialKey, nonce: hex("0001020304050607"))
        #expect(MissCrypto.encodeHex(wire) == "0001020304050607"
            + "bad1f2dad1eec41feb743a94157ed6191623e4812c30d0b1896fcd34943fa2b4"
            + "50cd3b59490b3b611b62ac2a6f3c700125b1c72d8f6f73853636762e449b573a"
            + "5920bdae0bde4ce07b04267b13e9b5")
        #expect(try MissCrypto.decode(wire, key: sequentialKey) == plaintext)
        #expect(try MissCrypto.decode((Data([0xFF]) + wire).dropFirst(), key: sequentialKey) == plaintext)
    }

    @Test func randomNonceRoundTripsAndRejectsMalformedInput() throws {
        let wire = try MissCrypto.encode(Data([1, 2, 3]), key: sequentialKey)
        #expect(wire.count == 11)
        #expect(try MissCrypto.decode(wire, key: sequentialKey) == Data([1, 2, 3]))
        #expect(throws: MissCrypto.Failure.truncated) { try MissCrypto.decode(Data(count: 7), key: sequentialKey) }
        #expect(throws: MissCrypto.Failure.badKeyLength) { try MissCrypto.decode(Data(count: 9), key: Data(count: 16)) }
        #expect(throws: MissCrypto.Failure.badHex) { try MissCrypto.decodeHex("abc") }
        #expect(throws: MissCrypto.Failure.badHex) { try MissCrypto.decodeHex("zz") }
        #expect(throws: MissCrypto.Failure.badKeyLength) {
            try MissCrypto.sharedKey(devicePublicKey: Data(count: 31), clientPrivateKey: .init())
        }
    }
}
