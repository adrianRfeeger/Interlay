//
//  MousepadPlugin.swift
//  Interlay
//
//  Remote input plugin for touchpad, clicks, scrolling, and keyboard input.
//

import Foundation

public final class MousepadPlugin: InterlayPlugin, @unchecked Sendable {
    static let edgeKeyboard = "interlay.pointer.keyboard"
    static let edgeReady = "interlay.pointer.ready"
    static let edgeReturn = "interlay.pointer.return"
    public static let requestType = "kdeconnect.mousepad.request"
    public static let keyboardStateType = "kdeconnect.mousepad.keyboardstate"
    public static let echoType = "kdeconnect.mousepad.echo"

    static func request(body: [String: Any]) -> NetworkPacket {
        var fields = body
        // Android reads an absent specialKey as -1 and skips ordinary text input.
        if fields["key"] != nil && fields["specialKey"] == nil { fields["specialKey"] = 0 }
        let dedicated = fields.removeValue(forKey: "interlayUseEdgeKeyboard") as? Bool == true
        return NetworkPacket(type: dedicated ? edgeKeyboard : requestType, body: fields)
    }

    public var supportedPacketTypes: [String] {
        [Self.requestType, Self.edgeReturn, Self.edgeReady]
    }

    private let textFocus = RemoteTextFocus()
    private var watchers: [ObjectIdentifier: (DeviceConnection, String)] = [:]

    public init() {
        textFocus.onChange = { [weak self] token in
            guard let self else { return }
            for (connection, session) in watchers.values {
                sendFocus(token, session: session, to: connection)
            }
        }
    }

    private func sendFocus(_ token: String, session: String, to connection: DeviceConnection) {
        connection.send(packet: NetworkPacket(type: Self.keyboardStateType, body: [
            "state": true, "interlayFocusToken": token, "interlaySession": session
        ]))
    }

    public func onConnected(connection: DeviceConnection) {
        // Announce that we support keyboard input
        let packet = NetworkPacket(
            type: Self.keyboardStateType,
            body: ["state": true, "interlayFocusSupport": true, "interlayInputPlatform": "macos"]
        )
        connection.send(packet: packet)
        InterlayLog("[MousepadPlugin] Sent keyboardstate {state: true} to \(connection.peerDeviceInfo?.deviceName ?? "device")")
    }

    public func onDisconnected(connection: DeviceConnection) {
        watchers.removeValue(forKey: ObjectIdentifier(connection))
        if watchers.isEmpty { textFocus.stop() }
    }

    public func handlePacket(connection: DeviceConnection, packet: NetworkPacket) {
        if packet.type == Self.edgeReturn || packet.type == Self.edgeReady {
            guard connection.pairState == .paired, let id = connection.peerDeviceInfo?.deviceId else { return }
            Task { @MainActor in EdgeSession.shared.receive(packet, from: id) }
            return
        }
        guard packet.type == Self.requestType else { return }

        if packet.has("interlayWatchTextFocus") {
            guard let session = packet.string(for: "interlaySession"), !session.isEmpty else { return }
            let id = ObjectIdentifier(connection)
            if packet.bool(for: "interlayWatchTextFocus") {
                textFocus.start()
                watchers[id] = (connection, session)
                sendFocus(textFocus.token, session: session, to: connection)
            } else if watchers[id]?.1 == session {
                onDisconnected(connection: connection)
            }
            return
        }

        // Synthesize input event
        InputSynthesizer.shared.handlePacket(packet)

        // Send ack if requested
        if packet.bool(for: "sendAck") == true {
            let echo = NetworkPacket(
                type: Self.echoType,
                body: ["isAck": AnyCodable(true)]
            )
            connection.send(packet: echo)
        }
    }
}
