import AppKit
@preconcurrency import AVFoundation
import CoreImage
import ImageIO
import Observation

// One credit per round trip. Late replies cannot advance a replacement session.
struct PreviewExchange {
    enum Source: String { case mac, android }
    let source: Source
    let token = UUID().uuidString.lowercased()
    private(set) var sequence = 0
    private(set) var canSend = false
    private(set) var approved = false

    mutating func accept(token: String, action: String, sequence: Int) -> Bool {
        guard self.token == token, !canSend, sequence == self.sequence else { return false }
        if !approved {
            guard action == "ready", sequence == 0 else { return false }
            approved = true
        } else {
            guard action == (source == .mac ? "ack" : "frame") else { return false }
        }
        canSend = true
        return true
    }

    mutating func takeCredit() -> Int? {
        guard canSend else { return nil }
        canSend = false
        sequence += 1
        return sequence
    }

    static func image(_ data: Data) -> NSImage? {
        guard data.count <= 196608, let src = CGImageSourceCreateWithData(data as CFData, nil),
              CGImageSourceGetType(src) as String? == "public.jpeg",
              let properties = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int, (1...640).contains(width),
              let height = properties[kCGImagePropertyPixelHeight] as? Int, (1...640).contains(height),
              let image = CGImageSourceCreateImageAtIndex(src, 0, nil) else { return nil }
        return NSImage(cgImage: image, size: .zero)
    }
}

// All AVCaptureSession operations and frame callbacks run on this serial queue.
private nonisolated final class MacPreviewCapture: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate, @unchecked Sendable {
    private let queue = DispatchQueue(label: "Interlay.camera")
    private let session = AVCaptureSession()
    private let context = CIContext()
    private var deliver: (@Sendable (Data?) -> Void)?
    private var stopped = false

    func next(_ callback: @escaping @Sendable (Data?) -> Void) {
        queue.async { [self] in
            guard !stopped else { return }
            if session.inputs.isEmpty {
                guard let camera = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .unspecified),
                      let input = try? AVCaptureDeviceInput(device: camera), session.canAddInput(input)
                else { callback(nil); return }
                session.addInput(input)
                if session.canSetSessionPreset(.vga640x480) { session.sessionPreset = .vga640x480 }
                let output = AVCaptureVideoDataOutput()
                output.alwaysDiscardsLateVideoFrames = true
                output.setSampleBufferDelegate(self, queue: queue)
                guard session.canAddOutput(output) else { callback(nil); return }
                session.addOutput(output)
                session.startRunning()
            }
            guard session.isRunning else { callback(nil); return }
            deliver = callback
        }
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard let callback = deliver, let buffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        deliver = nil
        let image = CIImage(cvPixelBuffer: buffer)
        let scale = min(1, 640 / max(image.extent.width, image.extent.height))
        let resized = image.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        callback(context.jpegRepresentation(of: resized, colorSpace: CGColorSpaceCreateDeviceRGB(),
                    options: [CIImageRepresentationOption(rawValue: kCGImageDestinationLossyCompressionQuality as String): 0.65]))
    }

    func stop() {
        queue.async { [self] in
            stopped = true
            deliver = nil
            if session.isRunning { session.stopRunning() }
        }
    }
}

@MainActor @Observable
final class CameraPreview {
    static let shared = CameraPreview()
    private(set) var owner: String?
    private(set) var image: NSImage?
    private(set) var failedFor: String?
    private(set) var exchange: PreviewExchange?
    private var connection: DeviceConnection?
    private var capture: MacPreviewCapture?
    private var timer: Task<Void, Never>?
    private var deadline = ContinuousClock.now

    private func valid(_ connection: DeviceConnection, id: String) -> Bool {
        connection.pairState == .paired && !connection.isDisconnected && !connection.isViaBluetooth &&
        connection.peerDeviceInfo?.deviceId == id && InterlayService.shared.connection(for: id) === connection
    }

    func start(_ source: PreviewExchange.Source, id: String) {
        guard owner == nil else { return }
        failedFor = nil
        guard let peer = InterlayService.shared.connection(for: id), valid(peer, id: id),
              peer.peerDeviceInfo?.incomingCapabilities.contains(CameraPreviewPlugin.type) == true else {
            failedFor = id
            return
        }
        owner = id
        connection = peer
        let request = PreviewExchange(source: source)
        exchange = request
        timer = Task { @MainActor in
            if source == .mac {
                let allowed = await AVCaptureDevice.requestAccess(for: .video)
                guard !Task.isCancelled else { return }
                guard allowed, valid(peer, id: id) else { stop(failed: true); return }
            }
            send("offer", fields: ["source": source.rawValue])
            deadline = .now + .seconds(45)
            while !Task.isCancelled {
                guard valid(peer, id: id), ContinuousClock.now < deadline else { stop(failed: true); return }
                if let seq = exchange?.takeCredit() {
                    if source == .android {
                        send("pull", fields: ["seq": seq])
                    } else {
                        if capture == nil { capture = MacPreviewCapture() }
                        capture?.next { data in
                            Task { @MainActor in
                                guard self.exchange?.token == request.token, self.valid(peer, id: id) else { return }
                                guard let data, let frame = PreviewExchange.image(data) else { self.stop(failed: true); return }
                                self.image = frame
                                self.send("frame", fields: ["seq": seq, "jpeg": data.base64EncodedString()])
                            }
                        }
                    }
                }
                try? await Task.sleep(for: .milliseconds(200))
            }
        }
    }

    private func send(_ action: String, fields: [String: Any] = [:]) {
        guard let connection, let exchange, let owner, valid(connection, id: owner) else { return }
        var body = fields
        body["action"] = action
        body["token"] = exchange.token
        connection.send(packet: NetworkPacket(type: CameraPreviewPlugin.type, body: body))
    }

    func receive(_ packet: NetworkPacket, from peer: DeviceConnection) {
        guard connection === peer, let owner, valid(peer, id: owner),
              let token = packet.string(for: "token"), token == exchange?.token,
              let action = packet.string(for: "action") else { return }
        if action == "stop" { stop(notify: false); return }
        guard exchange?.accept(token: token, action: action, sequence: packet.int(for: "seq")) == true else { return }
        deadline = .now + .seconds(10)
        if action == "frame" {
            guard let jpeg = packet.string(for: "jpeg"), jpeg.utf8.count <= 262144,
                  let data = Data(base64Encoded: jpeg), let frame = PreviewExchange.image(data) else {
                stop(failed: true)
                return
            }
            image = frame
        }
    }

    func disconnected(_ peer: DeviceConnection) {
        if connection === peer { stop(notify: false) }
    }

    func stop(failed: Bool = false, notify: Bool = true) {
        if notify { send("stop") }
        if failed { failedFor = owner }
        timer?.cancel()
        timer = nil
        capture?.stop()
        capture = nil
        exchange = nil
        image = nil
        connection = nil
        owner = nil
    }
}

final class CameraPreviewPlugin: InterlayPlugin, @unchecked Sendable {
    static let type = "interlay.camera.preview"
    let supportedPacketTypes = [type]
    func onConnected(connection: DeviceConnection) {}
    func onDisconnected(connection: DeviceConnection) {
        Task { @MainActor in CameraPreview.shared.disconnected(connection) }
    }
    func handlePacket(connection: DeviceConnection, packet: NetworkPacket) {
        guard connection.pairState == .paired, !connection.isViaBluetooth else { return }
        Task { @MainActor in CameraPreview.shared.receive(packet, from: connection) }
    }
}
