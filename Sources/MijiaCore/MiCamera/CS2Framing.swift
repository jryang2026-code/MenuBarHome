import Foundation

/// CS2 P2P framing for the phase-0 probe, mirroring go2rtc v1.10.0 `pkg/xiaomi/miss/cs2/conn.go`.
/// Only the LAN search, punch/ready handshake and the TCP media path are covered; CS2/UDP media
/// (DRW acks, reordering) is out of scope for phase 0.
public enum CS2 {
    public static let port: UInt16 = 32108
    static let magic: UInt8 = 0xF1
    static let magicDrw: UInt8 = 0xD1
    static let magicTCP: UInt8 = 0x68

    public enum Message: UInt8, Sendable {
        case lanSearch = 0x30
        case punch = 0x41
        case readyUDP = 0x42
        case readyTCP = 0x43
        case drw = 0xD0
        case drwAck = 0xD1
        case ping = 0xE0
        case pong = 0xE1
        case close = 0xF0
        case closeAck = 0xF1
    }

    /// Four-byte control message such as LAN search, ping, pong or close.
    public static func control(_ type: Message) -> Data { Data([magic, type.rawValue, 0, 0]) }

    public static func type(of message: Data) -> UInt8? {
        message.count >= 2 ? message[message.startIndex + 1] : nil
    }

    /// `WriteUntil` only accepts datagrams of at least 16 bytes from the camera IP.
    public static func isHandshakeReply(_ datagram: Data, _ types: Set<Message>) -> Bool {
        guard datagram.count >= 16, let raw = type(of: datagram), let message = Message(rawValue: raw) else { return false }
        return types.contains(message)
    }

    /// `marshalCmd`: the command id is written big-endian, while `ReadCommand` reads replies
    /// little-endian. Upstream does both, so the probe copies the asymmetry as is.
    public static func command(channel: UInt8 = 0, sequence: UInt16, command: UInt32, payload: Data) -> Data {
        var out = Data([magic, Message.drw.rawValue])
        out += be16(UInt16(truncatingIfNeeded: 12 + payload.count))
        out += Data([magicDrw, channel]) + be16(sequence)
        out += be32(UInt32(4 + payload.count)) + be32(command)
        return out + payload
    }

    /// `ReadCommand`: little-endian command id, then the body.
    public static func readCommand(_ record: Data) -> (command: UInt32, body: Data)? {
        let bytes = [UInt8](record)
        guard bytes.count >= 4 else { return nil }
        let id = (0..<4).reduce(UInt32(0)) { $0 | UInt32(bytes[$1]) << (8 * $1) }
        return (id, Data(bytes[4...]))
    }

    public struct DRW: Equatable, Sendable {
        public let channel: UInt8
        public let sequence: UInt16
        public let body: Data
    }

    /// `f1 d0 <size16> d1 <channel> <seq16> <body…>`.
    public static func drw(_ message: Data) -> DRW? {
        let bytes = [UInt8](message)
        guard bytes.count >= 8, bytes[1] == Message.drw.rawValue else { return nil }
        return DRW(channel: bytes[5], sequence: UInt16(bytes[6]) << 8 | UInt16(bytes[7]), body: Data(bytes[8...]))
    }

    /// `tcpConn.Write`: 8-byte header holding the big-endian length and `0x68`, then the message.
    public static func tcpFrame(_ message: Data) -> Data {
        be16(UInt16(truncatingIfNeeded: message.count)) + Data([magicTCP, 0, 0, 0, 0, 0]) + message
    }

    /// `tcpConn.Read`: splits the TCP byte stream back into CS2 messages.
    public struct TCPDeframer: Sendable {
        private var pending = Data()

        public init() {}

        public mutating func append(_ chunk: Data) { pending.append(chunk) }

        public mutating func next() -> Data? {
            let bytes = [UInt8](pending.prefix(2))
            guard pending.count >= 8, bytes.count == 2 else { return nil }
            let length = Int(bytes[0]) << 8 | Int(bytes[1])
            guard pending.count >= 8 + length else { return nil }
            let message = Data(pending.dropFirst(8).prefix(length))
            pending = Data(pending.dropFirst(8 + length))
            return message
        }
    }

    /// `dataChannel.Push`: a channel's DRW bodies carry records with a big-endian 32-bit size.
    /// Unlike upstream, a record of four bytes or fewer is released as soon as it is complete, and a
    /// declared size above `maxRecord` is an error instead of an unbounded wait.
    public struct Reassembler: Sendable {
        public enum Failure: Error, Equatable, Sendable { case recordTooLarge(Int) }
        private var pending = Data()
        private let maxRecord: Int

        public init(maxRecord: Int) { self.maxRecord = maxRecord }

        public mutating func push(_ chunk: Data) throws -> [Data] {
            pending.append(chunk)
            var records: [Data] = []
            while pending.count >= 4 {
                let head = [UInt8](pending.prefix(4))
                let size = Int(head[0]) << 24 | Int(head[1]) << 16 | Int(head[2]) << 8 | Int(head[3])
                guard size <= maxRecord else { throw Failure.recordTooLarge(size) }
                guard pending.count >= 4 + size else { break }
                records.append(Data(pending.dropFirst(4).prefix(size)))
                pending = Data(pending.dropFirst(4 + size))
            }
            return records
        }
    }

    static func be16(_ value: UInt16) -> Data { Data([UInt8(value >> 8), UInt8(value & 0xFF)]) }
    static func be32(_ value: UInt32) -> Data { MissProtocol.bigEndian(value) }
}
