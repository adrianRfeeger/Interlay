//
//  BluetoothService.swift
//  Interlay
//
//  Bluetooth Link Provider (Beta) for Interlay.
//  Provides Interlay RFCOMM service discovery and connection handling.
//  Disabled by default.
//

import Foundation
import Combine
@preconcurrency import IOBluetooth
import CoreBluetooth

@MainActor
public final class BluetoothService: NSObject, ObservableObject, @unchecked Sendable {
    public static let shared = BluetoothService()

    /// Interlay uses its own framed TLS stream, separate from KDE Connect.
    public static let interlayServiceUUIDString = "d693aa08-843a-4bd7-a55b-25f973b66c34"

    public static let userDefaultsKey = "interlay_bluetooth_enabled"

    @Published public private(set) var isEnabled: Bool = false
    @Published public private(set) var localAddress: String?
    @Published public private(set) var pairedBluetoothDevices: [String: String] = [:] // Name -> Address
    @Published public private(set) var connectedBluetoothAddresses: Set<String> = []
    @Published public private(set) var isListening: Bool = false
    @Published public private(set) var statusText: String = "Disabled"

    private var rfcommChannelID: BluetoothRFCOMMChannelID = 1
    private var rfcommNotification: IOBluetoothUserNotification?
    private var sdpServiceRecord: IOBluetoothSDPServiceRecord?
    private var activeChannels: [IOBluetoothRFCOMMChannel] = []
    private var headers: [ObjectIdentifier: Data] = [:]
    private var bridges: [ObjectIdentifier: Int32] = [:]
    private var pollTimer: Timer?

    private let authorization: () -> CBManagerAuthorization
    private var wantsToListen = false
    private var permissionManager: CBCentralManager?
    private var permissionWaiters: [CheckedContinuation<Bool, Never>] = []

    public override convenience init() {
        self.init(enabled: UserDefaults.standard.bool(forKey: Self.userDefaultsKey),
                  authorization: { CBManager.authorization })
    }

    init(enabled: Bool, authorization: @escaping () -> CBManagerAuthorization) {
        self.authorization = authorization
        super.init()
        isEnabled = enabled
        statusText = enabled ? "Not listening" : "Disabled (Beta)"
    }

    // MARK: - Lifecycle

    public func start() {
        wantsToListen = true
        restoreListener()
    }

    /// Launch can restore an already authorized listener. Only a feature action
    /// may create a Core Bluetooth manager and bring up the system prompt.
    private func restoreListener() {
        guard wantsToListen, isEnabled, pollTimer == nil else { return }
        switch authorization() {
        case .allowedAlways: break
        case .notDetermined:
            statusText = "Bluetooth access hasn’t been requested."
            return
        default:
            statusText = "Bluetooth access is unavailable. Check System Settings › Privacy & Security › Bluetooth."
            return
        }
        self.localAddress = IOBluetoothHostController.default()?.addressAsString()
        refreshPairedDevices()
        startListening()
        startPolling()
    }

    public func stop() {
        wantsToListen = false
        localAddress = nil
        pairedBluetoothDevices = [:]
        stopListening()
        pollTimer?.invalidate()
        pollTimer = nil
        statusText = "Disabled"
    }

    public func setEnabled(_ enabled: Bool) {
        UserDefaults.standard.set(enabled, forKey: Self.userDefaultsKey)
        isEnabled = enabled
        if enabled {
            start()
            if authorization() == .notDetermined {
                Task { @MainActor in
                    guard self.isEnabled, self.wantsToListen else { return }
                    _ = await self.requestAccessForFeature()
                }
            }
            InterlayLog("[Bluetooth] Bluetooth (Beta) link provider enabled.")
        } else {
            stop()
            InterlayLog("[Bluetooth] Bluetooth link provider disabled.")
        }
    }

    /// Called when opening Calls or explicitly enabling the Bluetooth transport.
    func requestAccessForFeature() async -> Bool {
        switch authorization() {
        case .allowedAlways:
            restoreListener()
            return true
        case .notDetermined:
            return await withCheckedContinuation { continuation in
                permissionWaiters.append(continuation)
                if permissionManager == nil {
                    permissionManager = CBCentralManager(delegate: self, queue: .main, options: [
                        CBCentralManagerOptionShowPowerAlertKey: false
                    ])
                }
            }
        default:
            return false
        }
    }

    // MARK: - Paired Devices

    public func refreshPairedDevices() {
        guard wantsToListen, isEnabled, authorization() == .allowedAlways else { return }
        var map: [String: String] = [:]
        if let devices = IOBluetoothDevice.pairedDevices() as? [IOBluetoothDevice] {
            for device in devices {
                let name = device.nameOrAddress ?? device.name ?? "Unknown"
                let address = device.addressString ?? ""
                if !address.isEmpty {
                    map[name] = address
                }
            }
        }
        self.pairedBluetoothDevices = map
    }

    /// Looks up a known Bluetooth MAC address for a given device name or identity
    public func bluetoothAddress(forDeviceName name: String) -> String? {
        guard isEnabled else { return nil }

        // 1. Direct match in paired devices
        if let direct = pairedBluetoothDevices[name] {
            return direct
        }

        // 2. Case-insensitive or partial match (e.g. "Pixel 10" in "Pixel 10")
        let lower = name.lowercased().trimmingCharacters(in: .whitespaces)
        for (devName, addr) in pairedBluetoothDevices {
            let devLower = devName.lowercased()
            if devLower == lower || devLower.contains(lower) || lower.contains(devLower) {
                return addr
            }
        }

        return nil
    }

    public func isDeviceConnectedViaBluetooth(address: String) -> Bool {
        let clean = address.replacingOccurrences(of: ":", with: "-").lowercased()
        for connected in connectedBluetoothAddresses {
            if connected.replacingOccurrences(of: ":", with: "-").lowercased() == clean {
                return true
            }
        }
        return false
    }

    // MARK: - Listening & SDP Service

    private func startListening() {
        guard rfcommNotification == nil else { return }

        // 1. Register for incoming RFCOMM channel open notifications
        rfcommNotification = IOBluetoothRFCOMMChannel.register(
            forChannelOpenNotifications: self,
            selector: #selector(rfcommChannelOpened(notification:channel:)),
            withChannelID: rfcommChannelID,
            direction: kIOBluetoothUserNotificationChannelDirectionIncoming
        )

        // 2. Publish SDP Service Record for Interlay
        publishSDPServiceRecord()

        isListening = (rfcommNotification != nil)
        statusText = isListening ? "Listening on RFCOMM channel \(rfcommChannelID)" : "Failed to bind RFCOMM"
        InterlayLog("[Bluetooth] \(statusText)")
    }

    private func stopListening() {
        if let notification = rfcommNotification {
            notification.unregister()
            rfcommNotification = nil
        }

        if let record = sdpServiceRecord {
            record.remove()
            sdpServiceRecord = nil
        }

        for fd in bridges.values { shutdown(fd, SHUT_RDWR) }
        bridges.removeAll()
        headers.removeAll()
        for channel in activeChannels {
            channel.close()
        }
        activeChannels.removeAll()
        connectedBluetoothAddresses.removeAll()

        isListening = false
    }

    private func publishSDPServiceRecord() {
        guard sdpServiceRecord == nil else { return }

        // UUID: d693aa08-843a-4bd7-a55b-25f973b66c34
        var uuid = UUID(uuidString: Self.interlayServiceUUIDString)!.uuid
        let uuidBytes = withUnsafeBytes(of: &uuid) { Array($0) }

        let dict: [String: Any] = [
            "0001 - ServiceClassIDList": [
                IOBluetoothSDPUUID(data: Data(uuidBytes))
            ],
            "0004 - ProtocolDescriptorList": [
                [IOBluetoothSDPUUID(uuid16: 0x0100)!], // L2CAP
                [IOBluetoothSDPUUID(uuid16: 0x0003)!, UInt8(rfcommChannelID)] // RFCOMM Channel
            ],
            "0100 - ServiceName*": "Interlay"
        ]

        if let record = IOBluetoothSDPServiceRecord.publishedServiceRecord(with: dict) {
            sdpServiceRecord = record
            InterlayLog("[Bluetooth] Published Interlay SDP service record.")
        } else {
            InterlayLog("[Bluetooth] Warning: Failed to publish SDP service record.")
        }
    }

    private func startPolling() {
        pollTimer?.invalidate()
        pollTimer = Timer.scheduledTimer(withTimeInterval: 15.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.refreshPairedDevices()
                self?.checkConnectedDevices()
            }
        }
    }

    private func checkConnectedDevices() {
        guard wantsToListen, isEnabled, authorization() == .allowedAlways else { return }
        var connected: Set<String> = []
        if let devices = IOBluetoothDevice.pairedDevices() as? [IOBluetoothDevice] {
            for device in devices {
                if device.isConnected(), let addr = device.addressString {
                    connected.insert(addr)
                }
            }
        }
        self.connectedBluetoothAddresses = connected
    }

    // MARK: - Incoming Connections

    @objc private func rfcommChannelOpened(notification: IOBluetoothUserNotification, channel: IOBluetoothRFCOMMChannel) {
        InterlayLog("[Bluetooth] Incoming RFCOMM channel opened from: \(channel.getDevice()?.nameOrAddress ?? "Unknown")")
        guard channel.getDevice()?.isPaired() == true else { channel.close(); return }
        let key = ObjectIdentifier(channel)
        headers[key] = Data()
        Task { [weak self, weak channel] in
            try? await Task.sleep(for: .seconds(10))
            if let channel, self?.headers.removeValue(forKey: key) != nil { channel.close() }
        }
        channel.setDelegate(self)
        activeChannels.append(channel)

        if let addr = channel.getDevice()?.addressString {
            connectedBluetoothAddresses.insert(addr)
        }
    }
}

extension BluetoothService: @preconcurrency CBCentralManagerDelegate {
    public func centralManagerDidUpdateState(_ central: CBCentralManager) {
        guard central === permissionManager else { return }
        let status = authorization()
        guard status != .notDetermined || central.state == .unsupported else { return }
        let waiters = permissionWaiters
        permissionWaiters.removeAll()
        central.delegate = nil
        permissionManager = nil
        restoreListener()
        for waiter in waiters { waiter.resume(returning: status == .allowedAlways) }
    }
}

// MARK: - IOBluetoothRFCOMMChannelDelegate

extension BluetoothService: IOBluetoothRFCOMMChannelDelegate {
    public func rfcommChannelOpenComplete(_ rfcommChannel: IOBluetoothRFCOMMChannel!, status error: IOReturn) {
        if error == kIOReturnSuccess {
            InterlayLog("[Bluetooth] RFCOMM channel ready: \(rfcommChannel.getID())")
        } else {
            InterlayLog("[Bluetooth] RFCOMM channel open failed: \(error)")
        }
    }

    public func rfcommChannelClosed(_ rfcommChannel: IOBluetoothRFCOMMChannel!) {
        InterlayLog("[Bluetooth] RFCOMM channel closed.")
        guard let rfcommChannel else { return }
        let key = ObjectIdentifier(rfcommChannel)
        headers[key] = nil
        if let fd = bridges.removeValue(forKey: key) { shutdown(fd, SHUT_RDWR) }
        activeChannels.removeAll { $0 == rfcommChannel }
        if let addr = rfcommChannel.getDevice()?.addressString {
            connectedBluetoothAddresses.remove(addr)
        }
    }

    public func rfcommChannelData(_ rfcommChannel: IOBluetoothRFCOMMChannel!, data dataPointer: UnsafeMutableRawPointer!, length dataLength: Int) {
        guard dataLength > 0, let dataPointer = dataPointer else { return }
        guard let channel = rfcommChannel else { return }
        let key = ObjectIdentifier(channel)
        var data = Data(bytes: dataPointer, count: dataLength)
        if var header = headers[key] {
            header.append(data)
            guard let newline = header.firstIndex(of: 10) else {
                if header.count > 512 { channel.close() } else { headers[key] = header }
                return
            }
            headers[key] = nil
            let fields = String(decoding: header.prefix(upTo: newline), as: UTF8.self).split(separator: " ")
            guard newline <= 512, fields.count == 2, fields[1] == DeviceIdentity.shared.deviceId,
                  let address = channel.getDevice()?.addressString else { channel.close(); return }
            let id = String(fields[0])
            let service = InterlayService.shared
            guard service.isRunning, service.trustStore.isTrusted(deviceId: id),
                  ConnectorRoute.preference(id).permits(.bluetooth, current: service.connectedDevices[id]?.route)
            else { channel.close(); return }
            var pair = [Int32](repeating: -1, count: 2)
            guard socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0 else { channel.close(); return }
            var yes: Int32 = 1
            for fd in pair {
                setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &yes, socklen_t(MemoryLayout<Int32>.size))
            }
            let fd = pair[1]
            bridges[key] = fd
            let connection = DeviceConnection(host: "127.0.0.1", port: 0, targetDeviceId: id, isOutgoing: true, bluetoothAddress: address)
            connection.attachBluetoothSocket(pair[0])
            connection.releaseRoute = { [weak self, weak channel] in
                if self?.bridges[key] == fd {
                    self?.bridges[key] = nil
                    shutdown(fd, SHUT_RDWR)
                    channel?.close()
                }
            }
            service.connectBridge(connection, id: id)
            pump(channel, fd: fd)
            data = Data(header.dropFirst(newline + 1))
        }
        guard !data.isEmpty, let fd = bridges[key] else { return }
        // Never block the main run loop or silently truncate a TLS record.
        let sent = data.withUnsafeBytes { send(fd, $0.baseAddress, $0.count, MSG_DONTWAIT) }
        if sent != data.count { channel.close() }
    }

    private func pump(_ channel: IOBluetoothRFCOMMChannel, fd: Int32) {
        let key = ObjectIdentifier(channel)
        let mtu = max(1, Int(channel.getMTU()))
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            var buffer = [UInt8](repeating: 0, count: mtu)
            while true {
                let count = read(fd, &buffer, mtu)
                if count < 0 && errno == EINTR { continue }
                guard count > 0 else { break }
                let status = buffer.withUnsafeMutableBytes { channel.writeSync($0.baseAddress!, length: UInt16(count)) }
                if status != kIOReturnSuccess { break }
            }
            DispatchQueue.main.async { [weak self] in
                if self?.bridges[key] == fd {
                    self?.bridges[key] = nil
                    channel.close()
                }
                close(fd)
            }
        }
    }
}
