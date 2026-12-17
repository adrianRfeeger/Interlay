import Foundation
import Network
import Security

public enum DisplayTouchAction: UInt8, Sendable {
    case down = 0
    case move = 1
    case up = 2
}

public struct DisplayTouchEvent: Sendable {
    public let action: DisplayTouchAction
    public let xNorm: Float
    public let yNorm: Float
}

final class DisplayStreamServer: @unchecked Sendable {
    static let defaultPort: UInt16 = 58420

    private var listener: NWListener?
    private let queue = DispatchQueue(label: "com.adrianfeeger.interlay.display.server", qos: .userInteractive)
    private var pending: [ObjectIdentifier: NWConnection] = [:]
    private var client: NWConnection?
    private var inFlight = 0
    private let frameSlots = DispatchSemaphore(value: 3)
    private let droppedLock = NSLock()
    private var droppedFrames = 0
    private var networkDrops = 0
    private var streamDrops = 0
    private var completedFrames = 0
    private var completedBytes = 0
    private var lastSample = DispatchTime.now().uptimeNanoseconds
    private var keyframeRequested = false
    private var receiverReport: (fps: Double, gapMS: Int, drops: Int, time: UInt64)?
    private var clientSupportsReports = false
    private var lastReportTime: UInt64 = 0
    private var audioInFlight = 0
    private let audioSlots = DispatchSemaphore(value: 4)
    private var needsKeyframe = true
    private let token: Data
    private var configuration: Data
    private var clientSupportsResize = false
    private let codec: DisplayVideoCodec
    private let onIncompatibleReceiver: @Sendable () -> Void
    private let onKeyframeNeeded: @Sendable () -> Void
    private let onConnectionChanged: @Sendable (Bool, Bool) -> Void
    private let onReceiverStopped: @Sendable () -> Void
    private let onTouchEvent: @Sendable (DisplayTouchEvent) -> Void
    private let onError: @Sendable (NWError) -> Void

    init(token: String, width: Int, height: Int, codec: DisplayVideoCodec = .h264,
         onIncompatibleReceiver: @escaping @Sendable () -> Void = {},
         onKeyframeNeeded: @escaping @Sendable () -> Void,
         onConnectionChanged: @escaping @Sendable (Bool, Bool) -> Void,
         onReceiverStopped: @escaping @Sendable () -> Void,
         onTouchEvent: @escaping @Sendable (DisplayTouchEvent) -> Void,
         onError: @escaping @Sendable (NWError) -> Void) {
        self.token = Data(token.utf8)
        self.codec = codec
        self.onIncompatibleReceiver = onIncompatibleReceiver
        self.configuration = Self.dimensions(width: width, height: height)
        self.onKeyframeNeeded = onKeyframeNeeded
        self.onConnectionChanged = onConnectionChanged
        self.onReceiverStopped = onReceiverStopped
        self.onTouchEvent = onTouchEvent
        self.onError = onError
    }

    private static func dimensions(width: Int, height: Int) -> Data {
        var configuration = Data()
        for value in [width, height] {
            var dimension = UInt32(value).bigEndian
            withUnsafeBytes(of: &dimension) { configuration.append(contentsOf: $0) }
        }
        return configuration
    }

    func updateResolution(width: Int, height: Int) {
        queue.sync {
            configuration = Self.dimensions(width: width, height: height)
            needsKeyframe = true
            keyframeRequested = false
            guard let client else { return }
            guard clientSupportsResize else {
                // A legacy client might reconnect while the mode is changing.
                client.cancel()
                return
            }
            var packet = Data([0, 0, 0, 9, 3])
            packet.append(configuration)
            client.send(content: packet, completion: .contentProcessed { error in
                if error != nil { client.cancel() }
            })
        }
    }

    func start(usbOnly: Bool) throws {
        let tls = NWProtocolTLS.Options()
        guard let identity = DeviceIdentity.shared.createSecIdentityProtocol() else {
            throw CocoaError(.featureUnsupported)
        }
        sec_protocol_options_set_local_identity(tls.securityProtocolOptions, identity)
        sec_protocol_options_set_min_tls_protocol_version(tls.securityProtocolOptions, .TLSv12)
        sec_protocol_options_add_tls_application_protocol(tls.securityProtocolOptions, "\(codec.applicationProtocol.dropLast())2")
        sec_protocol_options_add_tls_application_protocol(tls.securityProtocolOptions, codec.applicationProtocol)
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        let parameters = NWParameters(tls: tls, tcp: tcp)
        let port = NWEndpoint.Port(rawValue: Self.defaultPort)!
        if usbOnly {
            parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: port)
        }
        let listener = try NWListener(using: parameters, on: usbOnly ? .any : port)
        listener.newConnectionHandler = { [weak self] connection in self?.accept(connection) }
        listener.stateUpdateHandler = { [weak self] state in
            if case .failed(let error) = state { self?.onError(error) }
        }
        self.listener = listener
        listener.start(queue: queue)
    }

    func stop() {
        queue.sync {
            listener?.cancel()
            listener = nil
            if let client, clientSupportsReports {
                // A deliberate stop should not trigger Wi-Fi reconnection.
                client.send(content: Data([0, 0, 0, 1, 5]), contentContext: .finalMessage, isComplete: true,
                            completion: .contentProcessed { _ in client.cancel() })
                queue.asyncAfter(deadline: .now() + .seconds(1)) { client.cancel() }
            } else {
                client?.cancel()
            }
            client = nil
            for connection in pending.values { connection.cancel() }
            pending.removeAll()
        }
    }

    func broadcastVideoFrame(_ annexB: Data, ptsUs: UInt64, keyframe: Bool) {
        guard frameSlots.wait(timeout: .now()) == .success else {
            droppedLock.withLock { droppedFrames += 1 }
            return
        }
        queue.async { [weak self] in
            guard let self else { return }
            defer { self.frameSlots.signal() }
            guard let client else { return }
            guard inFlight < 3 else {
                needsKeyframe = true
                networkDrops += 1
                if keyframe { keyframeRequested = false }
                return
            }
            absorbQueuedDrops()
            if needsKeyframe, !keyframe {
                streamDrops += 1
                if inFlight == 0, !keyframeRequested {
                    keyframeRequested = true
                    onKeyframeNeeded()
                }
                return
            }
            needsKeyframe = false
            keyframeRequested = false
            var length = UInt32(9 + annexB.count).bigEndian
            var timestamp = ptsUs.bigEndian
            var packet = withUnsafeBytes(of: &length) { Data($0) }
            packet.append(1)
            withUnsafeBytes(of: &timestamp) { packet.append(contentsOf: $0) }
            packet.append(annexB)
            inFlight += 1
            let sentBytes = packet.count
            client.send(content: packet, completion: .contentProcessed { [weak self, weak client] error in
                guard let self, let client, self.client === client else { return }
                self.inFlight -= 1
                if error != nil {
                    client.cancel()
                } else {
                    self.completedFrames += 1
                    self.completedBytes += sentBytes
                }
            })
        }
    }

    func broadcastAudio(_ pcm: Data) {
        guard !pcm.isEmpty, audioSlots.wait(timeout: .now()) == .success else { return }
        queue.async { [weak self] in
            guard let self else { return }
            defer { self.audioSlots.signal() }
            guard let client, audioInFlight < 4 else { return }
            audioInFlight += 1
            var length = UInt32(1 + pcm.count).bigEndian
            var packet = withUnsafeBytes(of: &length) { Data($0) }
            packet.append(2)
            packet.append(pcm)
            client.send(content: packet, completion: .contentProcessed { [weak self, weak client] error in
                guard let self, let client, self.client === client else { return }
                self.audioInFlight -= 1
                if error != nil { client.cancel() }
            })
        }
    }

    private func absorbQueuedDrops() {
        let drops = droppedLock.withLock {
            let count = self.droppedFrames
            self.droppedFrames = 0
            return count
        }
        if drops > 0 {
            needsKeyframe = true
            keyframeRequested = false
            networkDrops += drops
        }
    }

    func sampleStatistics() -> DisplayStreamStatistics? {
        queue.sync {
            guard let client else { return nil }
            absorbQueuedDrops()
            let time = DispatchTime.now().uptimeNanoseconds
            if clientSupportsReports {
                guard time - lastReportTime < 7_000_000_000 else {
                    client.cancel()
                    return nil
                }
                // Keep an idle desktop distinguishable from a lost Wi-Fi connection.
                client.send(content: Data([0, 0, 0, 1, 6]), completion: .idempotent)
            }
            let seconds = max(0.001, Double(time - lastSample) / 1_000_000_000)
            lastSample = time
            let report = receiverReport.flatMap { time - $0.time < 2_500_000_000 ? $0 : nil }
            let statistics = DisplayStreamStatistics(sentFPS: Double(completedFrames) / seconds,
                megabitsPerSecond: Double(completedBytes) * 8 / 1_000_000 / seconds,
                streamDrops: streamDrops + networkDrops, backpressureDrops: networkDrops,
                receiverFPS: report?.fps, receiverGapMilliseconds: report?.gapMS, receiverDrops: report?.drops)
            completedFrames = 0
            completedBytes = 0
            streamDrops = 0
            networkDrops = 0
            return statistics
        }
    }

    private func accept(_ connection: NWConnection) {
        guard listener != nil, client == nil, pending.count < 4 else {
            connection.cancel()
            return
        }
        let id = ObjectIdentifier(connection)
        pending[id] = connection
        connection.stateUpdateHandler = { [weak self, weak connection] state in
            guard let self, let connection else { return }
            switch state {
            case .ready:
                self.authenticate(connection, id: id)
            case .failed, .cancelled:
                self.pending[id] = nil
                if self.client === connection {
                    self.client = nil
                    self.clientSupportsResize = false
                    self.onConnectionChanged(false, false)
                }
            default: break
            }
        }
        connection.start(queue: queue)
        queue.asyncAfter(deadline: .now() + 5) { [weak self, weak connection] in
            if self?.pending[id] != nil { connection?.cancel() }
        }
    }

    private func authenticate(_ connection: NWConnection, id: ObjectIdentifier) {
        connection.receive(minimumIncompleteLength: token.count, maximumLength: token.count) { [weak self] data, _, done, error in
            guard let self, self.pending[id] != nil, self.client == nil,
                  !done, error == nil, let data, data.count == self.token.count,
                  zip(data, self.token).reduce(UInt8(0), { $0 | ($1.0 ^ $1.1) }) == 0 else {
                connection.cancel()
                return
            }
            let matchedProtocol: Bool
            let supportsReports: Bool
            if let tls = connection.metadata(definition: NWProtocolTLS.definition) as? NWProtocolTLS.Metadata,
               let negotiated = sec_protocol_metadata_get_negotiated_protocol(tls.securityProtocolMetadata) {
                let protocolName = String(cString: negotiated)
                supportsReports = protocolName == "\(self.codec.applicationProtocol.dropLast())2"
                matchedProtocol = supportsReports || protocolName == self.codec.applicationProtocol
            } else {
                supportsReports = false
                matchedProtocol = false
            }
            self.pending[id] = nil
            guard self.codec == .h264 || matchedProtocol else {
                self.onIncompatibleReceiver()
                connection.cancel()
                return
            }
            self.client = connection
            self.clientSupportsResize = matchedProtocol
            self.clientSupportsReports = supportsReports
            self.inFlight = 0
            self.audioInFlight = 0
            self.needsKeyframe = true
            self.keyframeRequested = false
            self.receiverReport = nil
            self.completedFrames = 0
            self.completedBytes = 0
            self.networkDrops = 0
            self.streamDrops = 0
            self.droppedLock.withLock { self.droppedFrames = 0 }
            self.lastSample = DispatchTime.now().uptimeNanoseconds
            self.lastReportTime = self.lastSample
            connection.send(content: self.configuration, completion: .contentProcessed { error in
                if error != nil { connection.cancel() }
            })
            self.onKeyframeNeeded()
            self.onConnectionChanged(true, self.clientSupportsResize)
            self.receiveTouch(connection)
        }
    }

    private func receiveTouch(_ connection: NWConnection) {
        connection.receive(minimumIncompleteLength: 14, maximumLength: 14) { [weak self] data, _, done, error in
            guard let self, self.client === connection,
                  !done, error == nil, let data, data.count == 14,
                  data.prefix(4).elementsEqual([0, 0, 0, 10]) else {
                connection.cancel()
                return
            }
            if data[4] == 3 {
                self.onReceiverStopped()
                connection.cancel()
                return
            }
            if data[4] == 4, self.clientSupportsReports {
                self.lastReportTime = DispatchTime.now().uptimeNanoseconds
                self.receiverReport = data.withUnsafeBytes {
                    (Double($0.loadUnaligned(fromByteOffset: 5, as: UInt32.self).bigEndian) / 1000,
                     Int($0.loadUnaligned(fromByteOffset: 9, as: UInt16.self).bigEndian),
                     Int($0.loadUnaligned(fromByteOffset: 11, as: UInt16.self).bigEndian),
                     self.lastReportTime)
                }
                self.receiveTouch(connection)
                return
            }
            guard data[4] == 2, let action = DisplayTouchAction(rawValue: data[5]) else {
                connection.cancel()
                return
            }
            let event = data.withUnsafeBytes {
                DisplayTouchEvent(action: action,
                    xNorm: Float(bitPattern: $0.loadUnaligned(fromByteOffset: 6, as: UInt32.self).bigEndian),
                    yNorm: Float(bitPattern: $0.loadUnaligned(fromByteOffset: 10, as: UInt32.self).bigEndian))
            }
            if event.xNorm.isFinite, event.yNorm.isFinite { self.onTouchEvent(event) }
            self.receiveTouch(connection)
        }
    }
}
