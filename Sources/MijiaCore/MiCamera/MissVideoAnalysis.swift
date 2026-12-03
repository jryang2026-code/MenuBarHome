import Foundation

/// Annex B access-unit inspection for the MISS probe: NAL types, keyframes and SPS resolution.
public enum AnnexB {
    /// NAL units without start codes; bytes before the first start code are dropped.
    public static func split(_ data: Data) -> [Data] {
        let bytes = [UInt8](data)
        var starts: [(code: Int, body: Int)] = []
        var index = 0
        while index + 2 < bytes.count {
            if bytes[index] == 0, bytes[index + 1] == 0 {
                if bytes[index + 2] == 1 {
                    starts.append((index, index + 3)); index += 3; continue
                }
                if bytes[index + 2] == 0, index + 3 < bytes.count, bytes[index + 3] == 1 {
                    starts.append((index, index + 4)); index += 4; continue
                }
            }
            index += 1
        }
        return starts.enumerated().compactMap { offset, start in
            let end = offset + 1 < starts.count ? starts[offset + 1].code : bytes.count
            return end > start.body ? Data(bytes[start.body..<end]) : nil
        }
    }

    public static func nalType(_ nal: Data, hevc: Bool) -> Int {
        guard let first = nal.first else { return -1 }
        return hevc ? Int(first >> 1) & 0x3F : Int(first) & 0x1F
    }

    public static func isKeyframe(_ nals: [Data], hevc: Bool) -> Bool {
        nals.contains { nal in
            let type = nalType(nal, hevc: hevc)
            return hevc ? (16...21).contains(type) : type == 5
        }
    }

    public static func sps(in nals: [Data], hevc: Bool) -> Data? {
        nals.first { nalType($0, hevc: hevc) == (hevc ? 33 : 7) }
    }

    /// Display size from an H.264 SPS NAL (header included), honouring frame cropping.
    public static func h264Resolution(sps: Data) -> (width: Int, height: Int)? {
        var r = BitReader(rbsp(sps.dropFirst(1)))
        guard let profile = r.bits(8) else { return nil }
        _ = r.bits(16)
        _ = r.ue()
        var chroma = 1
        var separatePlanes = false
        if [100, 110, 122, 244, 44, 83, 86, 118, 128, 138, 139, 134, 135].contains(profile) {
            chroma = r.ue() ?? 1
            if chroma == 3 { separatePlanes = r.bits(1) == 1 }
            _ = r.ue(); _ = r.ue(); _ = r.bits(1)
            if r.bits(1) == 1 {
                for list in 0..<(chroma == 3 ? 12 : 8) where r.bits(1) == 1 {
                    var last = 8, next = 8
                    for _ in 0..<(list < 6 ? 16 : 64) where next != 0 {
                        next = (last + (r.se() ?? 0) + 256) % 256
                        last = next == 0 ? last : next
                    }
                }
            }
        }
        _ = r.ue()
        switch r.ue() {
        case 0: _ = r.ue()
        case 1:
            _ = r.bits(1)
            guard r.se() != nil, r.se() != nil, let cycle = r.ue(), cycle <= 255 else { return nil }
            for _ in 0..<cycle where r.se() == nil { return nil }
        default: break
        }
        _ = r.ue(); _ = r.bits(1)
        guard let widthMbs = r.ue(), let heightUnits = r.ue(), let frameMbsOnly = r.bits(1) else { return nil }
        if frameMbsOnly == 0 { _ = r.bits(1) }
        _ = r.bits(1)
        var crop = (0, 0, 0, 0)
        if r.bits(1) == 1 {
            guard let left = r.ue(), let right = r.ue(), let top = r.ue(), let bottom = r.ue() else { return nil }
            crop = (left, right, top, bottom)
        }
        let monochrome = chroma == 0 || separatePlanes
        let unitX = monochrome ? 1 : (chroma == 3 ? 1 : 2)
        let unitY = (monochrome ? 1 : (chroma == 1 ? 2 : 1)) * (2 - frameMbsOnly)
        let width = (widthMbs + 1) * 16 - unitX * (crop.0 + crop.1)
        let height = (2 - frameMbsOnly) * (heightUnits + 1) * 16 - unitY * (crop.2 + crop.3)
        return width > 0 && height > 0 ? (width, height) : nil
    }

    /// Display size from an HEVC SPS NAL (two-byte header included), honouring the conformance window.
    public static func hevcResolution(sps: Data) -> (width: Int, height: Int)? {
        var r = BitReader(rbsp(sps.dropFirst(2)))
        _ = r.bits(4)
        guard let maxSubLayersMinus1 = r.bits(3) else { return nil }
        _ = r.bits(1)
        _ = r.bits(96)
        var subLayerFlags: [(profile: Bool, level: Bool)] = []
        for _ in 0..<maxSubLayersMinus1 { subLayerFlags.append((r.bits(1) == 1, r.bits(1) == 1)) }
        if maxSubLayersMinus1 > 0 { for _ in maxSubLayersMinus1..<8 { _ = r.bits(2) } }
        for flags in subLayerFlags {
            if flags.profile { _ = r.bits(88) }
            if flags.level { _ = r.bits(8) }
        }
        _ = r.ue()
        guard let chroma = r.ue() else { return nil }
        if chroma == 3 { _ = r.bits(1) }
        guard var width = r.ue(), var height = r.ue(), let window = r.bits(1) else { return nil }
        if window == 1 {
            guard let left = r.ue(), let right = r.ue(), let top = r.ue(), let bottom = r.ue() else { return nil }
            width -= (chroma == 1 || chroma == 2 ? 2 : 1) * (left + right)
            height -= (chroma == 1 ? 2 : 1) * (top + bottom)
        }
        return width > 0 && height > 0 ? (width, height) : nil
    }

    /// Drops emulation-prevention bytes (`00 00 03`).
    static func rbsp(_ data: Data) -> [UInt8] {
        var out: [UInt8] = []
        out.reserveCapacity(data.count)
        var zeros = 0
        for byte in data {
            if zeros >= 2, byte == 3 { zeros = 0; continue }
            zeros = byte == 0 ? zeros + 1 : 0
            out.append(byte)
        }
        return out
    }
}

struct BitReader {
    private let bytes: [UInt8]
    private var position = 0

    init(_ bytes: [UInt8]) { self.bytes = bytes }

    /// Reads up to 64 bits MSB-first; `nil` once the buffer runs out.
    mutating func bits(_ count: Int) -> Int? {
        guard count > 0, position + count <= bytes.count * 8 else { return count == 0 ? 0 : nil }
        var value: UInt64 = 0
        for _ in 0..<count {
            let bit = bytes[position >> 3] >> (7 - UInt8(position & 7)) & 1
            value = value << 1 | UInt64(bit)
            position += 1
        }
        return Int(truncatingIfNeeded: value)
    }

    mutating func ue() -> Int? {
        var zeros = 0
        while true {
            guard let bit = bits(1) else { return nil }
            if bit == 1 { break }
            zeros += 1
            if zeros > 31 { return nil }
        }
        guard let tail = bits(zeros) else { return nil }
        return (1 << zeros) - 1 + tail
    }

    mutating func se() -> Int? {
        guard let code = ue() else { return nil }
        return code.isMultiple(of: 2) ? -(code / 2) : (code + 1) / 2
    }
}

/// Rolling stream facts for the probe report. Holds no media bytes.
public struct MissStreamStats: Sendable {
    public private(set) var videoCodec: MissProtocol.Codec?
    public private(set) var audioCodec: MissProtocol.Codec?
    public private(set) var audioSampleRate: Int?
    public private(set) var resolution: (width: Int, height: Int)?
    public private(set) var videoFrames = 0
    public private(set) var keyframes = 0
    public private(set) var largestFrame = 0
    private var firstTimestamp: UInt64?
    private var lastTimestamp: UInt64?
    private var keyframeTimestamps: [UInt64] = []

    public init() {}

    public mutating func record(_ header: MissProtocol.PacketHeader, payload: Data) {
        guard header.codec.isVideo else {
            if audioCodec == nil {
                audioCodec = header.codec
                audioSampleRate = header.audioSampleRate
            }
            return
        }
        let hevc = header.codec == .h265
        videoCodec = header.codec
        videoFrames += 1
        largestFrame = max(largestFrame, payload.count)
        firstTimestamp = firstTimestamp ?? header.timestamp
        lastTimestamp = header.timestamp
        let nals = AnnexB.split(payload)
        if AnnexB.isKeyframe(nals, hevc: hevc) {
            keyframes += 1
            keyframeTimestamps.append(header.timestamp)
        }
        if resolution == nil, let sps = AnnexB.sps(in: nals, hevc: hevc) {
            resolution = hevc ? AnnexB.hevcResolution(sps: sps) : AnnexB.h264Resolution(sps: sps)
        }
    }

    /// Frames per second from media timestamps (milliseconds on most models).
    public var framesPerSecond: Double? {
        guard let first = firstTimestamp, let last = lastTimestamp, last > first, videoFrames > 1 else { return nil }
        return Double(videoFrames - 1) * 1000 / Double(last - first)
    }

    public var keyframeIntervalMilliseconds: Double? {
        guard keyframeTimestamps.count > 1, let first = keyframeTimestamps.first, let last = keyframeTimestamps.last, last > first else { return nil }
        return Double(last - first) / Double(keyframeTimestamps.count - 1)
    }

    public var summary: String {
        let size = resolution.map { "\($0.width)x\($0.height)" } ?? "unknown"
        let fps = framesPerSecond.map { String(format: "%.1f", $0) } ?? "unknown"
        let gop = keyframeIntervalMilliseconds.map { String(format: "%.0f ms", $0) } ?? "unknown"
        let audio = audioCodec.map { "\($0.name)@\(audioSampleRate ?? 0)Hz" } ?? "none"
        return "video=\(videoCodec?.name ?? "none") size=\(size) fps=\(fps) frames=\(videoFrames) keyframes=\(keyframes) "
            + "keyframe_interval=\(gop) largest_frame=\(largestFrame)B audio=\(audio)"
    }
}
