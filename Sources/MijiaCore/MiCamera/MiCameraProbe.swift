import CryptoKit
import Foundation

/// A camera from the signed-in account, as the probe reports it.
public struct MiCameraProbeCamera: Sendable, Equatable, Identifiable {
    public let did: String
    public let name: String
    public let model: String
    public let isOnline: Bool
    public let localIP: String?
    public let firmware: String?
    public let region: String
    /// Index of the owning account in the cloud source.
    public let account: Int

    public init(did: String, name: String, model: String, isOnline: Bool, localIP: String?, firmware: String?, region: String, account: Int = 0) {
        self.did = did
        self.name = name
        self.model = model
        self.isOnline = isOnline
        self.localIP = localIP
        self.firmware = firmware
        self.region = region
        self.account = account
    }

    public var id: String { "\(account):\(did)" }

    /// Redacted: DID tail, /24 address, and no user-chosen name.
    public var summary: String {
        "model=\(model) fw=\(firmware ?? "unknown") online=\(isOnline) "
            + "localip=\(localIP.map(MissProbeRedaction.ipv4) ?? "absent") region=\(region) did=\(MissProbeRedaction.did(did))"
    }
}

public protocol MiCameraProbeCloud: Sendable {
    func cameras() async throws -> [MiCameraProbeCamera]
    /// `POST /app/v2/device/miss_get_vendor`. Throws `MiCameraProbeError.noVendorSupport` for that cloud reply.
    func missGetVendor(camera: MiCameraProbeCamera, appPublicKey: Data) async throws -> MissProtocol.VendorGrant
}

/// The camera's CS2 sockets. Every blocking call must end promptly when its task is cancelled.
public protocol MiCameraLink: AnyObject, Sendable {
    /// Sends `packet` once a second until a datagram from the camera IP satisfies `accept`; later
    /// sends and the TCP connection use that datagram's source port.
    func exchange(_ packet: Data, accept: @escaping @Sendable (Data) -> Bool) async throws -> Data
    func connectTCP() async throws
    func send(_ message: Data) async throws
    /// One CS2 message.
    func receive() async throws -> Data
    func close()
    var isClosed: Bool { get }
}

/// Receives decrypted Annex B video access units, e.g. a debug display layer.
public protocol MiCameraFrameSink: Sendable {
    /// True once this unit reached the renderer without error.
    func render(codec: MissProtocol.Codec, accessUnit: Data, keyframe: Bool) async -> Bool
    func renderFailure() async -> String?
    /// Releases the decoder and any dump file; returns true when nothing is left running.
    func finish() async -> Bool
}

public enum MiCameraProbeError: Error, Equatable, Sendable, CustomStringConvertible {
    case timeout(TimeInterval)
    case noVendorSupport
    case notCS2(String)
    case noLocalIP
    case nonPrivateIP
    case offeredUDPOnly
    case authRejected(String)
    case linkClosed
    case noVideo

    public var description: String {
        switch self {
        case .timeout(let seconds): "timeout after \(seconds)s"
        case .noVendorSupport: "cloud replied \"no available vendor support\" (no MISS vendor; upstream falls back to legacy devicepass, which phase 0 does not follow)"
        case .notCS2(let vendor): "vendor=\(vendor), not CS2; the phase-0 probe stops here"
        case .noLocalIP: "cloud device list has no localip for this camera"
        case .nonPrivateIP: "localip is not a private RFC 1918 address; refusing to connect"
        case .offeredUDPOnly: "camera answered ready for CS2/UDP, not TCP; CS2/UDP media is not in phase 0"
        case .authRejected(let reply): "MISS auth rejected: \(reply)"
        case .linkClosed: "connection closed"
        case .noVideo: "no video frames in the collection window"
        }
    }
}

public struct MiCameraProbeOptions: Sendable {
    public var cloudTimeout: TimeInterval = 15
    /// go2rtc gives LAN search plus punch/ready one 5 s deadline; each step gets its own here.
    public var handshakeTimeout: TimeInterval = 5
    public var tcpTimeout: TimeInterval = 3
    public var authTimeout: TimeInterval = 5
    public var firstMediaTimeout: TimeInterval = 10
    public var statsDuration: TimeInterval = 10
    public var stopTimeout: TimeInterval = 1
    public var enableAudio = true

    public init() {}
}

public struct MiCameraProbeReport: Sendable {
    public struct Step: Sendable {
        public let stage: String
        public let ok: Bool
        public let elapsed: TimeInterval
        public let detail: String
    }

    public let camera: String
    public internal(set) var steps: [Step] = []
    public internal(set) var cleanup = ""
    public internal(set) var cleanedUp = false

    public var passed: Bool { !steps.isEmpty && steps.allSatisfy(\.ok) }

    public var text: String {
        var lines = ["camera: \(camera)"]
        for step in steps {
            lines.append("[\(step.ok ? "ok" : "FAIL")] \(step.stage) (\(String(format: "%.2f", step.elapsed)) s): \(step.detail)")
        }
        lines.append("cleanup: \(cleanup)")
        return lines.joined(separator: "\n")
    }
}

/// Runs stages 2–5 against one camera, stopping at the first failure and always cleaning up.
public struct MiCameraProbeRunner: Sendable {
    public enum Stage: String, Sendable {
        case vendor = "2 miss_get_vendor"
        case lan = "3 CS2 LAN"
        case auth = "4 MISS auth"
        case videoStart = "4 video start"
        case stats = "5 stream stats"
        case render = "5 first rendered frame"
    }

    let cloud: any MiCameraProbeCloud
    let makeLink: @Sendable (String) throws -> any MiCameraLink
    let sink: (any MiCameraFrameSink)?
    let options: MiCameraProbeOptions

    public init(cloud: any MiCameraProbeCloud, options: MiCameraProbeOptions = .init(), sink: (any MiCameraFrameSink)? = nil,
                makeLink: @escaping @Sendable (String) throws -> any MiCameraLink) {
        self.cloud = cloud
        self.options = options
        self.sink = sink
        self.makeLink = makeLink
    }

    public func run(_ camera: MiCameraProbeCamera) async -> MiCameraProbeReport {
        var report = MiCameraProbeReport(camera: camera.summary)
        let session = Session()
        do {
            try await stages(camera, session, &report)
        } catch {}
        // Cleanup runs in its own task so a cancelled probe still sends stop and closes.
        let options = options, sink = sink
        let (note, clean) = await Task { await Self.cleanup(session, options: options, sink: sink) }.value
        report.cleanup = note
        report.cleanedUp = clean
        return report
    }

    private struct Stop: Error {}

    private func step<T>(_ stage: Stage, _ report: inout MiCameraProbeReport, _ body: () async throws -> (T, String)) async throws -> T {
        let start = Date()
        do {
            let (value, detail) = try await body()
            report.steps.append(.init(stage: stage.rawValue, ok: true, elapsed: Date().timeIntervalSince(start), detail: detail))
            return value
        } catch {
            let detail = error is CancellationError ? "cancelled" : String(describing: error)
            report.steps.append(.init(stage: stage.rawValue, ok: false, elapsed: Date().timeIntervalSince(start), detail: detail))
            throw Stop()
        }
    }

    private func stages(_ camera: MiCameraProbeCamera, _ session: Session, _ report: inout MiCameraProbeReport) async throws {
        let options = options, cloud = cloud
        let privateKey = Curve25519.KeyAgreement.PrivateKey()
        let publicKey = privateKey.publicKey.rawRepresentation
        let (grant, key) = try await step(.vendor, &report) {
            let grant = try await deadline(options.cloudTimeout) {
                try await cloud.missGetVendor(camera: camera, appPublicKey: publicKey)
            }
            guard grant.vendor == .cs2 else { throw MiCameraProbeError.notCS2(grant.vendor.name) }
            // Key agreement belongs to this stage so a rejected device key is reported, not swallowed.
            let key = try MissCrypto.sharedKey(devicePublicKey: grant.devicePublicKey, clientPrivateKey: privateKey)
            return ((grant, key), grant.summary)
        }
        session.key = key

        let link = try await step(.lan, &report) {
            guard let ip = camera.localIP else { throw MiCameraProbeError.noLocalIP }
            guard LocalMiIOClient.isPrivateRFC1918IPv4(ip) else { throw MiCameraProbeError.nonPrivateIP }
            let link = try makeLink(ip)
            session.link = link
            var done: [String] = []
            do {
                let punch = try await deadline(options.handshakeTimeout) {
                    try await link.exchange(CS2.control(.lanSearch)) { CS2.isHandshakeReply($0, [.punch]) }
                }
                done.append("search→punch")
                session.handshook = true
                let ready = try await deadline(options.handshakeTimeout) {
                    try await link.exchange(punch) { CS2.isHandshakeReply($0, [.readyTCP, .readyUDP]) }
                }
                guard CS2.type(of: ready) == CS2.Message.readyTCP.rawValue else { throw MiCameraProbeError.offeredUDPOnly }
                done.append("ready(tcp)")
                try await deadline(options.tcpTimeout) { try await link.connectTCP() }
                done.append("tcp")
            } catch {
                throw Annotated(done: done, error: error)
            }
            session.startReader()
            return (link, done.joined(separator: " "))
        }

        try await step(.auth, &report) {
            try await link.send(CS2.command(sequence: session.nextSequence(), command: MissProtocol.authRequest,
                                            payload: MissProtocol.authBody(clientPublicKey: publicKey, sign: grant.sign)))
            let record = try await session.commands.pop(timeout: options.authTimeout)
            let reply = CS2.readCommand(record) ?? (0, Data())
            guard MissProtocol.authSucceeded(reply.body) else { throw MiCameraProbeError.authRejected(Self.verdict(reply.body)) }
            session.authed = true
            return ((), "reply cmd=0x\(String(reply.command, radix: 16)) (read little-endian) result=success")
        }

        let started = try await step(.videoStart, &report) {
            let body = MissProtocol.videoStartBody(model: camera.model, audio: options.enableAudio)
            try await link.send(CS2.command(sequence: session.nextSequence(), command: MissProtocol.encoded, payload: try MissCrypto.encode(body, key: key)))
            let sent = Date()
            let first = try await session.media.pop(timeout: options.firstMediaTimeout)
            session.firstMedia = first
            let header = try MissProtocol.PacketHeader(first)
            return (sent, "sent \(String(decoding: body.dropFirst(4), as: UTF8.self)); first packet \(header.codec.name) after \(String(format: "%.2f", Date().timeIntervalSince(sent))) s")
        }

        let sink = sink
        let renderedAt = try await step(.stats, &report) {
            var stats = MissStreamStats()
            var undecodable = 0
            var renderedAt: Date?
            var pending = session.firstMedia.map { [$0] } ?? []
            let end = Date().addingTimeInterval(options.statsDuration)
            while Date() < end {
                let record: Data
                if pending.isEmpty {
                    do { record = try await session.media.pop(timeout: end.timeIntervalSinceNow) } catch MiCameraProbeError.timeout { break }
                } else {
                    record = pending.removeFirst()
                }
                guard let (header, payload) = try? MissProtocol.decodeMedia(record, key: key) else { undecodable += 1; continue }
                stats.record(header, payload: payload)
                guard header.codec.isVideo, let sink else { continue }
                let keyframe = AnnexB.isKeyframe(AnnexB.split(payload), hevc: header.codec == .h265)
                if await sink.render(codec: header.codec, accessUnit: payload, keyframe: keyframe), renderedAt == nil {
                    renderedAt = Date()
                }
            }
            guard stats.videoFrames > 0 else { throw MiCameraProbeError.noVideo }
            return (renderedAt, stats.summary + " undecodable=\(undecodable) queue_dropped=\(session.media.dropped)")
        }

        guard let sink else { return }
        try await step(.render, &report) {
            guard let renderedAt else { throw RenderFailure(reason: await sink.renderFailure() ?? "no frame reached the display layer") }
            return ((), String(format: "%.2f s after video start", renderedAt.timeIntervalSince(started)))
        }
    }

    private static func cleanup(_ session: Session, options: MiCameraProbeOptions, sink: (any MiCameraFrameSink)?) async -> (String, Bool) {
        var notes: [String] = []
        if let link = session.link {
            if session.authed, let key = session.key {
                do {
                    let stop = try MissCrypto.encode(MissProtocol.videoStopBody(), key: key)
                    try await deadline(options.stopTimeout) {
                        try await link.send(CS2.command(sequence: session.nextSequence(), command: MissProtocol.encoded, payload: stop))
                    }
                    notes.append("stop(0x103)=sent")
                } catch {
                    notes.append("stop(0x103)=failed(\(error))")
                }
            }
            if session.handshook {
                let sent = (try? await deadline(options.stopTimeout) { try await link.send(CS2.control(.close)) }) != nil
                notes.append("cs2_close=\(sent ? "sent" : "failed")")
            }
            link.close()
        }
        session.reader?.cancel()
        await session.reader?.value
        let decoderIdle = await sink?.finish() ?? true
        let socketClosed = session.link?.isClosed ?? true
        notes.append("socket=\(socketClosed ? "closed" : "OPEN") reader=stopped decoder=\(decoderIdle ? "released" : "RUNNING")")
        return (notes.joined(separator: " "), socketClosed && decoderIdle)
    }

    /// `result` and `code` from an auth reply, nothing else.
    static func verdict(_ reply: Data) -> String {
        guard let object = (try? JSONSerialization.jsonObject(with: reply)) as? [String: Any] else { return "\(reply.count) bytes, not JSON" }
        return ["result", "code"].compactMap { key in object[key].map { "\(key)=\($0)" } }.joined(separator: " ")
    }
}

struct Annotated: Error, CustomStringConvertible {
    let done: [String]
    let error: any Error
    var description: String {
        let what = error is CancellationError ? "cancelled" : String(describing: error)
        return done.isEmpty ? what : "after \(done.joined(separator: " ")): \(what)"
    }
}

struct RenderFailure: Error, CustomStringConvertible {
    let reason: String
    var description: String { reason }
}

/// Races `body` against a hard timeout; `body` must honour cancellation.
func deadline<T: Sendable>(_ seconds: TimeInterval, _ body: @escaping @Sendable () async throws -> T) async throws -> T {
    try await withThrowingTaskGroup(of: T.self) { group in
        group.addTask { try await body() }
        group.addTask {
            try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            throw MiCameraProbeError.timeout(seconds)
        }
        defer { group.cancelAll() }
        return try await group.next()!
    }
}

/// Per-run state shared by the stages, the reader and cleanup.
final class Session: @unchecked Sendable {
    private let lock = NSLock()
    private var _link: (any MiCameraLink)?
    private var sequence: UInt16 = 0
    var link: (any MiCameraLink)? {
        get { lock.withLock { _link } }
        set { lock.withLock { _link = newValue } }
    }
    var handshook = false
    var authed = false
    var key: Data?
    var firstMedia: Data?
    var reader: Task<Void, Never>?
    /// go2rtc sizes: commands pop buffer 10, media 100; overflow is dropped and counted.
    let commands = Inbox(capacity: 10)
    let media = Inbox(capacity: 100)

    func nextSequence() -> UInt16 {
        lock.withLock { defer { sequence &+= 1 }; return sequence }
    }

    /// Drains every CS2 message so the control channel never backs up, and answers pings like go2rtc.
    func startReader() {
        guard let link else { return }
        let commands = commands, media = media
        reader = Task.detached {
            var control = CS2.Reassembler(maxRecord: 64 << 10)
            var video = CS2.Reassembler(maxRecord: MissProtocol.maxPayloadSize + 64)
            var audio = CS2.Reassembler(maxRecord: MissProtocol.maxPayloadSize + 64)
            var keepalive = Date.distantPast
            var failure: any Error = MiCameraProbeError.linkClosed
            do {
                while !Task.isCancelled {
                    let message = try await link.receive()
                    switch CS2.type(of: message) {
                    case CS2.Message.drw.rawValue:
                        guard let drw = CS2.drw(message) else { continue }
                        if Date() >= keepalive {
                            try? await link.send(CS2.control(.ping))
                            keepalive = Date().addingTimeInterval(1)
                        }
                        switch drw.channel {
                        case 0: try control.push(drw.body).forEach(commands.push)
                        case 2: try video.push(drw.body).forEach(media.push)
                        case 3: try audio.push(drw.body).forEach(media.push)
                        default: break
                        }
                    case CS2.Message.ping.rawValue:
                        try? await link.send(CS2.control(.pong))
                    default:
                        break
                    }
                }
            } catch {
                failure = error
            }
            commands.finish(failure)
            media.finish(failure)
        }
    }
}

final class Inbox: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [Data] = []
    private var failure: (any Error)?
    private let capacity: Int
    private var _dropped = 0

    init(capacity: Int) { self.capacity = capacity }

    var dropped: Int { lock.withLock { _dropped } }

    func push(_ item: Data) {
        lock.withLock {
            if items.count >= capacity { _dropped += 1 } else { items.append(item) }
        }
    }

    func finish(_ error: any Error) {
        lock.withLock { if failure == nil { failure = error } }
    }

    func pop(timeout: TimeInterval) async throws -> Data {
        let end = Date().addingTimeInterval(max(0, timeout))
        while true {
            let next: Result<Data, any Error>? = lock.withLock {
                if !items.isEmpty { return .success(items.removeFirst()) }
                return failure.map { .failure($0) }
            }
            if let next { return try next.get() }
            if Date() >= end { throw MiCameraProbeError.timeout(timeout) }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
    }
}
