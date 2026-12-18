//
//  InterlayService.swift
//  Interlay
//

import Foundation
import Combine
import SwiftUI
import UserNotifications

@MainActor
public final class InterlayService: ObservableObject, UDPDiscoveryDelegate, MDNSDiscoveryDelegate, TCPListenerDelegate, DeviceConnectionDelegate {
    public static let shared = InterlayService()

    @Published public private(set) var isRunning: Bool = false
    @Published public private(set) var discoveredDevices: [DeviceInfo] = []
    @Published public private(set) var connectedDevices: [String: DeviceConnection] = [:]
    @Published public var incomingPairRequest: (connection: DeviceConnection, info: DeviceInfo)?
    @Published public private(set) var tailscaleStatus: TailscaleStatus = .notInstalled

    public let trustStore = TrustStore.shared
    public let pingPlugin = PingPlugin()
    public let clipboardPlugin = ClipboardPlugin()
    public let notificationPlugin = NotificationPlugin()
    public let batteryPlugin = BatteryPlugin()
    public let mediaControlPlugin = MediaControlPlugin()
    public let findMyPhonePlugin = FindMyPhonePlugin()
    public let lockDevicePlugin = LockDevicePlugin()
    public let connectivityReportPlugin = ConnectivityReportPlugin()
    public let telephonyPlugin = TelephonyPlugin()
    public let remoteVolumePlugin = RemoteVolumePlugin()
    public let macVolumePlugin = MacVolumePlugin()
    public let macMediaPlugin = MacMediaPlugin()
    public let sharePlugin = SharePlugin()
    public let mousepadPlugin = MousepadPlugin()
    public let presenterPlugin = PresenterPlugin()
    public let smsPlugin = SMSPlugin()
    public let contactsPlugin = ContactsPlugin()
    public let runCommandPlugin = RunCommandPlugin()
    public let sftpPlugin = SftpPlugin()
    private let virtualDisplayPlugin = VirtualDisplayPlugin()

    private let udpDiscovery = UDPDiscoveryService()
    private let mdnsDiscovery = MDNSDiscovery()
    private var pairedDevicesObserver: AnyCancellable?
    private var heardAt: [String: Date] = [:]
    private var reachOutTasks: [String: Task<Void, Never>] = [:]
    private var tailscaleTimer: DispatchSourceTimer?
    private let tcpListener = TCPListenerService()
    private var discoveredDeviceEndpoints: [String: (host: String, port: Int)] = [:]
    private var connectingDeviceIds = Set<String>()
    private var pendingConnections: [String: DeviceConnection] = [:]
    private var plugins: [InterlayPlugin] = []
    nonisolated(unsafe) private let connectionLock = NSLock()
    nonisolated(unsafe) private var activeDeviceIds = Set<String>()
    /// Address of each connected device, so discovery doesn't re-announce to it.
    nonisolated(unsafe) private var activeHosts: [String: String] = [:]
    /// The live connection to each device, readable from any thread.
    nonisolated(unsafe) private var activeConnections: [String: DeviceConnection] = [:]
    /// Connections whose plugins have been started, so each starts exactly once.
    private var activatedConnections = Set<ObjectIdentifier>()

    private init() {
        self.plugins = [
            pingPlugin,
            clipboardPlugin,
            notificationPlugin,
            batteryPlugin,
            mediaControlPlugin,
            findMyPhonePlugin,
            lockDevicePlugin,
            connectivityReportPlugin,
            telephonyPlugin,
            remoteVolumePlugin,
            macVolumePlugin,
            macMediaPlugin,
            sharePlugin,
            mousepadPlugin,
            presenterPlugin,
            smsPlugin,
            contactsPlugin,
            runCommandPlugin,
            sftpPlugin,
            virtualDisplayPlugin,
            CameraPreviewPlugin(),
            AndroidMirrorPlugin()
        ]
        udpDiscovery.delegate = self
        mdnsDiscovery.delegate = self
        tcpListener.delegate = self
    }

    public func start() {
        guard !isRunning else { return }
        isRunning = true

        tcpListener.start()
        udpDiscovery.start()
        mdnsDiscovery.start(advertising: DeviceIdentity.shared.toDeviceInfo(tcpPort: Int(tcpListener.activePort)))
        pairedDevicesObserver = trustStore.$pairedDevices.sink { [weak self] devices in
            self?.mdnsDiscovery.setPairedDeviceIds(Set(devices.keys))
        }
        startTailscaleDiscovery()
        BluetoothService.shared.start()
        ConnectorRoutes.shared.start()
        InterlayLog("[InterlayService] Service started successfully.")
    }

    public func stop() {
        guard isRunning else { return }
        isRunning = false
        ConnectorRoutes.shared.stop()

        udpDiscovery.stop()
        mdnsDiscovery.stop()
        pairedDevicesObserver = nil
        for task in reachOutTasks.values {
            task.cancel()
        }
        reachOutTasks.removeAll()
        tcpListener.stop()
        tailscaleTimer?.cancel()
        tailscaleTimer = nil
        BluetoothService.shared.stop()

        for conn in connectedDevices.values {
            conn.releaseRoute?()
            conn.releaseRoute = nil
            conn.disconnect()
        }
        for conn in pendingConnections.values {
            conn.releaseRoute?()
            conn.releaseRoute = nil
            conn.disconnect()
        }
        pendingConnections.removeAll()
        connectedDevices.removeAll()
        discoveredDevices.removeAll()
        connectingDeviceIds.removeAll()
        connectionLock.withLock {
            activeDeviceIds.removeAll()
            activeHosts.removeAll()
            activeConnections.removeAll()
        }
        InterlayLog("[InterlayService] Service stopped.")
    }

    // MARK: - UDP Discovery Delegate
    nonisolated public func isDeviceConnected(deviceId: String) -> Bool {
        connectionLock.withLock {
            activeDeviceIds.contains(deviceId)
        }
    }

    /// The device's current connection. A phone that reconnects (switching
    /// from Wi-Fi to Tailscale, say) gets a new one, so long-running work such
    /// as a multi-file send looks it up again instead of keeping the first.
    nonisolated public func connection(for deviceId: String) -> DeviceConnection? {
        connectionLock.withLock { activeConnections[deviceId] }
    }

    nonisolated public func connectedHosts() -> Set<String> {
        connectionLock.withLock {
            Set(activeHosts.values)
        }
    }

    nonisolated public func didDiscoverDevice(host: String, port: Int, deviceInfo: DeviceInfo) {
        Task { @MainActor in
            self.discoveredDeviceEndpoints[deviceInfo.deviceId] = (host, port)

            if !self.discoveredDevices.contains(where: { $0.deviceId == deviceInfo.deviceId }) {
                self.discoveredDevices.append(deviceInfo)
            }

            if let conn = self.connectedDevices[deviceInfo.deviceId], !conn.isDisconnected {
                return
            }

            if !self.connectingDeviceIds.contains(deviceInfo.deviceId) {
                // Only auto-connect if device is already paired in trustStore
                if self.trustStore.isTrusted(deviceId: deviceInfo.deviceId) {
                    self.connect(to: deviceInfo.deviceId, host: host, port: port)
                }
            }
        }
    }

    // MARK: - mDNS Discovery Delegate

    /// Unpaired devices get one announcement, as KDE Connect desktop does.
    nonisolated public func didFindDevice(deviceId: String, host: String) {
        Task { @MainActor in
            if self.trustStore.isTrusted(deviceId: deviceId) {
                self.reachOut(to: deviceId, host: host)
            } else if !self.isDeviceConnected(deviceId: deviceId) {
                self.udpDiscovery.sendDirectPresence(to: host)
            }
        }
    }

    /// It may be back before we noticed it left; the disconnect path checks `heardAt`.
    nonisolated public func didHear(deviceId: String) {
        Task { @MainActor in
            self.heardAt[deviceId] = Date()
            guard self.trustStore.isTrusted(deviceId: deviceId), !self.isDeviceConnected(deviceId: deviceId) else { return }
            InterlayLog("[InterlayService] Heard \(deviceId) in mDNS traffic; resolving")
            self.mdnsDiscovery.resolve(deviceId: deviceId)
        }
    }

    /// A phone isn't reachable for about a second after rejoining, and macOS can mark
    /// its address down for 20 s (net.link.ether.inet.host_down_time), hence the schedule.
    private func reachOut(to deviceId: String, host: String) {
        guard ConnectorRoute.preference(deviceId).permits(.network, current: nil) else { return }
        let key = "\(deviceId)@\(host)"
        guard !isDeviceConnected(deviceId: deviceId), reachOutTasks[key] == nil else { return }
        InterlayLog("[InterlayService] Reaching out to \(deviceId) at \(host)")
        udpDiscovery.noteHost(host, belongsTo: deviceId)
        reachOutTasks[key] = Task {
            defer { reachOutTasks[key] = nil }
            var elapsed = 0.0
            for second in [0, 0.5, 1, 1.5, 2, 5, 10, 21, 30, 45] {
                try? await Task.sleep(for: .seconds(second - elapsed))
                elapsed = second
                guard !Task.isCancelled, !isDeviceConnected(deviceId: deviceId),
                      !pendingConnections.keys.contains(where: { $0.hasPrefix("in_\(host):") }) else { return }
                udpDiscovery.sendDirectPresence(to: host, throttled: false)
            }
            InterlayLog("[InterlayService] Sent last attempt to \(deviceId) at \(host) at 45 s")
        }
    }

    public func refreshAdvertisement() {
        guard isRunning else { return }
        mdnsDiscovery.updateAdvertisement(DeviceIdentity.shared.toDeviceInfo(tcpPort: Int(tcpListener.activePort)))
    }

    // MARK: - TCP Listener Delegate
    nonisolated public func didAcceptConnection(socketFD: Int32, clientIP: String, clientPort: Int) {
        Task { @MainActor in
            let key = "in_\(clientIP):\(clientPort)"
            let connection = DeviceConnection(socketFD: socketFD, host: clientIP, port: clientPort)
            self.pendingConnections[key] = connection
            connection.delegate = self
            connection.connect()
        }
    }

    // MARK: - Connection Management
    public func connect(to deviceId: String, host: String, port: Int) {
        guard ConnectorRoute.preference(deviceId).permits(.network, current: nil), connectedDevices[deviceId] == nil else { return }
        let key = "out_\(deviceId)"
        guard pendingConnections[key] == nil else { return }

        connectingDeviceIds.insert(deviceId)
        InterlayLog("[InterlayService] Connecting to \(deviceId) at \(host):\(port)")

        let connection = DeviceConnection(host: host, port: port, targetDeviceId: deviceId, isOutgoing: true)
        self.pendingConnections[key] = connection
        connection.delegate = self
        connection.connect()
    }

    func connectBridge(_ connection: DeviceConnection, id: String) {
        let key = "bridge_" + id
        if let old = pendingConnections[key] { old.disconnect() }
        pendingConnections[key] = connection
        connection.delegate = self
        connection.connect()
        Task { [weak self, weak connection] in
            try? await Task.sleep(for: .seconds(14))
            if let connection, self?.pendingConnections[key] === connection { connection.disconnect() }
        }
    }

    // MARK: - DeviceConnectionDelegate
    nonisolated public func deviceConnectionDidConnect(_ connection: DeviceConnection) {
        Task { @MainActor in
            guard let id = connection.peerDeviceInfo?.deviceId else { return }
            if connection.route != .network {
                guard self.pendingConnections["bridge_" + id] === connection else {
                    connection.disconnect()
                    return
                }
                self.pendingConnections["bridge_" + id] = nil
            }
            guard self.isRunning, !connection.isDisconnected,
                  ConnectorRoute.preference(id).permits(connection.route, current: self.connectedDevices[id]?.route),
                  connection.pairState == .paired || self.connectedDevices[id]?.pairState != .paired else {
                connection.disconnect()
                return
            }
            ConnectorRoutes.shared.connected(connection, id: id)
            if self.pendingConnections["out_" + id] === connection {
                self.connectingDeviceIds.remove(id)
                self.pendingConnections["out_" + id] = nil
            }
            self.pendingConnections.removeValue(forKey: "in_\(connection.host):\(connection.port)")

            self.connectionLock.withLock {
                self.activeDeviceIds.insert(id)
                self.activeHosts[id] = connection.host
                self.activeConnections[id] = connection
            }
            if connection.route == .network { self.udpDiscovery.noteHost(connection.host, belongsTo: id) }

            if let old = self.connectedDevices[id], old !== connection {
                InterlayLog("[InterlayService] Seamlessly replacing previous connection to \(id) with new active connection.")
                self.connectedDevices[id] = connection
                if let pairReq = self.incomingPairRequest, pairReq.info.deviceId == id {
                    self.incomingPairRequest = (connection: connection, info: pairReq.info)
                }
                self.activatePlugins(for: connection)
                self.deactivatePlugins(for: old)
                old.disconnect()
                return
            }

            self.connectedDevices[id] = connection
            AwayLock.shared.phoneConnected(id)

            // Only a verified, paired device gets its plugins started.
            self.activatePlugins(for: connection)
            InterlayLog("[InterlayService] Connected to \(connection.peerDeviceInfo?.deviceName ?? id)")
        }
    }

    nonisolated public func deviceConnectionDidDisconnect(_ connection: DeviceConnection, error: Error?) {
        Task { @MainActor in
            connection.releaseRoute?()
            connection.releaseRoute = nil
            if let target = connection.targetDeviceId, self.pendingConnections["bridge_" + target] === connection {
                self.pendingConnections["bridge_" + target] = nil
                ConnectorRoutes.shared.failed(target)
            }
            let id = connection.peerDeviceInfo?.deviceId ?? connection.targetDeviceId
            if let id = id {
                if self.pendingConnections["out_" + id] === connection {
                    self.connectingDeviceIds.remove(id)
                    self.pendingConnections["out_" + id] = nil
                }
                if self.connectedDevices[id] === connection {
                    self.connectionLock.withLock {
                        self.activeDeviceIds.remove(id)
                        self.activeHosts[id] = nil
                        self.activeConnections[id] = nil
                    }
                    self.connectedDevices.removeValue(forKey: id)
                    if connection.route != .network, ConnectorRoute.preference(id) == .automatic {
                        self.refreshDiscovery(thorough: false)
                    }
                    self.deactivatePlugins(for: connection)
                    InterlayLog("[InterlayService] Disconnected from \(connection.peerDeviceInfo?.deviceName ?? id)")
                    // After a short drop the device is often back before its old connection times out.
                    if let heard = self.heardAt[id], Date().timeIntervalSince(heard) < 5 {
                        self.mdnsDiscovery.resolve(deviceId: id)
                    }
                    if let info = connection.peerDeviceInfo, info.deviceType == .phone, connection.pairState == .paired {
                        AwayLock.shared.phoneDisconnected(id, name: info.deviceName)
                    }
                }
            }
            self.pendingConnections.removeValue(forKey: "in_\(connection.host):\(connection.port)")

            // If we dialled out and never completed a handshake, announce ourselves
            // directly to the peer so it can dial back. Upstream does the same on any
            // connection error, and it is what makes pairing work on networks where
            // inbound connections to one of the two devices are blocked.
            if connection.route == .network, connection.isOutgoing, connection.peerDeviceInfo == nil {
                if let deviceId = connection.targetDeviceId {
                    InterlayLog("[InterlayService] Outgoing connection to \(connection.host) failed; inviting a reverse connection")
                    self.reachOut(to: deviceId, host: connection.host)
                } else {
                    let listenPort = self.tcpListener.activePort == 0
                        ? TCPListenerService.minPort
                        : self.tcpListener.activePort
                    InterlayLog("[InterlayService] Outgoing connection to \(connection.host) failed; inviting a reverse connection on port \(listenPort)")
                    self.udpDiscovery.sendDirectPresence(to: connection.host, tcpPort: Int(listenPort))
                }
            }
        }
    }

    nonisolated public func deviceConnection(_ connection: DeviceConnection, didReceivePacket packet: NetworkPacket) {
        Task { @MainActor in
            guard let id = connection.peerDeviceInfo?.deviceId, self.connectedDevices[id] === connection else { return }
            for plugin in self.plugins {
                if plugin.supportedPacketTypes.contains(packet.type) {
                    plugin.handlePacket(connection: connection, packet: packet)
                }
            }
        }

        // A packet may announce a binary payload that follows on a separate TLS
        // connection. Fetch it in the background and deliver the bytes separately.
        guard !connection.isViaBluetooth, let size = packet.payloadSize, size > 0 else { return }
        // Notification artwork is small. Reject oversized announcements before
        // opening a payload socket or consuming disk space; text still arrives.
        if packet.type == "kdeconnect.notification",
           size > NotificationImages.maximumPayloadSize { return }
        guard let rawPort = packet.payloadTransferInfo?["port"]?.value,
              let port = Self.payloadPort(from: rawPort) else {
            InterlayLog("[InterlayService] \(packet.type) announced \(size) bytes but no usable payload port: \(String(describing: packet.payloadTransferInfo))")
            return
        }
        InterlayLog("[InterlayService] \(packet.type) announced \(size) bytes; fetching from \(connection.host):\(port)")

        if let serial = connection.usbSerial {
            Task.detached { [weak self] in
                do {
                    let mapping = try USBPayloadMapping(serial: serial, remote: port, reverse: false)
                    guard !connection.isDisconnected else { return }
                    self?.download(packet, connection: connection, port: mapping.port, size: size, mapping: mapping)
                } catch {
                    await self?.payloadFailed(packet, connection: connection, error: error)
                }
            }
        } else {
            download(packet, connection: connection, port: port, size: size, mapping: nil)
        }
    }

    private func payloadFailed(_ packet: NetworkPacket, connection: DeviceConnection, error: Error) {
        for plugin in plugins where plugin.supportedPacketTypes.contains(packet.type) {
            plugin.handlePayloadFailure(connection: connection, packet: packet, error: error)
        }
    }

    nonisolated private func download(_ packet: NetworkPacket, connection: DeviceConnection, port: UInt16,
                                      size: Int64, mapping: USBPayloadMapping?) {
        PayloadDownloader.download(
            host: connection.host,
            port: port,
            size: size,
            expectedPeerFingerprint: connection.peerCertificateFingerprint,
            onProgress: { [weak self] fraction in
                Task { @MainActor in
                    guard let self else { return }
                    for plugin in self.plugins where plugin.supportedPacketTypes.contains(packet.type) {
                        plugin.handlePayloadProgress(connection: connection, packet: packet, fraction: fraction)
                    }
                }
            },
            completion: { [weak self, mapping] result in
                withExtendedLifetime(mapping) {}
                Task { @MainActor in
                    guard let self else { return }
                    let interested = self.plugins.filter { $0.supportedPacketTypes.contains(packet.type) }
                    switch result {
                    case .success(let fileURL):
                        for plugin in interested {
                            plugin.handlePayload(connection: connection, packet: packet, fileURL: fileURL)
                        }
                        // Plugins have moved or copied what they want to keep.
                        try? FileManager.default.removeItem(at: fileURL)
                    case .failure(let error):
                        InterlayLog("[InterlayService] Payload transfer failed for \(packet.type): \(error.localizedDescription)")
                        for plugin in interested {
                            plugin.handlePayloadFailure(connection: connection, packet: packet, error: error)
                        }
                    }
                }
            }
        )
    }

    /// Payload ports are integers on the wire, but tolerate a stringified value.
    nonisolated private static func payloadPort(from value: Any) -> UInt16? {
        switch value {
        case let int as Int: return UInt16(exactly: int)
        case let int64 as Int64: return UInt16(exactly: int64)
        case let number as NSNumber: return UInt16(exactly: number.intValue)
        case let string as String: return UInt16(string)
        default: return nil
        }
    }

    nonisolated public func deviceConnection(_ connection: DeviceConnection, didUpdatePairState state: PairState) {
        Task { @MainActor in
            guard let info = connection.peerDeviceInfo else { return }
            InterlayLog("[InterlayService] Pair state updated to \(state) for \(info.deviceName)")

            if state == .requestedByPeer {
                self.incomingPairRequest = (connection: connection, info: info)
                self.showPairingRequestNotification(info: info, connection: connection)
            } else if state == .paired {
                if self.incomingPairRequest?.info.deviceId == info.deviceId {
                    self.incomingPairRequest = nil
                }
                self.dismissPairingRequestNotification(deviceId: info.deviceId)
                self.activatePlugins(for: connection)
            } else if state == .notPaired {
                if !self.trustStore.isTrusted(deviceId: info.deviceId) {
                    self.telephonyPlugin.history.forget(info.deviceId)
                }
                if let req = self.incomingPairRequest, req.connection === connection {
                    self.incomingPairRequest = nil
                    self.dismissPairingRequestNotification(deviceId: info.deviceId)
                }
                self.deactivatePlugins(for: connection)
            }
        }
    }

    /// Starts plugins for a connection once: when it is the device's active
    /// connection and verified as paired. Both conditions can become true in
    /// either order, so both paths call this.
    private func activatePlugins(for connection: DeviceConnection) {
        guard connection.pairState == .paired,
              let id = connection.peerDeviceInfo?.deviceId,
              connectedDevices[id] === connection,
              activatedConnections.insert(ObjectIdentifier(connection)).inserted else { return }
        for plugin in plugins {
            plugin.onConnected(connection: connection)
        }
    }

    private func deactivatePlugins(for connection: DeviceConnection) {
        SMBDrive.shared.disconnected(connection)
        guard activatedConnections.remove(ObjectIdentifier(connection)) != nil else { return }
        for plugin in plugins {
            plugin.onDisconnected(connection: connection)
        }
    }

    // MARK: - Pairing & User Actions
    public func requestPair(with deviceInfo: DeviceInfo) {
        if let conn = connectedDevices[deviceInfo.deviceId], !conn.isDisconnected {
            conn.requestPairing()
        } else if let endpoint = discoveredDeviceEndpoints[deviceInfo.deviceId] {
            let key = "out_\(deviceInfo.deviceId)"
            let connection = DeviceConnection(host: endpoint.host, port: endpoint.port, targetDeviceId: deviceInfo.deviceId, isOutgoing: true)
            connection.pendingPairingRequest = true
            connection.delegate = self
            self.pendingConnections[key] = connection
            connectingDeviceIds.insert(deviceInfo.deviceId)
            connection.connect()
        }
    }

    /// Accepts the pending request only if it is still the one the user saw.
    /// `incomingPairRequest` is a single slot that any peer can overwrite, so
    /// the caller passes the device ID and certificate fingerprint it showed;
    /// if another request has taken the slot since, nothing is accepted.
    public func acceptIncomingPairRequest(deviceId: String, fingerprint: String?) {
        guard let pairReq = incomingPairRequest else { return }
        guard pairReq.info.deviceId == deviceId,
              SocketTLS.fingerprintsMatch(pairReq.connection.peerCertificateFingerprint, fingerprint) else {
            InterlayLog("[InterlayService] Not accepting: the pending pairing request changed after it was shown")
            return
        }
        dismissPairingRequestNotification(deviceId: pairReq.info.deviceId)
        pairReq.connection.acceptPairing()
        incomingPairRequest = nil
    }

    public func rejectIncomingPairRequest() {
        guard let pairReq = incomingPairRequest else { return }
        dismissPairingRequestNotification(deviceId: pairReq.info.deviceId)
        pairReq.connection.rejectPairing()
        incomingPairRequest = nil
    }

    public func unpair(deviceId: String) {
        UserDefaults.standard.removeObject(forKey: "interlay.route." + deviceId)
        UserDefaults.standard.removeObject(forKey: "display.usbReceiver." + deviceId)
        telephonyPlugin.history.forget(deviceId)
        contactsPlugin.forget(deviceId: deviceId)
        dismissPairingRequestNotification(deviceId: deviceId)
        connectionLock.withLock {
            activeDeviceIds.remove(deviceId)
            activeHosts[deviceId] = nil
            activeConnections[deviceId] = nil
        }
        if let conn = connectedDevices[deviceId] {
            conn.unpair()
            deactivatePlugins(for: conn)
            connectedDevices.removeValue(forKey: deviceId)
        }
        trustStore.remove(deviceId: deviceId, reason: "unpaired on this Mac")
    }

    public func sendPing(to deviceId: String) {
        if let conn = connectedDevices[deviceId] {
            pingPlugin.sendPing(to: conn)
        }
    }

    // MARK: - Remote device actions

    public func ringPhone(_ deviceId: String) {
        guard let conn = connectedDevices[deviceId] else { return }
        findMyPhonePlugin.ring(deviceId: deviceId, connection: conn)
    }

    public func lockPhone(_ deviceId: String) {
        guard let conn = connectedDevices[deviceId] else { return }
        lockDevicePlugin.lock(connection: conn)
    }

    public func mediaAction(_ action: String, deviceId: String) {
        guard let conn = connectedDevices[deviceId] else { return }
        mediaControlPlugin.sendAction(action, connection: conn)
    }

    /// KDE Connect for Android takes volume changes only through its media
    /// controls (`kdeconnect.mpris.request` with `setVolume`), applied to the
    /// active player's stream, so this needs a media app with a session.
    /// `systemvolume` is the other direction on Android (the phone controlling a
    /// computer); only desktops report sinks for it.
    public func setPhoneVolume(_ volume: Int, deviceId: String) {
        guard let conn = connectedDevices[deviceId] else { return }
        if !(mediaControlPlugin.players[deviceId] ?? []).isEmpty {
            mediaControlPlugin.setVolume(volume, connection: conn)
        } else if let sink = remoteVolumePlugin.sinks[deviceId]?.first(where: { $0.enabled })
                    ?? remoteVolumePlugin.sinks[deviceId]?.first {
            remoteVolumePlugin.setVolume(sinkName: sink.name, volume: volume, connection: conn)
        }
    }

    /// Re-reads media and volume state, e.g. when the popover opens.
    public func refreshRemoteState(deviceId: String) {
        guard let conn = connectedDevices[deviceId] else { return }
        mediaControlPlugin.requestState(connection: conn)
        remoteVolumePlugin.requestSinks(connection: conn)
    }

    /// `thorough` announces to every candidate, connected phones included, and
    /// sweeps the local subnet, as the "Look for Devices" buttons do. Otherwise
    /// it's the routine broadcast, which leaves connected phones alone: KDE Connect
    /// on Android answers any announcement by opening a new connection and
    /// dropping its current one.
    public func refreshDiscovery(thorough: Bool = true) {
        if thorough {
            udpDiscovery.broadcastPresence(sweepSubnet: true)
        } else {
            udpDiscovery.broadcastPresence(routine: true)
        }
        refreshTailscale()
    }

    /// Adds a peer by IPv4 address or host name (including Tailscale MagicDNS
    /// names). Returns false if the name doesn't resolve.
    public func addManualPeer(address: String) async -> Bool {
        let host = address.trimmingCharacters(in: .whitespacesAndNewlines)
        let ip = await Task.detached { HostResolver.ipv4(for: host) }.value
        guard let ip else {
            InterlayLog("[InterlayService] Could not resolve \(host)")
            return false
        }
        InterlayLog("[InterlayService] Adding manual peer \(host) (\(ip))")
        udpDiscovery.addKnownTarget(ip: ip)
        udpDiscovery.sendDirectPresence(to: ip)
        udpDiscovery.broadcastPresence()
        return true
    }

    // MARK: - Tailscale

    private func startTailscaleDiscovery() {
        let timer = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
        // Peers come and go as phones sleep or switch networks; a minute keeps
        // reconnection quick without spawning the CLI constantly.
        timer.schedule(deadline: .now(), repeating: .seconds(60))
        timer.setEventHandler { [weak self] in
            Task { @MainActor in self?.refreshTailscale() }
        }
        timer.resume()
        tailscaleTimer = timer
    }

    /// Re-reads the tailnet and points discovery at the user's online phones.
    public func refreshTailscale() {
        let discovery = udpDiscovery
        Task.detached(priority: .utility) {
            let enabled = TailscaleDiscovery.isEnabled
            let status = TailscaleDiscovery.currentStatus()
            var targets = Set<String>()
            if enabled, case .running(_, let phones) = status {
                targets = Set(phones.map(\.ip))
            }
            await MainActor.run { [weak self] in
                discovery.setTailscaleTargets(targets)
                if self?.tailscaleStatus != status { self?.tailscaleStatus = status }
            }
        }
    }

    public func sendFiles(_ urls: [URL], to deviceId: String) {
        guard let conn = connectedDevices[deviceId] else { return }
        sharePlugin.sendFiles(urls, to: conn)
    }

    public func sendText(_ text: String, to deviceId: String) {
        guard let conn = connectedDevices[deviceId] else { return }
        sharePlugin.sendText(text, to: conn)
    }

    public func sendURL(_ url: URL, to deviceId: String) {
        guard let conn = connectedDevices[deviceId] else { return }
        sharePlugin.sendURL(url, to: conn)
    }

    // MARK: - Notifications
    private func showPairingRequestNotification(info: DeviceInfo, connection: DeviceConnection) {
        let content = UNMutableNotificationContent()
        content.title = "Pairing Request"
        content.subtitle = info.deviceName
        if let code = connection.pairingVerificationCode {
            content.body = "Verification Code: \(code)\nConfirm this code matches the code on \(info.deviceName)."
        } else if let fp = connection.peerCertificateFingerprint {
            content.body = "Verification Key:\n\(fp.prefix(23))..."
        } else {
            content.body = "\(info.deviceName) wants to pair with this Mac."
        }
        content.sound = .default
        content.categoryIdentifier = "INTERLAY_PAIR_REQUEST_CATEGORY"
        content.userInfo = [
            "deviceId": info.deviceId,
            "fingerprint": connection.peerCertificateFingerprint ?? ""
        ]

        let request = UNNotificationRequest(
            identifier: "kde_pair_\(info.deviceId)",
            content: content,
            trigger: nil
        )

        UNUserNotificationCenter.current().add(request) { error in
            if let error = error {
                InterlayLog("[InterlayService] Failed to post pairing notification: \(error)")
            }
        }
    }

    private func dismissPairingRequestNotification(deviceId: String) {
        let id = "kde_pair_\(deviceId)"
        UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: [id])
        UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: [id])
    }
}

