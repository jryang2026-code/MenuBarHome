import Foundation

/// MISS session messages, mirroring go2rtc v1.10.0 `pkg/xiaomi/miss/client.go` and the
/// `miss_get_vendor` reply in `internal/xiaomi/xiaomi.go`.
public enum MissProtocol {
    public static let authRequest: UInt32 = 0x100
    public static let videoStart: UInt32 = 0x102
    public static let videoStop: UInt32 = 0x103
    public static let encoded: UInt32 = 0x1001
    public static let packetHeaderSize = 32
    /// Ceiling for one decrypted media payload; a 4K HEVC IDR stays far below this.
    public static let maxPayloadSize = 4 << 20

    public enum Vendor: Equatable, Sendable {
        case tutk, agora, cs2, mtp
        case unknown(Int)

        public init(id: Int) {
            switch id {
            case 1: self = .tutk
            case 3: self = .agora
            case 4: self = .cs2
            case 6: self = .mtp
            default: self = .unknown(id)
            }
        }

        public var name: String {
            switch self {
            case .tutk: "tutk"
            case .agora: "agora"
            case .cs2: "cs2"
            case .mtp: "mtp"
            case let .unknown(id): "unknown(\(id))"
            }
        }
    }

    /// `miss_get_vendor` result. Secret values stay in memory; `summary` reports presence only.
    public struct VendorGrant: Sendable {
        public let vendor: Vendor
        public let p2pID: String?
        public let devicePublicKey: Data
        public let sign: String

        public init(result: [String: Any]) throws {
            guard let vendorObject = result["vendor"] as? [String: Any],
                  let id = vendorObject["vendor"] as? Int else {
                throw Failure.missingField("vendor.vendor")
            }
            vendor = Vendor(id: id)
            let params = vendorObject["vendor_params"] as? [String: Any]
            p2pID = (params?["p2p_id"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            guard let publicHex = result["public_key"] as? String, !publicHex.isEmpty else {
                throw Failure.missingField("public_key")
            }
            devicePublicKey = try MissCrypto.decodeHex(publicHex)
            guard devicePublicKey.count == 32 else { throw Failure.missingField("public_key(32B)") }
            guard let sign = result["sign"] as? String, !sign.isEmpty else { throw Failure.missingField("sign") }
            self.sign = sign
        }

        public var summary: String {
            "vendor=\(vendor.name) p2p_id=\(p2pID == nil ? "absent" : "present") public_key=present sign=present"
        }
    }

    public enum Failure: Error, Equatable, Sendable {
        case missingField(String)
        case headerTooSmall
        case payloadTooLarge(Int)
    }

    public enum Codec: Equatable, Sendable {
        case h264, h265, pcm, pcmu, pcma, opus
        case other(UInt32)

        public init(id: UInt32) {
            switch id {
            case 4: self = .h264
            case 5: self = .h265
            case 1024: self = .pcm
            case 1026: self = .pcmu
            case 1027: self = .pcma
            case 1032: self = .opus
            default: self = .other(id)
            }
        }

        public var isVideo: Bool { self == .h264 || self == .h265 }

        public var name: String {
            switch self {
            case .h264: "H.264"
            case .h265: "HEVC"
            case .pcm: "PCM"
            case .pcmu: "G.711 μ-law"
            case .pcma: "G.711 A-law"
            case .opus: "Opus"
            case let .other(id): "codec(\(id))"
            }
        }
    }

    /// 32-byte little-endian media header: length, codec, sequence, flags, timestamp (ms).
    public struct PacketHeader: Equatable, Sendable {
        public let length: UInt32
        public let codec: Codec
        public let sequence: UInt32
        public let flags: UInt32
        public let timestamp: UInt64

        public init(_ data: Data) throws {
            let bytes = [UInt8](data.prefix(packetHeaderSize))
            guard bytes.count == packetHeaderSize else { throw Failure.headerTooSmall }
            func u32(_ at: Int) -> UInt32 { (0..<4).reduce(0) { $0 | UInt32(bytes[at + $1]) << (8 * $1) } }
            length = u32(0)
            codec = Codec(id: u32(4))
            sequence = u32(8)
            flags = u32(12)
            timestamp = (0..<8).reduce(0) { $0 | UInt64(bytes[16 + $1]) << (8 * $1) }
        }

        /// go2rtc `Packet.SampleRate`: bits 3...6 of the flags pick 16 kHz over 8 kHz.
        public var audioSampleRate: Int { (flags >> 3) & 0b1111 != 0 ? 16_000 : 8_000 }
    }

    /// Splits a channel-2 media record into header and decrypted payload.
    public static func decodeMedia(_ record: Data, key: Data) throws -> (PacketHeader, Data) {
        let header = try PacketHeader(record)
        let body = Data(record.dropFirst(packetHeaderSize))
        guard body.count <= maxPayloadSize + MissCrypto.nonceLength else { throw Failure.payloadTooLarge(body.count) }
        return (header, try MissCrypto.decode(body, key: key))
    }

    /// `0x100` body. `support_encrypt:0` is what upstream sends, even though later payloads are encrypted.
    public static func authBody(clientPublicKey: Data, sign: String) -> Data {
        Data(#"{"public_key":"\#(MissCrypto.encodeHex(clientPublicKey))","sign":"\#(sign)","uuid":"","support_encrypt":0}"#.utf8)
    }

    public static func authSucceeded(_ reply: Data) -> Bool {
        let json = reply.prefix { $0 != 0 }
        guard let object = try? JSONSerialization.jsonObject(with: Data(json)) as? [String: Any] else { return false }
        return object["result"] as? String == "success"
    }

    /// Plaintext for the `0x1001` wrapper: big-endian inner command followed by JSON.
    /// Quality follows upstream: 3 for C200/C300 HD, 2 elsewhere, 1 for SD.
    public static func videoStartBody(model: String, quality: Int? = nil, audio: Bool = false) -> Data {
        let hdModels: Set = ["chuangmi.camera.046c04", "chuangmi.camera.72ac1", "xiaomi.camera.c01a01"]
        let value = quality ?? (hdModels.contains(model) ? 3 : 2)
        return bigEndian(videoStart) + Data(#"{"videoquality":\#(value),"enableaudio":\#(audio ? 1 : 0)}"#.utf8)
    }

    public static func videoStopBody() -> Data { bigEndian(videoStop) }

    static func bigEndian(_ value: UInt32) -> Data {
        Data([UInt8(value >> 24), UInt8(truncatingIfNeeded: value >> 16), UInt8(truncatingIfNeeded: value >> 8), UInt8(truncatingIfNeeded: value)])
    }
}

/// Redaction rules for the camera probe report: DID tail only, IPv4 masked to /24.
public enum MissProbeRedaction {
    public static func did(_ did: String) -> String {
        did.count <= 4 ? "…" : "…" + did.suffix(4)
    }

    public static func ipv4(_ address: String) -> String {
        let parts = address.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4, parts.allSatisfy({ UInt8($0) != nil }) else { return "<redacted>" }
        return parts.prefix(3).joined(separator: ".") + ".x"
    }
}
