import Foundation

final class AndroidMirrorPlugin: NearoPlugin, @unchecked Sendable {
    static let packetType = "kdeconnect.nearo.mirror"
    let supportedPacketTypes = [packetType]

    func onConnected(connection: DeviceConnection) {}
    func onDisconnected(connection: DeviceConnection) {
        Task { @MainActor in AndroidMirror.shared.disconnected(connection) }
    }

    func handlePacket(connection: DeviceConnection, packet: NetworkPacket) {
        guard connection.pairState == .paired, !connection.isViaBluetooth else { return }
        Task { @MainActor in AndroidMirror.shared.receive(packet, from: connection) }
    }
}
