import Foundation

public final class VirtualDisplayPlugin: InterlayPlugin, @unchecked Sendable {
    public static let packetType = "kdeconnect.interlay.display"
    public let supportedPacketTypes = [packetType]

    public init() {}

    public func onConnected(connection: DeviceConnection) {
        guard connection.pairState == .paired, let id = connection.peerDeviceInfo?.deviceId else { return }
        Task { @MainActor in
            ScreenAwakeManager.shared.onDeviceConnected(id)
        }
    }

    public func onDisconnected(connection: DeviceConnection) {
        guard let id = connection.peerDeviceInfo?.deviceId else { return }
        Task { @MainActor in
            ScreenAwakeManager.shared.onDeviceDisconnected(id)
        }
    }

    public func handlePacket(connection: DeviceConnection, packet: NetworkPacket) {
        guard connection.pairState == .paired,
              let id = connection.peerDeviceInfo?.deviceId,
              let action = packet.string(for: "action") else { return }
        if action == "keepAwakeState" {
            let remoteState = packet.string(for: "state") ?? "off"
            Task { @MainActor in
                ScreenAwakeManager.shared.handleRemoteState(from: id, remoteState: remoteState)
            }
            return
        }
        guard connection.route == .network else { return }
        let token = packet.string(for: "token")
        Task { @MainActor in
            VirtualDisplayManager.shared.handleSignal(from: id, action: action, token: token)
        }
    }
}
