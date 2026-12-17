import AVFoundation
import SwiftUI

/// Displays the latest time-sensitive video samples without a playback buffer.
@MainActor
final class MirrorVideoRenderer {
    let layer = AVSampleBufferDisplayLayer()
    private var format: CMVideoFormatDescription?
    private var configuration: Data?
    private var codec: String?

    var size: CGSize? {
        guard let format else { return nil }
        let dimensions = CMVideoFormatDescriptionGetDimensions(format)
        return CGSize(width: Int(dimensions.width), height: Int(dimensions.height))
    }

    init() {
        layer.videoGravity = .resizeAspect
    }

    func reset() {
        layer.sampleBufferRenderer.flush(removingDisplayedImage: true, completionHandler: nil)
        format = nil
        configuration = nil
        codec = nil
    }

    func enqueue(_ bytes: Data, codec: String, configuration: Data?) -> Bool {
        guard codec == "hevc" || codec == "h264" else { return false }
        if let configuration, configuration != self.configuration || codec != self.codec {
            guard let description = Self.format(codec: codec, parameterSets: Self.nalUnits(configuration)) else {
                return false
            }
            reset()
            self.configuration = configuration
            self.codec = codec
            format = description
        }
        guard self.codec == codec, let format else { return false }
        let renderer = layer.sampleBufferRenderer
        if renderer.status == .failed {
            reset()
            return false
        }
        let nalUnits = Self.nalUnits(bytes)
        guard !nalUnits.isEmpty else { return false }
        var payload = Data()
        for nal in nalUnits {
            var length = UInt32(nal.count).bigEndian
            withUnsafeBytes(of: &length) { payload.append(contentsOf: $0) }
            payload.append(nal)
        }
        var block: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(allocator: kCFAllocatorDefault, memoryBlock: nil,
            blockLength: payload.count, blockAllocator: kCFAllocatorDefault, customBlockSource: nil,
            offsetToData: 0, dataLength: payload.count, flags: 0, blockBufferOut: &block) == noErr,
            let block else { return false }
        let copied = payload.withUnsafeBytes { buffer in
            CMBlockBufferReplaceDataBytes(with: buffer.baseAddress!, blockBuffer: block,
                                          offsetIntoDestination: 0, dataLength: buffer.count)
        }
        guard copied == noErr else { return false }
        var size = payload.count
        var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: .zero, decodeTimeStamp: .invalid)
        var sample: CMSampleBuffer?
        guard CMSampleBufferCreateReady(allocator: kCFAllocatorDefault, dataBuffer: block,
            formatDescription: format, sampleCount: 1, sampleTimingEntryCount: 1, sampleTimingArray: &timing,
            sampleSizeEntryCount: 1, sampleSizeArray: &size, sampleBufferOut: &sample) == noErr,
            let sample,
            let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true),
            let attachment = CFArrayGetValueAtIndex(attachments, 0) else { return false }
        CFDictionarySetValue(unsafeBitCast(attachment, to: CFMutableDictionary.self),
            Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
            Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
        guard renderer.isReadyForMoreMediaData else { return false }
        renderer.enqueue(sample)
        return true
    }

    private static func nalUnits(_ data: Data) -> [Data] {
        let bytes = Array(data)
        var units: [Data] = []
        var start: Int?
        var zeros = 0
        for (index, byte) in bytes.enumerated() {
            if byte == 1, zeros >= 2 {
                let end = index - zeros
                if let start, end > start { units.append(Data(bytes[start..<end])) }
                start = index + 1
            }
            zeros = byte == 0 ? zeros + 1 : 0
        }
        if let start, start < bytes.count { units.append(Data(bytes[start...])) }
        return units
    }

    private static func format(codec: String, parameterSets: [Data]) -> CMVideoFormatDescription? {
        let types = codec == "hevc" ? [32, 33, 34] : [7, 8]
        let sets = types.compactMap { type in
            parameterSets.first { unit in
                guard let first = unit.first else { return false }
                return codec == "hevc" ? Int((first >> 1) & 0x3f) == type : Int(first & 0x1f) == type
            } as NSData?
        }
        guard sets.count == types.count else { return nil }
        let pointers = sets.map { $0.bytes.assumingMemoryBound(to: UInt8.self) }
        let sizes = sets.map(\.length)
        var description: CMVideoFormatDescription?
        let result = withExtendedLifetime(sets) {
            if codec == "hevc" {
                return CMVideoFormatDescriptionCreateFromHEVCParameterSets(allocator: kCFAllocatorDefault,
                    parameterSetCount: sets.count, parameterSetPointers: pointers, parameterSetSizes: sizes,
                    nalUnitHeaderLength: 4, extensions: nil, formatDescriptionOut: &description)
            }
            return CMVideoFormatDescriptionCreateFromH264ParameterSets(allocator: kCFAllocatorDefault,
                parameterSetCount: sets.count, parameterSetPointers: pointers, parameterSetSizes: sizes,
                nalUnitHeaderLength: 4, formatDescriptionOut: &description)
        }
        guard result == noErr, let description else { return nil }
        let size = CMVideoFormatDescriptionGetDimensions(description)
        return (1...1920).contains(size.width) && (1...1920).contains(size.height) ? description : nil
    }
}

struct MirrorVideoView: NSViewRepresentable {
    let renderer: MirrorVideoRenderer

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        view.layer = renderer.layer
        view.wantsLayer = true
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {}
}
