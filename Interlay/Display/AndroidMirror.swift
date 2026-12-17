import AppKit
import ImageIO
import SwiftUI

@MainActor @Observable
final class AndroidMirror {
    static let shared = AndroidMirror()

    private(set) var deviceID: String?
    private(set) var image: NSImage?
    private(set) var videoCodec: String?
    private(set) var videoSize: CGSize?
    enum InputState { case off, waiting, active, denied }
    private(set) var inputState: InputState = .off
    private var controlRequest: String?
    private var controlTimeout: Task<Void, Never>?
    let video = MirrorVideoRenderer()
    private(set) var status: LocalizedStringKey = "Approve screen sharing on Android."
    private(set) var stopping = false
    private var token: String?
    private var connection: DeviceConnection?
    private var androidStarted = false
    private var controlMode: MirrorProfile.RemoteControl = .manual
    private var shouldRequestControl = false
    private var timeout: Task<Void, Never>?

    var blocksExtension: Bool { token != nil }
    var supportsControl: Bool {
        controlMode != .viewOnly &&
            connection?.peerDeviceInfo?.incomingCapabilities.contains("kdeconnect.interlay.mirror.control") == true
    }
    var frameSize: CGSize? { videoSize ?? image?.size }

    func applyControlMode(_ mode: MirrorProfile.RemoteControl, for id: String) {
        guard blocksExtension, deviceID == id, controlMode != mode else { return }
        controlMode = mode
        shouldRequestControl = false
        if mode == .viewOnly { stopControl() }
    }

    private func requestInitialControlIfNeeded() {
        guard shouldRequestControl else { return }
        shouldRequestControl = false
        requestControl()
    }

    func requestControl() {
        guard supportsControl, !stopping, frameSize != nil, inputState != .active, inputState != .waiting else { return }
        let id = UUID().uuidString
        controlRequest = id
        inputState = .waiting
        send("control-start", fields: ["control": id])
        controlTimeout = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(62)) } catch { return }
            guard let self, self.controlRequest == id else { return }
            self.stopControl()
            self.inputState = .denied
        }
    }

    func stopControl() {
        if let controlRequest { send("control-stop", fields: ["control": controlRequest]) }
        clearControl()
    }

    func sendInput(_ kind: String, fields: [String: Any] = [:]) {
        guard inputState == .active, !stopping, let controlRequest else { return }
        var body = fields
        body["kind"] = kind
        body["control"] = controlRequest
        send("control-input", fields: body)
    }

    func sendText(_ text: String) {
        guard !text.isEmpty, text.utf16.count <= 1024 else { return }
        sendInput("text", fields: ["text": text])
    }

    func sendGesture(_ points: [CGPoint], duration: Int) {
        let encoded = points.map { "\($0.x),\($0.y)" }.joined(separator: ";")
        sendInput("gesture", fields: ["points": encoded, "duration": duration])
    }

    func disconnected(_ connection: DeviceConnection) {
        guard self.connection === connection else { return }
        stop()
    }

    private func clearControl() {
        controlTimeout?.cancel()
        controlTimeout = nil
        controlRequest = nil
        inputState = .off
    }

    static func supports(_ id: String) -> Bool {
        guard let connection = InterlayService.shared.connection(for: id), connection.pairState == .paired,
              !connection.isViaBluetooth, !connection.isDisconnected else { return false }
        return connection.peerDeviceInfo?.incomingCapabilities.contains(AndroidMirrorPlugin.packetType) == true
    }

    func start(_ id: String, codec: MirrorProfile.Codec? = nil) -> Bool {
        guard !blocksExtension, !VirtualDisplayManager.shared.isActive, Self.supports(id),
              let connection = InterlayService.shared.connection(for: id) else { return false }
        let profile = MirrorProfile.load(for: id)
        self.connection = connection
        deviceID = id
        controlMode = profile.remoteControl
        shouldRequestControl = controlMode == .automatic
        token = UUID().uuidString
        androidStarted = false
        status = "Open the Interlay screen-sharing request on Android and approve it."
        send("start", fields: [
            "codec": (codec ?? profile.codec).rawValue,
            "maxPixels": profile.maxPixels,
            "fps": profile.frameRate
        ])
        scheduleTimeout(seconds: 65)
        return true
    }

    func stop() {
        guard blocksExtension, !stopping else { return }
        stopControl()
        stopping = true
        clearFrame()
        status = "Stopping screen sharing…"
        send("stop")
        // Before the first reply, allow the remote approval and capture leases to expire.
        scheduleTimeout(seconds: androidStarted ? 20 : 75)
    }

    func receive(_ packet: NetworkPacket, from connection: DeviceConnection) {
        guard self.connection === connection, let token, packet.string(for: "token") == token else { return }
        switch packet.string(for: "action") {
        case "frame":
            guard !stopping, let encoded = packet.string(for: "jpeg"), encoded.utf8.count <= 350_000,
                  let frame = Self.decodeFrame(encoded) else { return }
            image = frame
            acknowledgeFrame()
            requestInitialControlIfNeeded()
        case "video":
            guard !stopping, let codec = packet.string(for: "codec"),
                  let encoded = packet.string(for: "video"), encoded.utf8.count <= 700_000,
                  let bytes = Data(base64Encoded: encoded) else { return }
            acknowledgeFrame()
            let configuration = packet.string(for: "config").flatMap { encoded in
                encoded.utf8.count <= 32_000 ? Data(base64Encoded: encoded) : nil
            }
            if video.enqueue(bytes, codec: codec, configuration: configuration) {
                if videoSize != video.size { videoSize = video.size }
                if videoCodec != codec {
                    InterlayLog("AndroidMirror: displaying \(codec)")
                    videoCodec = codec
                }
                requestInitialControlIfNeeded()
            } else {
                send("resync")
            }
        case "control-approved":
            guard !stopping, inputState == .waiting, let controlRequest,
                  packet.string(for: "control") == controlRequest else { return }
            controlTimeout?.cancel()
            controlTimeout = nil
            inputState = .active
        case "control-denied", "control-ended":
            guard let controlRequest, packet.string(for: "control") == controlRequest else { return }
            clearControl()
            if packet.string(for: "action") == "control-denied" { inputState = .denied }
        case "ping":
            guard !stopping else { return }
            acknowledgeFrame()
        case "stopped":
            status = "Android screen sharing ended."
            finish()
        case "denied":
            status = "Screen sharing was declined on Android."
            finish()
        case "failed":
            status = "Android could not start screen sharing."
            finish()
        default:
            break
        }
    }

    private static func decodeFrame(_ encoded: String) -> NSImage? {
        guard let data = Data(base64Encoded: encoded),
              let source = CGImageSourceCreateWithData(data as CFData, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int, (1...1920).contains(width),
              let height = properties[kCGImagePropertyPixelHeight] as? Int, (1...1920).contains(height),
              let frame = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return nil }
        return NSImage(cgImage: frame, size: NSSize(width: width, height: height))
    }

    private func acknowledgeFrame() {
        androidStarted = true
        scheduleTimeout(seconds: 18)
        send("ack")
    }

    private func send(_ action: String, fields: [String: Any] = [:]) {
        guard let token else { return }
        var body = fields
        body["action"] = action
        body["token"] = token
        connection?.send(packet: NetworkPacket(type: AndroidMirrorPlugin.packetType, body: body))
    }

    private func scheduleTimeout(seconds: UInt64) {
        timeout?.cancel()
        timeout = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(seconds)) } catch { return }
            guard let self else { return }
            if self.stopping {
                self.status = "Android screen sharing ended."
                self.finish()
            } else {
                self.stop()
            }
        }
    }

    private func clearFrame() {
        image = nil
        videoCodec = nil
        videoSize = nil
        video.reset()
    }

    private func finish() {
        timeout?.cancel()
        timeout = nil
        clearControl()
        clearFrame()
        token = nil
        shouldRequestControl = false
        connection = nil
        stopping = false
    }
}

struct AndroidMirrorWindow: View {
    let deviceID: String
    @State private var mirror = AndroidMirror.shared
    @State private var showingText = false
    @State private var text = ""
    @State private var focusRequest = 0
    @FocusState private var textFocused: Bool

    var body: some View {
        ZStack {
            Color.black
            if mirror.deviceID == deviceID, let codec = mirror.videoCodec {
                MirrorVideoView(renderer: mirror.video)
                    .accessibilityLabel("Mirrored Android screen")
                    .overlay(alignment: .topTrailing) {
                        Text(codec == "hevc" ? "HEVC" : "H.264")
                            .font(.caption).padding(6).foregroundStyle(.white)
                            .background(.black.opacity(0.65), in: .rect(cornerRadius: 5))
                            .padding(8)
                    }
            } else if mirror.deviceID == deviceID, let frame = mirror.image {
                Image(nsImage: frame).resizable().scaledToFit()
                    .accessibilityLabel("Mirrored Android screen")
            } else {
                Text(mirror.status).foregroundStyle(.white).multilineTextAlignment(.center).padding()
            }
        }
        .overlay {
            if mirror.deviceID == deviceID, mirror.inputState == .active, let size = mirror.frameSize,
               size.width > 0, size.height > 0 {
                GeometryReader { geometry in
                    let scale = min(geometry.size.width / size.width, geometry.size.height / size.height)
                    MirrorInputView(mirror: mirror, focusRequest: focusRequest)
                        .frame(width: size.width * scale, height: size.height * scale)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
        }
        .frame(minWidth: 280, minHeight: 220)
        .toolbar {
            if mirror.deviceID == deviceID, mirror.frameSize != nil, mirror.supportsControl {
                ToolbarItemGroup {
                    if mirror.inputState == .active {
                        Button("Back", systemImage: "chevron.left") { mirror.sendInput("navigation", fields: ["key": "back"]) }
                        Button("Home", systemImage: "house") { mirror.sendInput("navigation", fields: ["key": "home"]) }
                        Button("Recents", systemImage: "rectangle.on.rectangle") {
                            mirror.sendInput("navigation", fields: ["key": "recents"])
                        }
                        Button("Send Text", systemImage: "keyboard") {
                            text = ""
                            showingText = true
                        }
                        .popover(isPresented: $showingText) {
                            VStack(alignment: .leading, spacing: 10) {
                                Text("Focus a text field on Android first.")
                                    .font(.caption).foregroundStyle(.secondary)
                                TextField("Text to send", text: $text)
                                    .focused($textFocused)
                                    .onSubmit(sendText)
                                HStack {
                                    Spacer()
                                    Button("Send", action: sendText)
                                        .disabled(text.isEmpty || text.utf16.count > 1024)
                                }
                            }
                            .padding(16).frame(width: 300)
                            .task { textFocused = true }
                        }
                        Button("Stop Control") { mirror.stopControl() }
                    } else if mirror.inputState == .waiting {
                        Text("Approve control on Android")
                        Button("Cancel") { mirror.stopControl() }
                    } else {
                        Button(mirror.inputState == .denied ? "Retry Control" : "Control Android") { mirror.requestControl() }
                    }
                }
            }
        }
        .onChange(of: showingText) { _, showing in
            if !showing { focusRequest += 1 }
        }
        .onDisappear {
            if mirror.deviceID == deviceID { mirror.stop() }
        }
    }

    private func sendText() {
        guard !text.isEmpty, text.utf16.count <= 1024 else { return }
        mirror.sendText(text)
        showingText = false
    }
}
