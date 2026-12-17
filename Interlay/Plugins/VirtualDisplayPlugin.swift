import Foundation

public final class VirtualDisplayPlugin: InterlayPlugin, @unchecked Sendable {
    public static let packetType = "kdeconnect.interlay.display"
    public let supportedPacketTypes = [packetType]

    public init() {}

    public func onConnected(connection: DeviceConnection) {}
    public func onDisconnected(connection: DeviceConnection) {}

    public func handlePacket(connection: DeviceConnection, packet: NetworkPacket) {
        guard connection.pairState == .paired, connection.route == .network,
              let id = connection.peerDeviceInfo?.deviceId,
              let action = packet.string(for: "action") else { return }
        let token = packet.string(for: "token")
        Task { @MainActor in
            VirtualDisplayManager.shared.handleSignal(from: id, action: action, token: token)
        }
    }
}
