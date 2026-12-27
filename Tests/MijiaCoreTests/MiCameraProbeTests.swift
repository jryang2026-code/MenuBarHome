import CryptoKit
import Foundation
import Testing
@testable import MijiaCore

/// CS2 framing and the phase-0 probe state machine against a scripted camera: no sockets, no hardware.
struct MiCameraProbeTests {
    @Test func cs2CommandWritesBigEndianIDAndReadsLittleEndian() throws {
        let message = CS2.command(sequence: 7, command: 0x100, payload: Data("{}".utf8))
        #expect([UInt8](message) == [0xF1, 0xD0, 0x00, 0x0E, 0xD1, 0x00, 0x00, 0x07, 0, 0, 0, 6, 0, 0, 1, 0, 0x7B, 0x7D])
        let drw = try #require(CS2.drw(message))
        #expect(drw.channel == 0 && drw.sequence == 7)
        var reassembler = CS2.Reassembler(maxRecord: 64)
        let record = try #require(try reassembler.push(drw.body).first)
        // Upstream `ReadCommand` reads the id little-endian, so a big-endian 0x100 reads as 0x10000.
        #expect(CS2.readCommand(record)?.command == 0x0001_0000)
        #expect(CS2.readCommand(record)?.body == Data("{}".utf8))
    }

    @Test func tcpDeframerAndReassemblerHandleSplitAndBatchedInput() throws {
        let one = CS2.control(.ping), two = CS2.command(sequence: 1, command: 0x102, payload: Data([1, 2, 3]))
        let stream = CS2.tcpFrame(one) + CS2.tcpFrame(two)
        #expect([UInt8](CS2.tcpFrame(one).prefix(8)) == [0, 4, 0x68, 0, 0, 0, 0, 0])
        var deframer = CS2.TCPDeframer()
        var out: [Data] = []
        for byte in stream {
            deframer.append(Data([byte]))
            while let message = deframer.next() { out.append(message) }
        }
        #expect(out == [one, two])

        var reassembler = CS2.Reassembler(maxRecord: 16)
        #expect(try reassembler.push(Data([0, 0, 0, 2, 0xAA])).isEmpty)
        #expect(try reassembler.push(Data([0xBB, 0, 0, 0, 1, 0xCC, 0, 0, 0])) == [Data([0xAA, 0xBB]), Data([0xCC])])
        #expect(try reassembler.push(Data([0])) == [Data()])
        #expect(throws: CS2.Reassembler.Failure.recordTooLarge(17)) { try reassembler.push(Data([0, 0, 0, 17])) }
        #expect(CS2.isHandshakeReply(Data([0xF1, 0x41]) + Data(count: 14), [.punch]))
        #expect(!CS2.isHandshakeReply(Data([0xF1, 0x41, 0, 0]), [.punch]))
    }

    @Test func fullRunPassesEveryStageAndCleansUp() async throws {
        let camera = FakeCamera()
        let report = await runner(camera).run(Self.camera)
        #expect(report.steps.map(\.ok) == [true, true, true, true, true], "\(report.text)")
        #expect(report.steps[1].detail == "search→punch ready(tcp) tcp")
        #expect(report.steps[4].detail.contains("video=HEVC"))
        #expect(camera.stopReceived && camera.closeReceived && camera.isClosed && report.cleanedUp)
        #expect(camera.startBody == #"{"videoquality":2,"enableaudio":1}"#)
        for secret in ["SECRET-SIGN", "SECRET-P2P", "123456789", "192.168.31.77"] {
            #expect(!report.text.contains(secret))
        }
        #expect(report.text.contains("did=…6789") && report.text.contains("localip=192.168.31.x"))
    }

    @Test func nonCS2VendorAndNoVendorSupportStopAtStage2WithoutSockets() async {
        let tutk = FakeCamera(vendor: 1)
        let report = await runner(tutk).run(Self.camera)
        #expect(report.steps.count == 1 && !report.steps[0].ok)
        #expect(report.steps[0].detail.contains("vendor=tutk, not CS2"))
        #expect(!tutk.linkMade)

        let none = FakeCamera(cloudFailure: .noVendorSupport)
        let refused = await runner(none).run(Self.camera)
        #expect(refused.steps[0].detail.contains("no available vendor support"))
        #expect(refused.cleanedUp)
    }

    // The "timeout after 0.2s" detail proves the deadline fired; a wall-clock bound flakes on loaded CI runners.
    @Test(.timeLimit(.minutes(1))) func silentCameraTimesOutLanSearchAndClosesSocket() async {
        let camera = FakeCamera(script: .silent)
        let report = await runner(camera).run(Self.camera)
        #expect(report.steps.last?.stage == MiCameraProbeRunner.Stage.lan.rawValue)
        #expect(report.steps.last?.detail == "timeout after 0.2s")
        #expect(camera.isClosed && !camera.stopReceived && !camera.closeReceived)
    }

    @Test func udpOfferAndPublicAddressAreDistinctFailures() async {
        let udp = FakeCamera(script: .udpOnly)
        let report = await runner(udp).run(Self.camera)
        #expect(report.steps.last?.detail.contains("after search→punch: camera answered ready for CS2/UDP") == true)
        #expect(udp.closeReceived && udp.isClosed)

        let internet = FakeCamera()
        let camera = MiCameraProbeCamera(did: Self.camera.did, name: "", model: Self.camera.model, isOnline: true, localIP: "8.8.8.8", firmware: nil, region: "cn")
        let refused = await runner(internet).run(camera)
        #expect(refused.steps.last?.detail.contains("not a private RFC 1918") == true)
        #expect(!internet.linkMade)
    }

    @Test func rejectedAuthClosesWithoutStop() async {
        let camera = FakeCamera(script: .rejectAuth)
        let report = await runner(camera).run(Self.camera)
        #expect(report.steps.last?.detail == "MISS auth rejected: result=fail code=-1")
        #expect(!camera.stopReceived && camera.closeReceived && camera.isClosed && report.cleanedUp)
    }

    @Test(.timeLimit(.minutes(1))) func cancelDuringStatsStillSendsStopAndCloses() async throws {
        let camera = FakeCamera()
        var options = Self.options
        options.statsDuration = 30
        // Every earlier stage must succeed here; on a busy CI machine the short limits expired first.
        options.cloudTimeout = 20
        options.handshakeTimeout = 20
        options.tcpTimeout = 20
        options.authTimeout = 20
        options.firstMediaTimeout = 20
        let sink = StatsGateSink()
        let probe = MiCameraProbeRunner(cloud: camera, options: options, sink: sink) { _ in camera.makeLink() }
        let task = Task { await probe.run(Self.camera) }
        // The sink is only fed inside the stats stage, so its first frame proves the runner is there.
        let entered = await sink.waitForFirstFrame(timeout: 30)
        try #require(entered, "probe never reached the stats stage")
        task.cancel()
        let report = await task.value
        #expect(report.steps.last?.detail == "cancelled")
        #expect(camera.stopReceived && camera.closeReceived && camera.isClosed && report.cleanedUp)
    }

    static let camera = MiCameraProbeCamera(did: "123456789", name: "Hall", model: "chuangmi.camera.061a01", isOnline: true,
                                            localIP: "192.168.31.77", firmware: "5.1.6", region: "cn")
    static var options: MiCameraProbeOptions {
        var options = MiCameraProbeOptions()
        options.cloudTimeout = 0.5
        options.handshakeTimeout = 0.2
        options.tcpTimeout = 0.2
        options.authTimeout = 0.5
        options.firstMediaTimeout = 0.5
        options.statsDuration = 0.3
        return options
    }

    private func runner(_ camera: FakeCamera) -> MiCameraProbeRunner {
        MiCameraProbeRunner(cloud: camera, options: Self.options) { _ in camera.makeLink() }
    }
}

/// A scripted CS2 + MISS camera and its cloud grant.
final class FakeCamera: MiCameraProbeCloud, MiCameraLink, @unchecked Sendable {
    enum Script { case normal, silent, udpOnly, rejectAuth }

    private let lock = NSLock()
    private let script: Script
    private let vendor: Int
    private let cloudFailure: MiCameraProbeError?
    private let devicePrivate = Curve25519.KeyAgreement.PrivateKey()
    private var inbound: [Data] = []
    private var key: Data?
    private var _closed = false, _linkMade = false, _stop = false, _close = false
    private var _startBody: String?

    init(script: Script = .normal, vendor: Int = 4, cloudFailure: MiCameraProbeError? = nil) {
        self.script = script
        self.vendor = vendor
        self.cloudFailure = cloudFailure
    }

    var linkMade: Bool { lock.withLock { _linkMade } }
    var stopReceived: Bool { lock.withLock { _stop } }
    var closeReceived: Bool { lock.withLock { _close } }
    var startBody: String? { lock.withLock { _startBody } }
    var isClosed: Bool { lock.withLock { _closed } }

    func makeLink() -> any MiCameraLink {
        lock.withLock { _linkMade = true }
        return self
    }

    func cameras() async throws -> [MiCameraProbeCamera] { [MiCameraProbeTests.camera] }

    func missGetVendor(camera: MiCameraProbeCamera, appPublicKey: Data) async throws -> MissProtocol.VendorGrant {
        if let cloudFailure { throw cloudFailure }
        return try MissProtocol.VendorGrant(result: [
            "vendor": ["vendor": vendor, "vendor_params": ["p2p_id": "SECRET-P2P"]],
            "public_key": MissCrypto.encodeHex(devicePrivate.publicKey.rawRepresentation), "sign": "SECRET-SIGN",
        ])
    }

    func exchange(_ packet: Data, accept: @escaping @Sendable (Data) -> Bool) async throws -> Data {
        let type: CS2.Message? = switch (script, CS2.type(of: packet)) {
        case (.silent, _): nil
        case (_, CS2.Message.lanSearch.rawValue): .punch
        case (.udpOnly, _): .readyUDP
        default: .readyTCP
        }
        guard let type else {
            while true { try await Task.sleep(nanoseconds: 5_000_000) }
        }
        let reply = Data([0xF1, type.rawValue, 0, 12]) + Data(count: 12)
        #expect(accept(reply))
        return reply
    }

    func connectTCP() async throws {}

    func send(_ message: Data) async throws {
        if message == CS2.control(.close) { lock.withLock { _close = true }; return }
        guard let drw = CS2.drw(message), drw.channel == 0 else { return }
        let body = [UInt8](drw.body)
        let command = UInt32(body[4]) << 24 | UInt32(body[5]) << 16 | UInt32(body[6]) << 8 | UInt32(body[7])
        let payload = Data(body[8...])
        if command == MissProtocol.authRequest {
            let auth = try JSONSerialization.jsonObject(with: payload) as! [String: Any]
            let client = try MissCrypto.decodeHex(auth["public_key"] as! String)
            let shared = try MissCrypto.sharedKey(devicePublicKey: client, clientPrivateKey: devicePrivate)
            lock.withLock { key = shared }
            let verdict = script == .rejectAuth ? #"{"result":"fail","code":-1}"# : #"{"result":"success"}"#
            deliver(channel: 0, record: Data([0x01, 0x01, 0, 0]) + Data(verdict.utf8))
            return
        }
        guard command == MissProtocol.encoded, let key = lock.withLock({ key }) else { return }
        let inner = try MissCrypto.decode(payload, key: key)
        switch UInt32(inner[0]) << 24 | UInt32(inner[1]) << 16 | UInt32(inner[2]) << 8 | UInt32(inner[3]) {
        case MissProtocol.videoStart:
            lock.withLock { _startBody = String(decoding: inner.dropFirst(4), as: UTF8.self) }
            for index in 0..<10 { try deliverFrame(index, key: key) }
        case MissProtocol.videoStop:
            lock.withLock { _stop = true }
        default: break
        }
    }

    func receive() async throws -> Data {
        while true {
            let next: Data? = lock.withLock {
                if _closed { return nil }
                return inbound.isEmpty ? Data() : inbound.removeFirst()
            }
            guard let next else { throw MiCameraProbeError.linkClosed }
            if !next.isEmpty { return next }
            try await Task.sleep(nanoseconds: 2_000_000)
        }
    }

    func close() { lock.withLock { _closed = true } }

    private func deliverFrame(_ index: Int, key: Data) throws {
        let keyframe = index % 5 == 0
        let units: [[UInt8]] = keyframe ? [[0x40, 0x01, 0x0C], [0x42, 0x01, 0x01], [0x44, 0x01, 0xC1], [0x26, 0x01, 0xAF]] : [[0x02, 0x01, 0xD0]]
        let annexB = Data(units.flatMap { [0, 0, 0, 1] + $0 })
        let encrypted = try MissCrypto.encode(annexB, key: key)
        var header = [UInt8](repeating: 0, count: 32)
        func put(_ value: UInt64, at offset: Int, size: Int) { for i in 0..<size { header[offset + i] = UInt8(truncatingIfNeeded: value >> (8 * i)) } }
        put(UInt64(encrypted.count), at: 0, size: 4)
        put(5, at: 4, size: 4)
        put(UInt64(index), at: 8, size: 4)
        put(UInt64(1_000 + index * 40), at: 16, size: 8)
        deliver(channel: 2, record: Data(header) + encrypted)
    }

    private func deliver(channel: UInt8, record: Data) {
        let body = CS2.be32(UInt32(record.count)) + record
        let message = Data([0xF1, 0xD0]) + CS2.be16(UInt16(body.count + 4)) + Data([0xD1, channel, 0, 0]) + body
        lock.withLock { inbound.append(message) }
    }
}

/// Frame sink whose first render marks entry into the stats stage.
final class StatsGateSink: MiCameraFrameSink, @unchecked Sendable {
    private let lock = NSLock()
    private var rendered = false

    func render(codec: MissProtocol.Codec, accessUnit: Data, keyframe: Bool) async -> Bool {
        lock.withLock { rendered = true }
        return true
    }

    func renderFailure() async -> String? { nil }
    func finish() async -> Bool { true }

    func waitForFirstFrame(timeout: TimeInterval) async -> Bool {
        let end = Date().addingTimeInterval(timeout)
        while Date() < end {
            if lock.withLock({ rendered }) { return true }
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        return false
    }
}
