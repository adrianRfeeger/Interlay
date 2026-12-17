//
//  SftpPlugin.swift
//  Interlay
//
//  Asks the phone to start KDE Connect's SFTP server and returns how to log
//  in. The phone answers `kdeconnect.sftp.request` (`startBrowsing`) with
//  `kdeconnect.sftp`: its address, port, user, a fresh password, and the
//  storage volumes it shares. It sends `serverRunning` alone when the plugin
//  starts and `errorMessage` when it can't share storage.
//

import Foundation

nonisolated public final class SftpPlugin: InterlayPlugin, @unchecked Sendable {
    public let supportedPacketTypes = ["kdeconnect.sftp"]

    public struct Credentials: Sendable {
        public let address: String
        public let port: UInt16
        public let user: String
        public let password: String
        /// Shared storage volumes: path and display name.
        public let volumes: [(path: String, name: String)]
    }

    public enum RequestError: LocalizedError {
        case notConnected
        case refused(String)
        case timedOut

        public var errorDescription: String? {
            switch self {
            case .notConnected: "The phone isn't connected."
            case .refused(let message): message
            case .timedOut: "The phone didn't start its file server. Check that KDE Connect's Filesystem expose plugin is on."
            }
        }
    }

    private let lock = NSLock()
    private var usbMappings: [String: USBPayloadMapping] = [:]
    private var connections: [String: DeviceConnection] = [:]
    private var waiters: [String: [UUID: CheckedContinuation<Credentials, Error>]] = [:]

    public init() {}

    public func onConnected(connection: DeviceConnection) {
        guard let id = connection.peerDeviceInfo?.deviceId else { return }
        lock.withLock { connections[id] = connection; usbMappings[id] = nil }
    }

    public func onDisconnected(connection: DeviceConnection) {
        guard let id = connection.peerDeviceInfo?.deviceId else { return }
        let pending = lock.withLock { () -> [CheckedContinuation<Credentials, Error>] in
            guard connections[id] === connection else { return [] }
            connections.removeValue(forKey: id)
            usbMappings[id] = nil
            return Array((waiters.removeValue(forKey: id) ?? [:]).values)
        }
        pending.forEach { $0.resume(throwing: RequestError.notConnected) }
    }

    public func handlePacket(connection: DeviceConnection, packet: NetworkPacket) {
        guard packet.type == "kdeconnect.sftp", let id = connection.peerDeviceInfo?.deviceId else { return }

        let result: Result<Credentials, Error>
        if let message = packet.string(for: "errorMessage") {
            result = .failure(RequestError.refused(message))
        } else if let password = packet.string(for: "password"), let user = packet.string(for: "user") {
            let port = UInt16(clamping: packet.int(for: "port"))
            let paths = (packet.body["multiPaths"]?.value as? [Any])?.compactMap { $0 as? String }
                ?? [packet.string(for: "path") ?? "/"]
            let names = (packet.body["pathNames"]?.value as? [Any])?.compactMap { $0 as? String } ?? []
            let volumes = paths.enumerated().map { index, path in
                (path: path, name: index < names.count ? names[index] : (path as NSString).lastPathComponent)
            }
            // Connect to the address this connection uses: the one the phone
            // reports may be on a network the Mac can't reach (e.g. over Tailscale).
            result = .success(Credentials(address: connection.host, port: port, user: user,
                                          password: password, volumes: volumes))
        } else {
            return // `serverRunning` status
        }

        let pending = lock.withLock { Array((waiters.removeValue(forKey: id) ?? [:]).values) }
        pending.forEach { $0.resume(with: result) }
    }

    /// Starts the phone's SFTP server and returns fresh login details.
    public func requestCredentials(deviceId: String) async throws -> Credentials {
        guard let connection = lock.withLock({ connections[deviceId] }) else { throw RequestError.notConnected }
        guard !connection.isViaBluetooth else { throw RequestError.refused("Use USB or Wi-Fi for phone storage.") }
        let token = UUID()
        let credentials: Credentials = try await withCheckedThrowingContinuation { continuation in
            let first = lock.withLock { () -> Bool in
                defer { waiters[deviceId, default: [:]][token] = continuation }
                return waiters[deviceId]?.isEmpty ?? true
            }
            if first {
                connection.send(packet: NetworkPacket(type: "kdeconnect.sftp.request", body: ["startBrowsing": true]))
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + 15) { [weak self] in
                guard let self else { return }
                lock.withLock { self.waiters[deviceId]?.removeValue(forKey: token) }?
                    .resume(throwing: RequestError.timedOut)
            }
        }
        guard let serial = connection.usbSerial else { return credentials }
        let mapping = try await Task.detached {
            try USBPayloadMapping(serial: serial, remote: credentials.port, reverse: false)
        }.value
        return try lock.withLock {
            guard connections[deviceId] === connection else { throw RequestError.notConnected }
            if usbMappings[deviceId]?.remotePort != credentials.port { usbMappings[deviceId] = mapping }
            return Credentials(address: "127.0.0.1", port: usbMappings[deviceId]?.port ?? mapping.port,
                               user: credentials.user, password: credentials.password, volumes: credentials.volumes)
        }
    }
}
