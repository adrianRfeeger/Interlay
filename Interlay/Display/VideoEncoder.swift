//
//  VideoEncoder.swift
//  Interlay
//
//  Hardware-accelerated H.264 and HEVC encoder using VideoToolbox, outputting Annex-B NALUs.
//

import CoreMedia
import CoreVideo
import Foundation
import VideoToolbox

public enum DisplayVideoCodec: String, CaseIterable, Codable, Sendable {
    case h264, hevc

    var label: String { self == .hevc ? "HEVC (H.265)" : "H.264" }
    var format: CMVideoCodecType { self == .hevc ? kCMVideoCodecType_HEVC : kCMVideoCodecType_H264 }
    var profile: CFString { self == .hevc ? kVTProfileLevel_HEVC_Main_AutoLevel : kVTProfileLevel_H264_High_AutoLevel }
    var applicationProtocol: String {
        self == .hevc ? "interlay-display-hevc/1" : "interlay-display-resize/1"
    }
}

public final class VideoEncoder: @unchecked Sendable {
    private let codec: DisplayVideoCodec
    private var session: VTCompressionSession?
    private var frameWidth = 0
    private var frameHeight = 0
    private let encodeQueue = DispatchQueue(label: "com.adrianfeeger.interlay.display.encode", qos: .userInteractive)
    private let onEncodedFrame: @Sendable (Data, UInt64, Bool) -> Void
    private var forceNextKeyframe = false
    private var latestImage: CVImageBuffer?
    private var latestTimestamp = CMTime.invalid
    private let pendingFrames = DispatchSemaphore(value: 2)
    private let statisticsLock = NSLock()
    private var encoderDrops = 0

    func takeDroppedFrames() -> Int {
        statisticsLock.withLock {
            let count = encoderDrops
            encoderDrops = 0
            return count
        }
    }

    public init(codec: DisplayVideoCodec = .h264, onEncodedFrame: @escaping @Sendable (Data, UInt64, Bool) -> Void) {
        self.codec = codec
        self.onEncodedFrame = onEncodedFrame
    }

    public func start(width: Int, height: Int, fps: Double, bitrateMbps: Int = 16) throws {
        var newSession: VTCompressionSession?
        let encoderSpec: [CFString: Any] = [
            kVTVideoEncoderSpecification_EnableHardwareAcceleratedVideoEncoder: true
        ]
        let status = VTCompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            width: Int32(width),
            height: Int32(height),
            codecType: codec.format,
            encoderSpecification: encoderSpec as CFDictionary,
            imageBufferAttributes: nil,
            compressedDataAllocator: nil,
            outputCallback: nil,
            refcon: nil,
            compressionSessionOut: &newSession
        )
        guard status == noErr, let session = newSession else {
            throw NSError(
                domain: "Interlay.VideoEncoder",
                code: Int(status),
                userInfo: [NSLocalizedDescriptionKey: "VTCompressionSessionCreate failed (\(status))"]
            )
        }

        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AllowFrameReordering, value: kCFBooleanFalse)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_ProfileLevel, value: codec.profile)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AverageBitRate, value: NSNumber(value: bitrateMbps * 1_000_000))
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_ExpectedFrameRate, value: NSNumber(value: fps))
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_MaxKeyFrameInterval, value: NSNumber(value: Int(fps)))
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration, value: NSNumber(value: 1.0))

        let preparationStatus = VTCompressionSessionPrepareToEncodeFrames(session)
        guard preparationStatus == noErr else {
            VTCompressionSessionInvalidate(session)
            throw NSError(
                domain: "Interlay.VideoEncoder",
                code: Int(preparationStatus),
                userInfo: [NSLocalizedDescriptionKey: "The Mac could not prepare \(width) × \(height) \(codec.label) encoding (\(preparationStatus))."]
            )
        }
        frameWidth = width
        frameHeight = height
        self.session = session
        InterlayLog("VideoEncoder: started \(codec.label) \(width)x\(height)@\(Int(fps))fps \(bitrateMbps)Mbps")
    }

    public func updateBitrate(_ bitrateMbps: Int) {
        encodeQueue.async { [weak self] in
            guard let self, let session = self.session else { return }
            VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AverageBitRate, value: NSNumber(value: bitrateMbps * 1_000_000))
            InterlayLog("VideoEncoder: updated bitrate to \(bitrateMbps)Mbps")
        }
    }

    public func requestKeyframe() {
        encodeQueue.async { [weak self] in
            guard let self else { return }
            if let image = self.latestImage {
                // ScreenCaptureKit may stop emitting complete frames on a static desktop.
                let timestamp = CMTimeAdd(self.latestTimestamp, CMTime(value: 1, timescale: 1_000_000))
                self.submit(image, timestamp: timestamp, duration: .invalid, keyframe: true)
            } else {
                self.forceNextKeyframe = true
            }
        }
    }

    public func encode(sampleBuffer: CMSampleBuffer) {
        guard let image = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        guard pendingFrames.wait(timeout: .now()) == .success else {
            statisticsLock.withLock { encoderDrops += 1 }
            return
        }
        let timestamp = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        let duration = CMSampleBufferGetDuration(sampleBuffer)
        encodeQueue.async { [weak self] in
            guard let self else { return }
            defer { self.pendingFrames.signal() }
            guard CVPixelBufferGetWidth(image) == self.frameWidth,
                  CVPixelBufferGetHeight(image) == self.frameHeight else { return }
            self.latestImage = image
            self.submit(image, timestamp: timestamp, duration: duration, keyframe: self.forceNextKeyframe)
            self.forceNextKeyframe = false
        }
    }

    private func submit(_ image: CVImageBuffer, timestamp: CMTime, duration: CMTime, keyframe: Bool) {
        guard let session else { return }
        let timestamp = latestTimestamp.isValid && CMTimeCompare(timestamp, latestTimestamp) <= 0
            ? CMTimeAdd(latestTimestamp, CMTime(value: 1, timescale: 1_000_000)) : timestamp
        latestTimestamp = timestamp
        let properties = keyframe ? [kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary : nil
        let status = VTCompressionSessionEncodeFrame(
            session,
            imageBuffer: image,
            presentationTimeStamp: timestamp,
            duration: duration,
            frameProperties: properties,
            infoFlagsOut: nil
        ) { [weak self] status, flags, encodedBuffer in
            guard let self else { return }
            if status == noErr, let encodedBuffer {
                self.handleEncodedSampleBuffer(encodedBuffer)
            } else if flags.contains(.frameDropped) {
                self.statisticsLock.withLock { self.encoderDrops += 1 }
            }
        }
        if status != noErr { statisticsLock.withLock { encoderDrops += 1 } }
    }

    public func stop() {
        encodeQueue.sync {
            latestImage = nil
            latestTimestamp = .invalid
            forceNextKeyframe = false
            if let session {
                VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: .invalid)
                VTCompressionSessionInvalidate(session)
                self.session = nil
            }
        }
    }

    private func handleEncodedSampleBuffer(_ sampleBuffer: CMSampleBuffer) {
        let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[CFString: Any]]
        let isKeyframe = !(attachments?.first?[kCMSampleAttachmentKey_NotSync] as? Bool ?? false)

        var annexB = Data()
        let startCode: [UInt8] = [0x00, 0x00, 0x00, 0x01]

        guard let description = CMSampleBufferGetFormatDescription(sampleBuffer) else { return }
        let parameterSet = codec == .hevc
            ? CMVideoFormatDescriptionGetHEVCParameterSetAtIndex
            : CMVideoFormatDescriptionGetH264ParameterSetAtIndex
        var parameterCount = 0
        var nalHeaderBytes: Int32 = 0
        guard parameterSet(description, 0, nil, nil, &parameterCount, &nalHeaderBytes) == noErr,
              [1, 2, 4].contains(nalHeaderBytes) else { return }

        if isKeyframe {
            for index in 0..<parameterCount {
                var pointer: UnsafePointer<UInt8>?
                var size = 0
                guard parameterSet(description, index, &pointer, &size, nil, nil) == noErr,
                      let pointer, size > 0 else { return }
                annexB.append(contentsOf: startCode)
                annexB.append(pointer, count: size)
            }
        }

        guard let buffer = CMSampleBufferGetDataBuffer(sampleBuffer) else { return }
        var totalLength = 0
        var pointer: UnsafeMutablePointer<Int8>?
        guard CMBlockBufferGetDataPointer(buffer, atOffset: 0, lengthAtOffsetOut: nil,
                                          totalLengthOut: &totalLength, dataPointerOut: &pointer) == noErr,
              let pointer else { return }

        let bytes = UnsafeRawBufferPointer(start: pointer, count: totalLength)
        let headerLength = Int(nalHeaderBytes)
        var offset = 0
        while offset + headerLength <= totalLength {
            let length = bytes[offset..<(offset + headerLength)].reduce(0) { ($0 << 8) | Int($1) }
            offset += headerLength
            guard length > 0, length <= totalLength - offset else { return }
            annexB.append(contentsOf: startCode)
            annexB.append(contentsOf: bytes[offset..<(offset + length)])
            offset += length
        }
        guard offset == totalLength, !annexB.isEmpty else { return }

        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        let ptsUs = UInt64(max(0, CMTimeGetSeconds(pts) * 1_000_000.0))
        onEncodedFrame(annexB, ptsUs, isKeyframe)
    }
}
