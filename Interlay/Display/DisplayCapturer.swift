//
//  DisplayCapturer.swift
//  Interlay
//
//  Captures frames from a specific CGDirectDisplayID using ScreenCaptureKit.
//

import CoreMedia
import CoreVideo
import Foundation
@preconcurrency import ScreenCaptureKit

public final class DisplayCapturer: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    private var stream: SCStream?
    private struct CaptureSettings {
        var width: Int
        var height: Int
        let fps: Double
        var audio: Bool

        var configuration: SCStreamConfiguration {
            let config = SCStreamConfiguration()
            config.width = width
            config.height = height
            config.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(max(1, Int32(fps))))
            config.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
            config.showsCursor = true
            config.queueDepth = 3
            config.capturesAudio = audio
            config.sampleRate = 48_000
            config.channelCount = 2
            config.excludesCurrentProcessAudio = true
            return config
        }
    }
    private var captureSettings: CaptureSettings?
    private let captureQueue = DispatchQueue(label: "com.adrianfeeger.interlay.display.capture", qos: .userInteractive)
    private let audioQueue = DispatchQueue(label: "com.adrianfeeger.interlay.display.audio", qos: .userInteractive)
    private let onFrame: @Sendable (CMSampleBuffer) -> Void
    private let onAudio: (@Sendable (Data) -> Void)?
    private let onError: @Sendable (Error) -> Void

    public init(
        onFrame: @escaping @Sendable (CMSampleBuffer) -> Void,
        onAudio: (@Sendable (Data) -> Void)? = nil,
        onError: @escaping @Sendable (Error) -> Void
    ) {
        self.onFrame = onFrame
        self.onAudio = onAudio
        self.onError = onError
        super.init()
    }

    public func start(displayID: CGDirectDisplayID, width: Int, height: Int, fps: Double, captureAudio: Bool = false) async throws {
        var target: SCDisplay?
        for attempt in 0..<10 {
            if attempt > 0 { try await Task.sleep(for: .milliseconds(250)) }
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
            target = content.displays.first { $0.displayID == displayID }
            if target != nil { break }
        }
        guard let targetDisplay = target else {
            throw NSError(
                domain: "Interlay.DisplayCapturer",
                code: -1,
                userInfo: [NSLocalizedDescriptionKey: "Virtual display \(displayID) not found in SCShareableContent"]
            )
        }

        let filter = SCContentFilter(display: targetDisplay, excludingWindows: [])
        let settings = CaptureSettings(width: width, height: height, fps: fps, audio: captureAudio)
        let stream = SCStream(filter: filter, configuration: settings.configuration, delegate: self)
        try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: captureQueue)
        try stream.addStreamOutput(self, type: .audio, sampleHandlerQueue: audioQueue)
        try await stream.startCapture()
        self.stream = stream
        self.captureSettings = settings
        InterlayLog("DisplayCapturer: started ScreenCaptureKit stream for displayID=\(displayID)")
    }

    public func updateVideoSize(width: Int, height: Int) async throws {
        guard let stream, var settings = captureSettings else { throw CocoaError(.featureUnsupported) }
        settings.width = width
        settings.height = height
        try await stream.updateConfiguration(settings.configuration)
        captureSettings = settings
    }

    public func setAudioEnabled(_ enabled: Bool) async throws {
        guard let stream, var settings = captureSettings else { throw CocoaError(.featureUnsupported) }
        settings.audio = enabled
        try await stream.updateConfiguration(settings.configuration)
        captureSettings = settings
    }

    public func stop() async {
        guard let stream else { return }
        self.stream = nil
        self.captureSettings = nil
        do {
            try await stream.stopCapture()
        } catch {
            InterlayLog("DisplayCapturer: stopCapture error: \(error.localizedDescription)")
        }
    }

    // MARK: - SCStreamOutput

    public func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard sampleBuffer.isValid else { return }
        switch type {
        case .screen:
            onFrame(sampleBuffer)
        case .audio:
            guard let onAudio, let pcm = Self.extractPCM16(from: sampleBuffer) else { return }
            onAudio(pcm)
        default:
            break
        }
    }

    private static func extractPCM16(from sampleBuffer: CMSampleBuffer) -> Data? {
        guard let formatDesc = CMSampleBufferGetFormatDescription(sampleBuffer),
              let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(formatDesc)?.pointee else {
            return nil
        }
        let frameCount = CMSampleBufferGetNumSamples(sampleBuffer)
        guard frameCount > 0 else { return nil }

        var blockBuffer: CMBlockBuffer?
        let bufferListSize = MemoryLayout<AudioBufferList>.size + MemoryLayout<AudioBuffer>.size
        let rawList = UnsafeMutableRawPointer.allocate(byteCount: bufferListSize, alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { rawList.deallocate() }
        let audioBufferList = rawList.bindMemory(to: AudioBufferList.self, capacity: 1)

        let status = CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            sampleBuffer,
            bufferListSizeNeededOut: nil,
            bufferListOut: audioBufferList,
            bufferListSize: bufferListSize,
            blockBufferAllocator: kCFAllocatorDefault,
            blockBufferMemoryAllocator: kCFAllocatorDefault,
            flags: kCMSampleBufferFlag_AudioBufferList_Assure16ByteAlignment,
            blockBufferOut: &blockBuffer
        )
        guard status == noErr else { return nil }

        let buffers = UnsafeMutableAudioBufferListPointer(audioBufferList)
        let isFloat = (asbd.mFormatFlags & kAudioFormatFlagIsFloat) != 0
        let isNonInterleaved = (asbd.mFormatFlags & kAudioFormatFlagIsNonInterleaved) != 0

        var pcm = Data(count: frameCount * 2 * MemoryLayout<Int16>.size)
        pcm.withUnsafeMutableBytes { outRaw in
            let out = outRaw.bindMemory(to: Int16.self)
            if isFloat && isNonInterleaved && buffers.count >= 2,
               let left = buffers[0].mData?.assumingMemoryBound(to: Float.self),
               let right = buffers[1].mData?.assumingMemoryBound(to: Float.self) {
                for i in 0..<frameCount {
                    out[i * 2] = Int16((max(-1.0, min(1.0, left[i])) * 32767.0).rounded())
                    out[i * 2 + 1] = Int16((max(-1.0, min(1.0, right[i])) * 32767.0).rounded())
                }
            } else if isFloat && !isNonInterleaved && buffers.count >= 1,
                      let samples = buffers[0].mData?.assumingMemoryBound(to: Float.self) {
                let channels = Int(asbd.mChannelsPerFrame)
                for i in 0..<frameCount {
                    let l = samples[i * channels]
                    let r = channels > 1 ? samples[i * channels + 1] : l
                    out[i * 2] = Int16((max(-1.0, min(1.0, l)) * 32767.0).rounded())
                    out[i * 2 + 1] = Int16((max(-1.0, min(1.0, r)) * 32767.0).rounded())
                }
            }
        }
        return pcm
    }

    // MARK: - SCStreamDelegate

    public func stream(_ stream: SCStream, didStopWithError error: Error) {
        InterlayLog("DisplayCapturer: stream stopped with error: \(error.localizedDescription)")
        onError(error)
    }
}
