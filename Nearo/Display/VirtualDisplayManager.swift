import AppKit
import ApplicationServices
import CoreAudio
import CoreGraphics
import CoreMedia
import Foundation
import Observation
import Security

@MainActor
@Observable
public final class VirtualDisplayManager {
    public static let shared = VirtualDisplayManager()

    enum Phase: Equatable {
        case idle, starting, waiting, streaming, resizing, reconnecting, stopping, failed
    }

    enum Target: Hashable {
        case usb(serial: String, name: String)
        case paired(id: String, name: String)

        var profileKey: String {
            switch self {
            case .usb(let serial, _): "display.profile.usb.\(serial)"
            case .paired(let id, _): "display.profile.paired.\(id)"
            }
        }

        var name: String {
            switch self {
            case .usb(_, let name), .paired(_, let name): name
            }
        }

        var transport: String {
            switch self {
            case .usb: "USB"
            case .paired: "Wi-Fi"
            }
        }
    }

    private(set) var phase: Phase = .idle
    private(set) var target: Target?
    private(set) var lastError: String?
    private(set) var usbDevices: [Target] = []
    private(set) var usbStatus = "Checking USB devices…"
    private(set) var config = VirtualDisplayConfig()
    private(set) var receiverSupportsResize = false
    private(set) var pendingResolution: Int?
    private(set) var profileDevice: Target?
    private var loadingProfile = false
    var videoCodec: DisplayVideoCodec = .h264 { didSet { saveProfile() } }
    var automaticBitrate = true {
        didSet { bitratePreferenceChanged() }
    }
    var manualBitrateMbps = 24 {
        didSet { bitratePreferenceChanged() }
    }

    private(set) var streamStatistics: DisplayStreamStatistics?
    private(set) var encoderDrops = 0
    private(set) var adaptiveBitrateMbps: Int?
    var bitrateMbps: Int { adaptiveBitrateMbps ?? bitrate(for: config) }

    private func bitrate(for configuration: VirtualDisplayConfig) -> Int {
        guard automaticBitrate else { return manualBitrateMbps }
        let relativePixels = Double(configuration.width * configuration.height) / (1920 * 1080)
        return max(8, Int((6 * relativePixels).rounded()) * 2)
    }
    var touchEnabled = false { didSet { saveProfile() } }
    private(set) var forwardAudio = false
    private(set) var updatingAudio = false
    private var mutedOutput: (deviceID: AudioObjectID, originalMute: UInt32)?

    func setAudioForwarding(_ enabled: Bool) {
        guard forwardAudio != enabled, !updatingAudio else { return }
        guard isActive else {
            forwardAudio = enabled
            saveProfile()
            return
        }
        guard phase == .streaming, let capturer, let token else { return }
        updatingAudio = true
        audioUpdateTask = Task {
            defer {
                updatingAudio = false
                audioUpdateTask = nil
            }
            do {
                try await capturer.setAudioEnabled(enabled)
                guard self.token == token else { return }
                forwardAudio = enabled
                saveProfile()
                updateMacAudioMute()
            } catch {
                guard self.token == token else { return }
                try? await capturer.setAudioEnabled(forwardAudio)
                lastError = "Could not update audio forwarding. \(error.localizedDescription)"
            }
        }
    }

    func setHiDPI(_ enabled: Bool) {
        guard !isActive else { return }
        config.hiDPI = enabled
        saveProfile()
    }

    var isActive: Bool {
        switch phase {
        case .starting, .waiting, .streaming, .resizing, .reconnecting, .stopping: true
        case .idle, .failed: false
        }
    }

    var status: String {
        switch phase {
        case .idle: "Display off"
        case .starting: "Starting display…"
        case .waiting: "Waiting for Android"
        case .streaming: "Display connected"
        case .resizing: "Changing resolution…"
        case .reconnecting: "Waiting to reconnect…"
        case .stopping: "Stopping display…"
        case .failed: "Display unavailable"
        }
    }

    private var display: VirtualDisplay?
    private var capturer: DisplayCapturer?
    private var encoder: VideoEncoder?
    private var server: DisplayStreamServer?
    private var stopTask: Task<Void, Never>?
    private var startTask: Task<Void, Never>?
    private var resizeTask: Task<Void, Never>?
    private var audioUpdateTask: Task<Void, Never>?
    private var statisticsTask: Task<Void, Never>?
    private var bitrateRecovery = DisplayBitrateRecovery()
    private var timeoutTask: Task<Void, Never>?
    private var token: String?
    private var usbMapping: (serial: String, port: Int)?
    private var captureReady = false
    private var receiverConnected = false
    private var lastTouchPoint: CGPoint?

    private init() {}

    private static func pairedConnection(_ id: String) -> DeviceConnection? {
        guard let connection = NearoService.shared.connection(for: id),
              connection.pairState == .paired, !connection.isViaBluetooth,
              connection.peerDeviceInfo?.incomingCapabilities.contains(VirtualDisplayPlugin.packetType) == true
        else { return nil }
        return connection
    }

    func supportsDisplay(_ id: String) -> Bool {
        Self.pairedConnection(id) != nil
    }

    func preferredTarget(for pairedTarget: Target) -> Target {
        guard case .paired(let id, _) = pairedTarget,
              let serial = UserDefaults.standard.string(forKey: "display.usbReceiver.\(id)"),
              let usbTarget = usbDevices.first(where: { device in
                  if case .usb(let candidate, _) = device { return serial == candidate }
                  return false
              }) else { return pairedTarget }
        return usbTarget
    }

    func rememberUSB(_ usbTarget: Target, for pairedTarget: Target) {
        guard case .usb(let serial, _) = usbTarget, case .paired(let id, _) = pairedTarget else { return }
        UserDefaults.standard.set(serial, forKey: "display.usbReceiver.\(id)")
    }

    func selectProfile(for device: Target) {
        guard !isActive, profileDevice?.profileKey != device.profileKey else { return }
        let profile = DisplayProfile.load(device.profileKey) ?? DisplayProfile()
        profileDevice = device
        loadingProfile = true
        defer { loadingProfile = false }
        config.width = profile.width
        config.height = profile.height
        config.hiDPI = profile.hiDPI
        videoCodec = profile.codec
        automaticBitrate = profile.automaticBitrate
        manualBitrateMbps = profile.manualBitrateMbps
        forwardAudio = profile.forwardAudio
        touchEnabled = profile.touchEnabled
    }

    private func saveProfile() {
        guard !loadingProfile, let device = profileDevice else { return }
        DisplayProfile(width: config.width, height: config.height, hiDPI: config.hiDPI, codec: videoCodec,
                       automaticBitrate: automaticBitrate, manualBitrateMbps: manualBitrateMbps,
                       forwardAudio: forwardAudio, touchEnabled: touchEnabled).save(device.profileKey)
    }

    private func bitratePreferenceChanged() {
        guard !loadingProfile else { return }
        saveProfile()
        resetBitrateRecovery()
        if isActive { encoder?.updateBitrate(bitrateMbps) }
    }

    private func resetBitrateRecovery() {
        bitrateRecovery = DisplayBitrateRecovery()
        adaptiveBitrateMbps = nil
    }

    private func startStatisticsSampling() {
        statisticsTask?.cancel()
        statisticsTask = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
                self?.sampleStream()
            }
        }
    }

    private func sampleStream() {
        let statistics = server?.sampleStatistics()
        encoderDrops = encoder?.takeDroppedFrames() ?? 0
        streamStatistics = statistics
        guard let statistics, phase == .streaming, case .paired = target, automaticBitrate else { return }
        let ceiling = bitrate(for: config)
        let targetBitrate = bitrateRecovery.nextTarget(current: bitrateMbps, ceiling: ceiling, statistics: statistics)
        if targetBitrate != bitrateMbps {
            adaptiveBitrateMbps = targetBitrate == ceiling ? nil : targetBitrate
            encoder?.updateBitrate(targetBitrate)
        }
    }

    func start(to target: Target, profile: Target? = nil) {
        guard !isActive, !AndroidMirror.shared.blocksExtension else { return }
        selectProfile(for: profile ?? target)
        resetBitrateRecovery()
        self.target = target
        lastError = nil
        var bytes = [UInt8](repeating: 0, count: 32)
        guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else {
            lastError = "Could not create a secure display session."
            phase = .failed
            return
        }
        let token = Data(bytes).map { String(format: "%02x", $0) }.joined()
        self.token = token
        phase = .starting
        startTask = Task { await run(target: target, token: token, config: config) }
    }

    private func run(target: Target, token: String, config: VirtualDisplayConfig) async {
        do {
            guard let display = VirtualDisplay(config: config) else {
                throw DisplayError("macOS could not create the \(config.width) × \(config.height) virtual monitor. Choose a lower resolution and try again.")
            }
            self.display = display
            guard try await display.activateConfiguredMode() else {
                throw DisplayError("macOS could not activate \(config.width) × \(config.height). Choose a lower resolution and try again.")
            }
            try Task.checkCancellation()
            let displayID = display.displayID
            let encoder = try makeEncoder(config: config, token: token)
            self.encoder = encoder

            let owner = self
            let server = DisplayStreamServer(token: token, width: config.width, height: config.height, codec: videoCodec,
                onIncompatibleReceiver: { [weak owner] in
                    Task { @MainActor [weak owner] in
                        guard owner?.token == token else { return }
                        owner?.stop(error: "This Android receiver does not support Interlay HEVC. Update it or choose H.264.")
                    }
                },
                onKeyframeNeeded: { [sink = frameSink] in sink.requestKeyframe() },
                onConnectionChanged: { [weak owner] connected, supportsResize in
                    Task { @MainActor [weak owner] in
                        owner?.connectionChanged(connected, supportsResize: supportsResize, token: token)
                    }
                },
                onReceiverStopped: { [weak owner] in
                    Task { @MainActor [weak owner] in
                        guard owner?.token == token else { return }
                        owner?.stop()
                    }
                },
                onTouchEvent: { [weak owner] event in
                    Task { @MainActor [weak owner] in
                        guard let owner, owner.token == token, owner.phase == .streaming else { return }
                        owner.injectTouch(event, displayID: displayID)
                    }
                },
                onError: { [weak owner] error in
                    Task { @MainActor [weak owner] in
                        guard owner?.token == token else { return }
                        owner?.stop(error: error.localizedDescription)
                    }
                })
            self.server = server
            frameSink.set(server, encoder: encoder, token: token)
            try server.start(usbOnly: target.transport == "USB")

            let capturer = makeCapturer(token: token)
            self.capturer = capturer
            do {
                try await capturer.start(displayID: displayID, width: config.width, height: config.height, fps: config.refreshRate, captureAudio: forwardAudio)
            } catch {
                if !Task.isCancelled, !CGPreflightScreenCaptureAccess() {
                    CGRequestScreenCaptureAccess()
                    throw DisplayError("Allow Interlay in System Settings → Privacy & Security → Screen & System Audio Recording, then try again.")
                }
                throw error
            }
            try Task.checkCancellation()

            switch target {
            case .usb(let serial, _):
                guard let adb = Self.adbPath else { throw DisplayError("Install Android platform-tools to use USB.") }
                let output = try await Self.adb(adb, ["-s", serial, "reverse", "tcp:0", "tcp:\(DisplayStreamServer.defaultPort)"])
                guard let port = Int(output), (1...65535).contains(port) else {
                    throw DisplayError("ADB did not allocate a USB display port.")
                }
                usbMapping = (serial, port)
                try Task.checkCancellation()
                let fingerprint = DeviceIdentity.shared.certificateFingerprint
                let launch = try await Self.adb(adb, ["-s", serial, "shell", "am", "start",
                    "-n", "com.anwar.nearo.display/.MainActivity", "--es", "host", "127.0.0.1",
                    "--ei", "port", "\(port)", "--es", "fingerprint", fingerprint, "--es", "token", token])
                if launch.contains("Error") { throw DisplayError("Install the Interlay Display receiver on \(target.name).") }
            case .paired(let id, _):
                guard let connection = Self.pairedConnection(id),
                      let address = Self.localIPv4Address(for: connection.host) else {
                    throw DisplayError("Connect this Android device to Interlay on the local network.")
                }
                sendOffer(connection, address: address, token: token)
            }
            try Task.checkCancellation()
            captureReady = true
            startTask = nil
            setWaitingState(reconnect: false)
            startStatisticsSampling()
        } catch {
            startTask = nil
            if phase != .stopping { stop(error: error.localizedDescription) }
        }
    }

    func selectResolution(width: Int, height: Int) {
        guard config.width != width || config.height != height else { return }
        var selected = config
        selected.width = width
        selected.height = height
        guard isActive else {
            config = selected
            saveProfile()
            return
        }
        guard phase == .streaming, receiverSupportsResize, !updatingAudio, let token, let display, let server else { return }

        releaseDrag()
        lastError = nil
        phase = .resizing
        pendingResolution = width * 10_000 + height
        let previous = config
        resizeTask = Task {
            do {
                try await resumeCapture(display: display, server: server, config: selected, token: token)
            } catch {
                if !Task.isCancelled {
                    do {
                        try await resumeCapture(display: display, server: server, config: previous, token: token)
                        lastError = "Could not switch to \(width) × \(height). The previous resolution was restored."
                    } catch {
                        resizeTask = nil
                        stop(error: error.localizedDescription)
                        return
                    }
                }
            }
            resizeTask = nil
            pendingResolution = nil
            guard self.token == token, phase == .resizing else { return }
            setWaitingState(reconnect: !receiverConnected)
        }
    }

    private func resumeCapture(display: VirtualDisplay, server: DisplayStreamServer,
                               config: VirtualDisplayConfig, token: String) async throws {
        guard let capturer else { throw CocoaError(.featureUnsupported) }
        frameSink.set(server, encoder: nil, token: token)
        encoder?.stop()
        encoder = nil
        try Task.checkCancellation()
        guard try await display.activateMode(config) else {
            throw DisplayError("macOS could not activate \(config.width) × \(config.height).")
        }
        try Task.checkCancellation()
        let nextEncoder = try makeEncoder(config: config, token: token)
        encoder = nextEncoder
        // Keep the same ScreenCaptureKit stream, preserving its audio output.
        try await capturer.updateVideoSize(width: config.width, height: config.height)
        try Task.checkCancellation()
        server.updateResolution(width: config.width, height: config.height)
        self.config = config
        resetBitrateRecovery()
        saveProfile()
        frameSink.set(server, encoder: nextEncoder, token: token)
        nextEncoder.requestKeyframe()
    }

    private func makeEncoder(config: VirtualDisplayConfig, token: String) throws -> VideoEncoder {
        let encoder = VideoEncoder(codec: videoCodec) { [sink = frameSink] frame, timestamp, keyframe in
            sink.send(frame, timestamp, keyframe, token: token)
        }
        try encoder.start(width: config.width, height: config.height, fps: config.refreshRate,
                          bitrateMbps: bitrate(for: config))
        return encoder
    }

    private func makeCapturer(token: String) -> DisplayCapturer {
        DisplayCapturer(onFrame: { [sink = frameSink] in sink.encode($0, token: token) },
                        onAudio: { [sink = frameSink] pcm in sink.sendAudio(pcm, token: token) },
                        onError: { [weak self] error in
            Task { @MainActor [weak self] in
                guard let self, self.token == token else { return }
                self.stop(error: error.localizedDescription)
            }
        })
    }

    private nonisolated let frameSink = DisplayFrameSink()

    func stop(error: String? = nil) {
        guard isActive, phase != .stopping else { return }
        restoreMacOutputAfterTakeover()
        phase = .stopping
        lastError = error
        let startup = startTask
        startup?.cancel()
        let audioUpdate = audioUpdateTask
        let resizing = resizeTask
        resizing?.cancel()
        timeoutTask?.cancel()
        timeoutTask = nil
        statisticsTask?.cancel()
        statisticsTask = nil
        streamStatistics = nil
        encoderDrops = 0
        resetBitrateRecovery()
        if case .paired(let id, _) = target, let token, let connection = Self.pairedConnection(id) {
            connection.send(packet: NetworkPacket(type: VirtualDisplayPlugin.packetType,
                body: ["action": "stop", "token": token]))
        }
        token = nil
        frameSink.set(nil, encoder: nil, token: nil)
        releaseDrag()
        stopTask = Task {
            await startup?.value
            await resizing?.value
            await audioUpdate?.value
            await capturer?.stop()
            capturer = nil
            encoder?.stop()
            encoder = nil
            server?.stop()
            server = nil
            display = nil
            if let (serial, port) = usbMapping, let adb = Self.adbPath {
                _ = try? await Self.adb(adb, ["-s", serial, "reverse", "--remove", "tcp:\(port)"])
            }
            usbMapping = nil
            target = nil
            receiverConnected = false
            receiverSupportsResize = false
            pendingResolution = nil
            captureReady = false
            phase = lastError == nil ? .idle : .failed
            stopTask = nil
        }
    }

    func stopForQuit() async {
        stop()
        await stopTask?.value
    }

    func handleSignal(from id: String, action: String, token: String?) {
        guard case .paired(let targetID, _) = target, targetID == id,
              let connection = Self.pairedConnection(id), let sessionToken = self.token else { return }
        if action == "disconnect", token == sessionToken {
            stop()
        } else if action == "request", captureReady,
                  let address = Self.localIPv4Address(for: connection.host) {
            sendOffer(connection, address: address, token: sessionToken)
        }
    }

    private func sendOffer(_ connection: DeviceConnection, address: String, token: String) {
        connection.send(packet: NetworkPacket(type: VirtualDisplayPlugin.packetType,
            body: ["action": "offer", "host": address, "port": Int(DisplayStreamServer.defaultPort), "token": token]))
    }

    private func connectionChanged(_ connected: Bool, supportsResize: Bool, token: String) {
        guard self.token == token else { return }
        receiverConnected = connected
        receiverSupportsResize = supportsResize
        if !connected { releaseDrag() }
        updateMacAudioMute()
        if captureReady, phase != .resizing { setWaitingState(reconnect: !connected) }
    }

    private func setWaitingState(reconnect: Bool) {
        timeoutTask?.cancel()
        if receiverConnected {
            updateMacAudioMute()
            phase = .streaming
            return
        }
        phase = reconnect ? .reconnecting : .waiting
        let seconds = reconnect ? (target?.transport == "Wi-Fi" ? 45 : 20) : 90
        timeoutTask = Task {
            do { try await Task.sleep(for: .seconds(seconds)) } catch { return }
            stop(error: "Android did not connect. Open the display receiver and try again.")
        }
    }

    func refreshUSBDevices() async {
        guard let adb = Self.adbPath else {
            usbDevices = []
            usbStatus = "Android platform-tools required"
            return
        }
        do {
            let result = try await Self.adb(adb, ["devices", "-l"])
            usbDevices = result.split(separator: "\n").compactMap { line in
                let fields = line.split(whereSeparator: \.isWhitespace)
                guard fields.count > 2, fields[1] == "device", fields.contains(where: { $0.hasPrefix("usb:") }) else {
                    return nil
                }
                let model = fields.first { $0.hasPrefix("model:") }?.dropFirst(6)
                return .usb(serial: String(fields[0]), name: model.map(String.init) ?? String(fields[0]))
            }
            usbStatus = usbDevices.isEmpty ? "Connect a USB device and authorise USB debugging." : "Select an authorised device."
        } catch {
            usbDevices = []
            usbStatus = error.localizedDescription
        }
    }

    private nonisolated static var adbPath: String? {
        ["/opt/homebrew/bin/adb", "/usr/local/bin/adb",
         "~/Library/Android/sdk/platform-tools/adb"].map { NSString(string: $0).expandingTildeInPath }
            .first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    private nonisolated static func adb(_ path: String, _ args: [String]) async throws -> String {
        try await Task.detached {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: path)
            process.arguments = args
            let pipe = Pipe()
            process.standardOutput = pipe
            process.standardError = pipe
            try process.run()
            let deadline = DispatchWorkItem { if process.isRunning { process.terminate() } }
            DispatchQueue.global().asyncAfter(deadline: .now() + 8, execute: deadline)
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            deadline.cancel()
            let output = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            guard process.terminationStatus == 0 else {
                throw DisplayError("ADB could not complete the USB operation. Check the cable and USB debugging.")
            }
            return output
        }.value
    }

    private static func localIPv4Address(for host: String) -> String? {
        let fd = socket(AF_INET, SOCK_DGRAM, 0)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var peer = sockaddr_in()
        peer.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        peer.sin_family = sa_family_t(AF_INET)
        peer.sin_port = UInt16(58420).bigEndian
        guard inet_pton(AF_INET, host, &peer.sin_addr) == 1 else { return nil }
        let length = socklen_t(MemoryLayout<sockaddr_in>.size)
        guard withUnsafePointer(to: &peer, { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            connect(fd, $0, length)
        } }) == 0 else { return nil }
        var local = sockaddr_in()
        var localLength = length
        guard withUnsafeMutablePointer(to: &local, { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            getsockname(fd, $0, &localLength)
        } }) == 0 else { return nil }
        var address = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
        guard inet_ntop(AF_INET, &local.sin_addr, &address, socklen_t(address.count)) != nil else { return nil }
        return String(decoding: address.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }

    private func injectTouch(_ event: DisplayTouchEvent, displayID: CGDirectDisplayID) {
        guard touchEnabled, AXIsProcessTrusted() else {
            releaseDrag()
            return
        }
        let bounds = CGDisplayBounds(displayID)
        guard bounds.width > 0, bounds.height > 0 else { return }
        let point = CGPoint(x: bounds.minX + CGFloat(max(0, min(1, event.xNorm))) * bounds.width,
                            y: bounds.minY + CGFloat(max(0, min(1, event.yNorm))) * bounds.height)
        switch event.action {
        case .down:
            releaseDrag()
            lastTouchPoint = point
            post(.leftMouseDown, at: point)
        case .move:
            guard lastTouchPoint != nil else { return }
            lastTouchPoint = point
            post(.leftMouseDragged, at: point)
        case .up:
            guard lastTouchPoint != nil else { return }
            lastTouchPoint = nil
            post(.leftMouseUp, at: point)
        }
    }

    func releaseDrag() {
        guard let point = lastTouchPoint else { return }
        lastTouchPoint = nil
        post(.leftMouseUp, at: point)
    }

    private func post(_ type: CGEventType, at point: CGPoint) {
        CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: point, mouseButton: .left)?.post(tap: .cghidEventTap)
    }
}

private struct DisplayError: LocalizedError {
    let errorDescription: String?
    init(_ description: String) { errorDescription = description }
}

nonisolated private final class DisplayFrameSink: @unchecked Sendable {
    private let lock = NSLock()
    private var server: DisplayStreamServer?
    private weak var encoder: VideoEncoder?
    private var token: String?

    func set(_ server: DisplayStreamServer?, encoder: VideoEncoder?, token: String?) {
        lock.withLock {
            self.server = server
            self.encoder = encoder
            self.token = token
        }
    }

    func encode(_ sample: CMSampleBuffer, token: String) {
        let encoder = lock.withLock { self.token == token ? self.encoder : nil }
        encoder?.encode(sampleBuffer: sample)
    }

    func requestKeyframe() {
        let encoder = lock.withLock { self.encoder }
        encoder?.requestKeyframe()
    }

    func send(_ frame: Data, _ timestamp: UInt64, _ keyframe: Bool, token: String) {
        let server = lock.withLock { self.token == token ? self.server : nil }
        server?.broadcastVideoFrame(frame, ptsUs: timestamp, keyframe: keyframe)
    }

    func sendAudio(_ pcm: Data, token: String) {
        let server = lock.withLock { self.token == token ? self.server : nil }
        server?.broadcastAudio(pcm)
    }
}

private extension VirtualDisplayManager {
    static func defaultOutputDeviceID() -> AudioObjectID? {
        var deviceID = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let status = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &deviceID)
        return status == noErr && deviceID != kAudioObjectUnknown ? deviceID : nil
    }

    func updateMacAudioMute() {
        if forwardAudio, receiverConnected, captureReady {
            muteMacOutputForTakeover()
        } else {
            restoreMacOutputAfterTakeover()
        }
    }

    func muteMacOutputForTakeover() {
        guard mutedOutput == nil, let deviceID = Self.defaultOutputDeviceID() else { return }
        var muted: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyMute,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        if AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &muted) == noErr {
            var newMute: UInt32 = 1
            if AudioObjectSetPropertyData(deviceID, &address, 0, nil, size, &newMute) == noErr {
                mutedOutput = (deviceID, muted)
            }
        }
    }

    func restoreMacOutputAfterTakeover() {
        guard let (deviceID, originalMute) = mutedOutput else { return }
        mutedOutput = nil
        var restore = originalMute
        let size = UInt32(MemoryLayout<UInt32>.size)
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyMute,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        AudioObjectSetPropertyData(deviceID, &address, 0, nil, size, &restore)
    }
}
