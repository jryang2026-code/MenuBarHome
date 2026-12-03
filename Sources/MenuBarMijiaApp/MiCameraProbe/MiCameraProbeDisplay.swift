import AVFoundation
import CoreMedia
import Foundation
import MijiaCore

/// Hands Annex B access units to an `AVSampleBufferDisplayLayer` as AVCC samples. Optionally writes
/// the raw stream to a dump file the maintainer opted into.
@MainActor
final class MiCameraProbeDisplay: MiCameraFrameSink {
    let layer = AVSampleBufferDisplayLayer()
    private var format: CMVideoFormatDescription?
    private var parameterSets: [Int: Data] = [:]
    private var sawKeyframe = false
    private var failure: String?
    private var dump: FileHandle?
    private var dumpedBytes = 0
    private static let dumpLimit = 32 << 20

    init() { layer.videoGravity = .resizeAspect }

    /// Resets per-run state; `dumpURL` is set only when the maintainer opted into a raw dump.
    func begin(dumpURL: URL?) {
        failure = nil
        sawKeyframe = false
        dumpedBytes = 0
        if let dumpURL, FileManager.default.createFile(atPath: dumpURL.path, contents: nil, attributes: [.posixPermissions: 0o600]) {
            dump = try? FileHandle(forWritingTo: dumpURL)
        }
    }

    func render(codec: MissProtocol.Codec, accessUnit: Data, keyframe: Bool) async -> Bool {
        if let dump, dumpedBytes < Self.dumpLimit {
            try? dump.write(contentsOf: accessUnit)
            dumpedBytes += accessUnit.count
        }
        let hevc = codec == .h265
        let parameterTypes: Set<Int> = hevc ? [32, 33, 34] : [7, 8]
        var slices: [Data] = []
        for nal in AnnexB.split(accessUnit) {
            let type = AnnexB.nalType(nal, hevc: hevc)
            if parameterTypes.contains(type) {
                if parameterSets[type] != nal { parameterSets[type] = nal; format = nil }
            } else {
                slices.append(nal)
            }
        }
        if format == nil { format = makeFormat(hevc: hevc, types: parameterTypes.sorted()) }
        sawKeyframe = sawKeyframe || keyframe
        guard let format, sawKeyframe, !slices.isEmpty, let sample = makeSample(slices, format: format) else { return false }
        layer.sampleBufferRenderer.enqueue(sample)
        if let error = layer.sampleBufferRenderer.error {
            failure = "display layer: \(error.localizedDescription)"
            return false
        }
        return layer.sampleBufferRenderer.status != .failed
    }

    func renderFailure() async -> String? {
        failure ?? (format == nil ? "no decodable parameter sets (VPS/SPS/PPS) received" : nil)
    }

    func finish() async -> Bool {
        layer.sampleBufferRenderer.flush(removingDisplayedImage: true, completionHandler: nil)
        try? dump?.close()
        dump = nil
        parameterSets.removeAll()
        format = nil
        return true
    }

    private func makeFormat(hevc: Bool, types: [Int]) -> CMVideoFormatDescription? {
        let sets = types.compactMap { parameterSets[$0] }
        guard sets.count == types.count else { return nil }
        var description: CMVideoFormatDescription?
        let pointers = sets.map { set -> UnsafeMutablePointer<UInt8> in
            let pointer = UnsafeMutablePointer<UInt8>.allocate(capacity: set.count)
            set.copyBytes(to: pointer, count: set.count)
            return pointer
        }
        defer { pointers.forEach { $0.deallocate() } }
        let starts = pointers.map { UnsafePointer($0) }
        let sizes = sets.map(\.count)
        let status = hevc
            ? CMVideoFormatDescriptionCreateFromHEVCParameterSets(allocator: nil, parameterSetCount: sets.count, parameterSetPointers: starts,
                                                                  parameterSetSizes: sizes, nalUnitHeaderLength: 4, extensions: nil, formatDescriptionOut: &description)
            : CMVideoFormatDescriptionCreateFromH264ParameterSets(allocator: nil, parameterSetCount: sets.count, parameterSetPointers: starts,
                                                                  parameterSetSizes: sizes, nalUnitHeaderLength: 4, formatDescriptionOut: &description)
        if status != noErr { failure = "format description OSStatus \(status)" }
        return description
    }

    private func makeSample(_ slices: [Data], format: CMVideoFormatDescription) -> CMSampleBuffer? {
        var avcc = Data()
        for nal in slices {
            avcc += MissProtocolBytes.bigEndian(UInt32(nal.count)) + nal
        }
        var block: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: avcc.count, blockAllocator: nil,
                                                 customBlockSource: nil, offsetToData: 0, dataLength: avcc.count, flags: 0,
                                                 blockBufferOut: &block) == noErr, let block else { return nil }
        let copied = avcc.withUnsafeBytes { CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: block, offsetIntoDestination: 0, dataLength: avcc.count) }
        guard copied == noErr else { return nil }
        var sample: CMSampleBuffer?
        var size = avcc.count
        guard CMSampleBufferCreateReady(allocator: nil, dataBuffer: block, formatDescription: format, sampleCount: 1, sampleTimingEntryCount: 0,
                                        sampleTimingArray: nil, sampleSizeEntryCount: 1, sampleSizeArray: &size, sampleBufferOut: &sample) == noErr,
              let sample else { return nil }
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true), CFArrayGetCount(attachments) > 0 {
            let first = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
            CFDictionarySetValue(first, Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                                 Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
        }
        return sample
    }
}

private enum MissProtocolBytes {
    static func bigEndian(_ value: UInt32) -> Data {
        withUnsafeBytes(of: value.bigEndian) { Data($0) }
    }
}
