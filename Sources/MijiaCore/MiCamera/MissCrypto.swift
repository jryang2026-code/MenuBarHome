import CryptoKit
import Foundation

/// MISS payload crypto, wire-compatible with go2rtc v1.10.0 `pkg/xiaomi/crypto`:
/// the shared key is NaCl `box.Precompute` (X25519, then HSalsa20 with a zero nonce), and every
/// payload is `nonce8 || ChaCha20(key, nonce12 = 0000 || nonce8, counter 0)`.
///
/// The cipher is deliberately the unauthenticated stream: tampering is not detectable here, so
/// callers must bound every length they parse from decrypted bytes.
public enum MissCrypto {
    public static let nonceLength = 8

    public enum Failure: Error, Equatable, Sendable {
        case badKeyLength
        case badHex
        case truncated
    }

    /// NaCl `crypto_box_beforenm`: HSalsa20 over the raw X25519 shared point.
    public static func sharedKey(devicePublicKey: Data, clientPrivateKey: Curve25519.KeyAgreement.PrivateKey) throws -> Data {
        guard devicePublicKey.count == 32 else { throw Failure.badKeyLength }
        let peer = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: devicePublicKey)
        let point = try clientPrivateKey.sharedSecretFromKeyAgreement(with: peer).withUnsafeBytes { Data($0) }
        return hsalsa20(key: point, nonce: Data(count: 16))
    }

    /// Cloud and auth requests carry keys as lowercase hex (go2rtc `%x`).
    public static func decodeHex(_ text: String) throws -> Data {
        let chars = Array(text.utf8)
        guard chars.count.isMultiple(of: 2) else { throw Failure.badHex }
        var out = Data(capacity: chars.count / 2)
        var index = 0
        while index < chars.count {
            guard let high = hexValue(chars[index]), let low = hexValue(chars[index + 1]) else { throw Failure.badHex }
            out.append(high << 4 | low)
            index += 2
        }
        return out
    }

    public static func encodeHex(_ data: Data) -> String {
        data.map { String(format: "%02x", $0) }.joined()
    }

    public static func encode(_ plaintext: Data, key: Data, nonce: Data) throws -> Data {
        guard key.count == 32 else { throw Failure.badKeyLength }
        guard nonce.count == nonceLength else { throw Failure.truncated }
        return nonce + chacha20(key: key, nonce: expandNonce(nonce), counter: 0, input: plaintext)
    }

    public static func encode(_ plaintext: Data, key: Data) throws -> Data {
        var generator = SystemRandomNumberGenerator()
        let nonce = Data((0..<nonceLength).map { _ in UInt8.random(in: 0...255, using: &generator) })
        return try encode(plaintext, key: key, nonce: nonce)
    }

    public static func decode(_ payload: Data, key: Data) throws -> Data {
        guard key.count == 32 else { throw Failure.badKeyLength }
        guard payload.count >= nonceLength else { throw Failure.truncated }
        let bytes = Data(payload)
        return chacha20(key: key, nonce: expandNonce(bytes.prefix(nonceLength)), counter: 0, input: bytes.dropFirst(nonceLength))
    }

    static func expandNonce(_ nonce8: Data) -> Data {
        Data(count: 4) + nonce8
    }

    // MARK: - Primitives

    /// RFC 8439 ChaCha20 with a 96-bit nonce; the stream XOR is its own inverse.
    public static func chacha20(key: Data, nonce: Data, counter: UInt32, input: Data) -> Data {
        precondition(key.count == 32 && nonce.count == 12)
        let keyWords = words(key)
        let nonceWords = words(nonce)
        var state: [UInt32] = [0x6170_7865, 0x3320_646E, 0x7962_2D32, 0x6B20_6574]
        state += keyWords + [counter] + nonceWords
        let source = [UInt8](input)
        var output = [UInt8](repeating: 0, count: source.count)
        var offset = 0
        while offset < source.count {
            let block = chachaBlock(state)
            for index in 0..<min(64, source.count - offset) {
                output[offset + index] = source[offset + index] ^ block[index]
            }
            offset += 64
            state[12] &+= 1
        }
        return Data(output)
    }

    /// HSalsa20: Salsa20 core without the final feed-forward, emitting words 0,5,10,15,6,7,8,9.
    public static func hsalsa20(key: Data, nonce: Data) -> Data {
        precondition(key.count == 32 && nonce.count == 16)
        let k = words(key)
        let n = words(nonce)
        var x: [UInt32] = [
            0x6170_7865, k[0], k[1], k[2], k[3], 0x3320_646E, n[0], n[1],
            n[2], n[3], 0x7962_2D32, k[4], k[5], k[6], k[7], 0x6B20_6574,
        ]
        func quarter(_ a: Int, _ b: Int, _ c: Int, _ d: Int) {
            x[b] ^= (x[a] &+ x[d]).rotl(7)
            x[c] ^= (x[b] &+ x[a]).rotl(9)
            x[d] ^= (x[c] &+ x[b]).rotl(13)
            x[a] ^= (x[d] &+ x[c]).rotl(18)
        }
        for _ in 0..<10 {
            quarter(0, 4, 8, 12); quarter(5, 9, 13, 1); quarter(10, 14, 2, 6); quarter(15, 3, 7, 11)
            quarter(0, 1, 2, 3); quarter(5, 6, 7, 4); quarter(10, 11, 8, 9); quarter(15, 12, 13, 14)
        }
        return littleEndianBytes([x[0], x[5], x[10], x[15], x[6], x[7], x[8], x[9]])
    }

    private static func chachaBlock(_ input: [UInt32]) -> [UInt8] {
        var x = input
        func quarter(_ a: Int, _ b: Int, _ c: Int, _ d: Int) {
            x[a] &+= x[b]; x[d] = (x[d] ^ x[a]).rotl(16)
            x[c] &+= x[d]; x[b] = (x[b] ^ x[c]).rotl(12)
            x[a] &+= x[b]; x[d] = (x[d] ^ x[a]).rotl(8)
            x[c] &+= x[d]; x[b] = (x[b] ^ x[c]).rotl(7)
        }
        for _ in 0..<10 {
            quarter(0, 4, 8, 12); quarter(1, 5, 9, 13); quarter(2, 6, 10, 14); quarter(3, 7, 11, 15)
            quarter(0, 5, 10, 15); quarter(1, 6, 11, 12); quarter(2, 7, 8, 13); quarter(3, 4, 9, 14)
        }
        return [UInt8](littleEndianBytes(zip(x, input).map { $0 &+ $1 }))
    }

    private static func words(_ data: Data) -> [UInt32] {
        let bytes = [UInt8](data)
        return stride(from: 0, to: bytes.count, by: 4).map { index in
            let b0 = UInt32(bytes[index])
            let b1 = UInt32(bytes[index + 1]) << 8
            let b2 = UInt32(bytes[index + 2]) << 16
            let b3 = UInt32(bytes[index + 3]) << 24
            return b0 | b1 | b2 | b3
        }
    }

    private static func littleEndianBytes(_ words: [UInt32]) -> Data {
        var out = Data(capacity: words.count * 4)
        for word in words {
            out.append(contentsOf: [UInt8(truncatingIfNeeded: word), UInt8(truncatingIfNeeded: word >> 8),
                                    UInt8(truncatingIfNeeded: word >> 16), UInt8(truncatingIfNeeded: word >> 24)])
        }
        return out
    }

    private static func hexValue(_ char: UInt8) -> UInt8? {
        switch char {
        case UInt8(ascii: "0")...UInt8(ascii: "9"): char - UInt8(ascii: "0")
        case UInt8(ascii: "a")...UInt8(ascii: "f"): char - UInt8(ascii: "a") + 10
        case UInt8(ascii: "A")...UInt8(ascii: "F"): char - UInt8(ascii: "A") + 10
        default: nil
        }
    }
}

private extension UInt32 {
    func rotl(_ count: UInt32) -> UInt32 { self << count | self >> (32 - count) }
}
