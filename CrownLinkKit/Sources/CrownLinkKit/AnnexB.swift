import CoreMedia
import Foundation

/// VideoToolbox writes H.264 as AVCC: each NAL unit has a 4-byte length in front of it, and the
/// SPS and PPS are in the format description. llts carries Annex-B: start codes, with the SPS
/// and PPS in front of each keyframe.
enum AnnexB {
    private static let startCode: [UInt8] = [0, 0, 0, 1]

    /// The access unit in `sample` as Annex-B, and whether it is a keyframe.
    static func accessUnit(from sample: CMSampleBuffer) -> (unit: Data, keyframe: Bool)? {
        guard let block = CMSampleBufferGetDataBuffer(sample) else { return nil }
        let keyframe = isKeyframe(sample)
        var unit = Data()
        if keyframe, let format = CMSampleBufferGetFormatDescription(sample) {
            for parameterSet in parameterSets(format) {
                unit.append(contentsOf: startCode)
                unit.append(parameterSet)
            }
        }
        let length = CMBlockBufferGetDataLength(block)
        var avcc = Data(count: length)
        let copied = avcc.withUnsafeMutableBytes { buffer -> OSStatus in
            guard let base = buffer.baseAddress else { return -1 }
            return CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: length, destination: base)
        }
        guard copied == noErr else { return nil }
        var offset = 0
        while offset + 4 <= avcc.count {
            let size = avcc[offset ..< offset + 4].reduce(0) { ($0 << 8) | Int($1) }
            offset += 4
            guard size > 0, offset + size <= avcc.count else { break }
            unit.append(contentsOf: startCode)
            unit.append(avcc[offset ..< offset + size])
            offset += size
        }
        return (unit, keyframe)
    }

    private static func isKeyframe(_ sample: CMSampleBuffer) -> Bool {
        guard let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false)
            as? [[CFString: Any]], let first = attachments.first
        else { return true }
        return !(first[kCMSampleAttachmentKey_NotSync] as? Bool ?? false)
    }

    private static func parameterSets(_ format: CMFormatDescription) -> [Data] {
        var count = 0
        guard CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
            format, parameterSetIndex: 0, parameterSetPointerOut: nil, parameterSetSizeOut: nil,
            parameterSetCountOut: &count, nalUnitHeaderLengthOut: nil) == noErr
        else { return [] }
        return (0 ..< count).compactMap { index in
            var pointer: UnsafePointer<UInt8>?
            var size = 0
            guard CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
                format, parameterSetIndex: index, parameterSetPointerOut: &pointer, parameterSetSizeOut: &size,
                parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil) == noErr,
                let pointer
            else { return nil }
            return Data(bytes: pointer, count: size)
        }
    }
}
