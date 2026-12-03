import Darwin
import Foundation
import MijiaCore

/// CS2 sockets for the developer probe: an unconnected UDP socket for LAN search and punch/ready
/// (replies come from a new port, as in go2rtc `udpConn`), then TCP to that port. All waits poll in
/// 100 ms slices so cancellation and `close()` end them promptly.
final class MiCameraSocketLink: MiCameraLink, @unchecked Sendable {
    enum Failure: Error, CustomStringConvertible {
        case socket(String, Int32)
        case badAddress

        var description: String {
            switch self {
            case .badAddress: return "not an IPv4 address"
            case let .socket(call, code):
                let hint = [EHOSTUNREACH, ENETUNREACH, EPERM, EACCES].contains(code)
                    ? " — macOS Local Network permission may be denied (System Settings › Privacy & Security › Local Network), or the camera is not on this subnet"
                    : ""
                return "\(call): \(String(cString: strerror(code))) (errno \(code))\(hint)"
            }
        }
    }

    private let lock = NSLock()
    /// Keeps the reader's ping/pong from interleaving with a command on the TCP stream.
    private let writeLock = NSLock()
    private var udp: Int32
    private var tcp: Int32 = -1
    private var peer: sockaddr_in
    private var closed = false
    /// Only `receive()` touches this, and only the probe's single reader calls it.
    private var deframer = CS2.TCPDeframer()

    init(host: String) throws {
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = CS2.port.bigEndian
        guard inet_pton(AF_INET, host, &address.sin_addr) == 1 else { throw Failure.badAddress }
        peer = address
        udp = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard udp >= 0 else { throw Failure.socket("socket", errno) }
        _ = fcntl(udp, F_SETFL, O_NONBLOCK)
    }

    deinit { close() }

    var isClosed: Bool { lock.withLock { closed } }

    func close() {
        lock.withLock {
            closed = true
            if tcp >= 0 { Darwin.shutdown(tcp, SHUT_RDWR); Darwin.close(tcp); tcp = -1 }
            if udp >= 0 { Darwin.close(udp); udp = -1 }
        }
    }

    func exchange(_ packet: Data, accept: @escaping @Sendable (Data) -> Bool) async throws -> Data {
        try await blocking { cancelled in
            var nextSend = Date.distantPast
            var buffer = [UInt8](repeating: 0, count: 1500)
            while true {
                guard !cancelled(), let fd = self.descriptor(tcp: false) else { throw CancellationError() }
                if Date() >= nextSend {
                    try self.sendDatagram(packet, fd: fd)
                    nextSend = Date().addingTimeInterval(1)
                }
                guard try self.wait(fd, events: POLLIN) else { continue }
                var from = sockaddr_in()
                var length = socklen_t(MemoryLayout<sockaddr_in>.size)
                let count = withUnsafeMutablePointer(to: &from) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { recvfrom(fd, &buffer, buffer.count, 0, $0, &length) }
                }
                guard count > 0 else { continue }
                let reply = Data(buffer[0..<count])
                let expected = self.lock.withLock { self.peer.sin_addr.s_addr }
                guard from.sin_addr.s_addr == expected, accept(reply) else { continue }
                self.lock.withLock { self.peer.sin_port = from.sin_port }
                return reply
            }
        }
    }

    func connectTCP() async throws {
        try await blocking { cancelled in
            let fd = socket(AF_INET, SOCK_STREAM, IPPROTO_TCP)
            guard fd >= 0 else { throw Failure.socket("socket", errno) }
            var on: Int32 = 1
            setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
            _ = fcntl(fd, F_SETFL, O_NONBLOCK)
            let stored: Bool = self.lock.withLock {
                guard !self.closed else { return false }
                self.tcp = fd
                return true
            }
            guard stored else { Darwin.close(fd); throw CancellationError() }
            var target = self.lock.withLock { self.peer }
            let result = withUnsafePointer(to: &target) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
            }
            guard result != 0 else { return }
            guard errno == EINPROGRESS else { throw Failure.socket("connect", errno) }
            while !(try self.wait(fd, events: POLLOUT)) {
                if cancelled() { throw CancellationError() }
            }
            var status: Int32 = 0
            var size = socklen_t(MemoryLayout<Int32>.size)
            getsockopt(fd, SOL_SOCKET, SO_ERROR, &status, &size)
            if status != 0 { throw Failure.socket("connect", status) }
        }
    }

    func send(_ message: Data) async throws {
        try await blocking { cancelled in
            if let fd = self.descriptor(tcp: true) {
                self.writeLock.lock()
                defer { self.writeLock.unlock() }
                var remaining = [UInt8](CS2.tcpFrame(message))[...]
                while !remaining.isEmpty {
                    if cancelled() { throw CancellationError() }
                    let written = remaining.withUnsafeBytes { Darwin.send(fd, $0.baseAddress, $0.count, 0) }
                    if written > 0 { remaining = remaining.dropFirst(written); continue }
                    guard errno == EAGAIN else { throw Failure.socket("send", errno) }
                    _ = try self.wait(fd, events: POLLOUT)
                }
            } else if let fd = self.descriptor(tcp: false) {
                try self.sendDatagram(message, fd: fd)
            } else {
                throw MiCameraProbeError.linkClosed
            }
        }
    }

    func receive() async throws -> Data {
        try await blocking { cancelled in
            var buffer = [UInt8](repeating: 0, count: 64 << 10)
            while true {
                if let message = self.deframer.next() { return message }
                guard !cancelled(), let fd = self.descriptor(tcp: true) else { throw MiCameraProbeError.linkClosed }
                guard try self.wait(fd, events: POLLIN) else { continue }
                let count = recv(fd, &buffer, buffer.count, 0)
                if count == 0 { throw MiCameraProbeError.linkClosed }
                if count < 0 {
                    guard errno == EAGAIN else { throw Failure.socket("recv", errno) }
                    continue
                }
                self.deframer.append(Data(buffer[0..<count]))
            }
        }
    }

    private func descriptor(tcp: Bool) -> Int32? {
        lock.withLock {
            let fd = tcp ? self.tcp : udp
            return closed || fd < 0 ? nil : fd
        }
    }

    private func sendDatagram(_ data: Data, fd: Int32) throws {
        var target = lock.withLock { peer }
        let sent = data.withUnsafeBytes { bytes in
            withUnsafePointer(to: &target) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    sendto(fd, bytes.baseAddress, bytes.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
        }
        if sent < 0 { throw Failure.socket("sendto", errno) }
    }

    /// One 100 ms poll slice; true when `fd` is ready.
    private func wait(_ fd: Int32, events: Int32) throws -> Bool {
        var entry = pollfd(fd: fd, events: Int16(events), revents: 0)
        let ready = poll(&entry, 1, 100)
        if ready < 0, errno != EINTR { throw Failure.socket("poll", errno) }
        if ready > 0, entry.revents & Int16(POLLNVAL | POLLERR) != 0, isClosed { throw MiCameraProbeError.linkClosed }
        return ready > 0
    }

    /// Runs `body` off the cooperative pool; `cancelled()` turns true when the task is cancelled.
    private func blocking<T: Sendable>(_ body: @escaping @Sendable (@escaping @Sendable () -> Bool) throws -> T) async throws -> T {
        let flag = CancelFlag()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async {
                    continuation.resume(with: Result { try body { flag.isSet } })
                }
            }
        } onCancel: {
            flag.set()
        }
    }
}

private final class CancelFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    var isSet: Bool { lock.withLock { value } }
    func set() { lock.withLock { value = true } }
}
