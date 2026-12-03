import Foundation
import Testing
@testable import MijiaCore

/// MISS message layout and Annex B inspection for the phase-0 probe. Parameter sets were emitted by
/// VideoToolbox on macOS for the listed sizes; the MISS layout follows go2rtc v1.10.0 `miss/client.go`.
struct MissProtocolTests {
    private func hex(_ text: String) -> Data { try! MissCrypto.decodeHex(text) }
    private let key = Data(0..<32)

    @Test func vendorGrantMapsVendorIDsAndReportsPresenceOnly() throws {
        let publicKey = String(repeating: "ab", count: 32)
        let grant = try MissProtocol.VendorGrant(result: [
            "vendor": ["vendor": 4, "vendor_params": ["p2p_id": "SECRET-P2P"]],
            "public_key": publicKey, "sign": "SECRET-SIGN",
        ])
        #expect(grant.vendor == .cs2)
        #expect(grant.summary == "vendor=cs2 p2p_id=present public_key=present sign=present")
        #expect(!grant.summary.contains("SECRET"))
        #expect([1, 3, 6, 9].map { MissProtocol.Vendor(id: $0).name } == ["tutk", "agora", "mtp", "unknown(9)"])
        #expect(throws: MissProtocol.Failure.missingField("sign")) {
            try MissProtocol.VendorGrant(result: ["vendor": ["vendor": 4], "public_key": publicKey])
        }
        #expect(throws: MissProtocol.Failure.missingField("vendor.vendor")) {
            try MissProtocol.VendorGrant(result: ["public_key": publicKey, "sign": "s"])
        }
        #expect(throws: MissProtocol.Failure.missingField("public_key(32B)")) {
            try MissProtocol.VendorGrant(result: ["vendor": ["vendor": 4], "public_key": "abcd", "sign": "s"])
        }
    }

    @Test func commandBodiesMatchUpstream() {
        let auth = String(decoding: MissProtocol.authBody(clientPublicKey: Data([0xAB, 0x01]), sign: "sig"), as: UTF8.self)
        #expect(auth == #"{"public_key":"ab01","sign":"sig","uuid":"","support_encrypt":0}"#)
        #expect(MissProtocol.authSucceeded(Data(#"{"result":"success"}"#.utf8)))
        #expect(!MissProtocol.authSucceeded(Data(#"{"result":"fail"}"#.utf8)))
        #expect(MissProtocol.authSucceeded(Data(#"{ "result" : "success", "code": 0 }"#.utf8) + Data([0])))
        #expect(!MissProtocol.authSucceeded(Data(#"{"detail":{"result":"success"}}"#.utf8)))
        #expect(!MissProtocol.authSucceeded(Data("garbage".utf8)))
        let start = MissProtocol.videoStartBody(model: "chuangmi.camera.061a01")
        #expect(start.prefix(4) == Data([0, 0, 1, 2]))
        #expect(String(decoding: start.dropFirst(4), as: UTF8.self) == #"{"videoquality":2,"enableaudio":0}"#)
        let c200 = MissProtocol.videoStartBody(model: "chuangmi.camera.046c04", audio: true)
        #expect(String(decoding: c200.dropFirst(4), as: UTF8.self) == #"{"videoquality":3,"enableaudio":1}"#)
        #expect(MissProtocol.videoStopBody() == Data([0, 0, 1, 3]))
    }

    @Test func mediaRecordDecodesLittleEndianHeaderAndPayload() throws {
        var header = Data(count: 32)
        header[0] = 11; header[4] = 5; header[8] = 0x2A; header[12] = 0b1_0011_000
        header.replaceSubrange(16..<24, with: [0x10, 0x27, 0, 0, 0, 0, 0, 0])
        let payload = Data([0, 0, 0, 1, 0x40, 0x01, 0x0C])
        let record = header + (try MissCrypto.encode(payload, key: key, nonce: Data(count: 8)))
        let (parsed, plain) = try MissProtocol.decodeMedia(record, key: key)
        #expect(parsed.codec == .h265 && parsed.sequence == 42 && parsed.timestamp == 10_000 && parsed.length == 11)
        #expect(parsed.audioSampleRate == 16_000)
        #expect(plain == payload)
        #expect(throws: MissProtocol.Failure.headerTooSmall) { try MissProtocol.decodeMedia(Data(count: 31), key: key) }
        let oversized = Data(count: 32 + MissProtocol.maxPayloadSize + 9)
        #expect(throws: MissProtocol.Failure.payloadTooLarge(MissProtocol.maxPayloadSize + 9)) {
            try MissProtocol.decodeMedia(oversized, key: key)
        }
    }

    @Test func annexBSplitsThreeAndFourByteStartCodes() {
        let stream = hex("deadbeef" + "00000001" + "4001" + "000001" + "420101" + "00000001" + "2601af")
        let nals = AnnexB.split(stream)
        #expect(nals == [hex("4001"), hex("420101"), hex("2601af")])
        #expect(nals.map { AnnexB.nalType($0, hevc: true) } == [32, 33, 19])
        #expect(AnnexB.isKeyframe(nals, hevc: true))
        #expect(!AnnexB.isKeyframe([hex("0201")], hevc: true))
        #expect(AnnexB.split(Data([0, 0, 1])).isEmpty)
    }

    @Test func spsResolutionHandlesCroppingAndConformanceWindow() throws {
        let h264 = try #require(AnnexB.h264Resolution(sps: hex("27640028ac56501e0089f950")))
        #expect(h264.width == 1920 && h264.height == 1080)
        let hevc = try #require(AnnexB.hevcResolution(sps: hex("420101016000000300b00000030000030096a00120200511620579245951")))
        #expect(hevc.width == 2304 && hevc.height == 1296)
        let cropped = try #require(AnnexB.hevcResolution(sps: hex("420101016000000300b00000030000030078a003c080110753620579245951")))
        #expect(cropped.width == 1918 && cropped.height == 1078)
        #expect(AnnexB.h264Resolution(sps: hex("2764")) == nil)
        // Malformed SPS asking for ~4.3e9 picture-order cycle entries must fail fast.
        #expect(AnnexB.h264Resolution(sps: hex("67420000d30000030001fffffffe")) == nil)
        #expect(AnnexB.hevcResolution(sps: hex("4201")) == nil)
    }

    @Test func streamStatsSummarisesWithoutMediaBytes() throws {
        func header(codec: UInt16, timestamp: UInt16) throws -> MissProtocol.PacketHeader {
            var data = Data(count: 32)
            data[4] = UInt8(codec & 0xFF); data[5] = UInt8(codec >> 8)
            data[16] = UInt8(timestamp & 0xFF); data[17] = UInt8(timestamp >> 8)
            return try MissProtocol.PacketHeader(data)
        }
        let key = hex("00000001" + "40010c01" + "00000001" + "420101016000000300b00000030000030096a00120200511620579245951"
            + "00000001" + "2601af")
        let delta = hex("00000001" + "0201")
        var stats = MissStreamStats()
        stats.record(try header(codec: 5, timestamp: 0), payload: key)
        for frame in 1...19 { stats.record(try header(codec: 5, timestamp: UInt16(frame * 50)), payload: delta) }
        stats.record(try header(codec: 5, timestamp: 1000), payload: key)
        stats.record(try header(codec: 1027, timestamp: 1000), payload: Data([0xD5]))
        #expect(stats.videoCodec == .h265 && stats.videoFrames == 21 && stats.keyframes == 2)
        #expect(stats.framesPerSecond == 20)
        #expect(stats.keyframeIntervalMilliseconds == 1000)
        #expect(stats.summary.hasPrefix("video=HEVC size=2304x1296 fps=20.0 frames=21 keyframes=2 keyframe_interval=1000 ms"))
        #expect(stats.summary.hasSuffix("audio=G.711 A-law@8000Hz"))
    }

    @Test func redactionKeepsOnlyDIDTailAndSubnet() {
        #expect(MissProbeRedaction.did("1234567890") == "…7890")
        #expect(MissProbeRedaction.did("123") == "…")
        #expect(MissProbeRedaction.ipv4("192.168.31.47") == "192.168.31.x")
        #expect(MissProbeRedaction.ipv4("fe80::1") == "<redacted>")
        #expect(MissProbeRedaction.ipv4("192.168.1.300") == "<redacted>")
    }
}
