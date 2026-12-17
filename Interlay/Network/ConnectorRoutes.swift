import SwiftUI

enum ConnectorRoute: String, CaseIterable {
    case automatic = "Auto", network = "Wi-Fi", usb = "USB", bluetooth = "Bluetooth"

    func permits(_ route: Self, current: Self?) -> Bool {
        if self != .automatic { return route == self }
        // Keep a healthy session. A USB display can run alongside LAN control.
        return current == nil || route == current || (current == .bluetooth && route != .bluetooth)
    }

    static func preference(_ id: String) -> Self {
        Self(rawValue: UserDefaults.standard.string(forKey: "interlay.route." + id) ?? "") ?? .automatic
    }
}

struct ConnectorUSB {
    let serial: String
    let package: String
    let id: String
    let port: Int

    static func parse(_ reply: String, serial: String, package: String) -> Self? {
        guard let marker = reply.range(of: "data=\"Interlay/"),
              let end = reply[marker.upperBound...].firstIndex(of: "\"") else { return nil }
        let parts = reply[marker.upperBound..<end].split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 2, !parts[0].isEmpty, let port = Int(parts[1]), (1716...1764).contains(port) else { return nil }
        return Self(serial: serial, package: package, id: String(parts[0]), port: port)
    }

    static func endpoint(_ serial: String, id: String? = nil) async -> Self? {
        guard let adb = ADBTransport.executable else { return nil }
        for package in ["com.adrianfeeger.interlay.connector.debug", "com.adrianfeeger.interlay.connector"] {
            guard !Task.isCancelled else { return nil }
            let args = ["-s", serial, "shell", "am", "broadcast", "-n", package + "/org.kde.kdeconnect.UsbEndpointReceiver"]
            if let text = try? await USBCommand.run(adb, args),
               let candidate = parse(text, serial: serial, package: package), id == nil || id == candidate.id {
                return candidate
            }
        }
        return nil
    }
}

@MainActor @Observable final class ConnectorRoutes {
    static let shared = ConnectorRoutes()
    private(set) var messages: [String: String] = [:]
    private var pending = Set<String>()
    private var monitor: Task<Void, Never>?

    func start() {
        monitor?.cancel()
        monitor = Task {
            while !Task.isCancelled {
                let service = InterlayService.shared
                for id in service.trustStore.pairedDevices.keys {
                    let mode = ConnectorRoute.preference(id)
                    guard service.connectedDevices[id] == nil, !pending.contains(id),
                          mode == .usb || (mode == .automatic && remembered(id) != nil) else { continue }
                    await connectUSB(id)
                }
                try? await Task.sleep(for: .seconds(10))
            }
        }
    }

    func stop() { monitor?.cancel(); monitor = nil }

    private func remembered(_ id: String) -> String? {
        UserDefaults.standard.string(forKey: "display.usbReceiver." + id)
    }

    func choose(_ mode: ConnectorRoute, id: String) {
        let service = InterlayService.shared
        UserDefaults.standard.set(mode.rawValue, forKey: "interlay.route." + id)
        messages[id] = nil
        if let connection = service.connectedDevices[id], !mode.permits(connection.route, current: nil) {
            connection.disconnect()
        }
        switch mode {
        case .usb: Task { await connectUSB(id) }
        case .bluetooth:
            messages[id] = "Enable Bluetooth in Interlay Settings, then choose Connect via Bluetooth from the paired Mac’s menu on Android."
        case .network, .automatic:
            Task {
                try? await Task.sleep(for: .milliseconds(450))
                if service.connectedDevices[id] == nil { service.refreshDiscovery() }
            }
        }
    }

    func connectUSB(_ id: String) async {
        guard let adb = ADBTransport.executable else { messages[id] = "USB needs Android Platform Tools."; return }
        guard pending.insert(id).inserted else { return }
        defer { pending.remove(id) }
        let service = InterlayService.shared
        if service.connectedDevices[id]?.route == .usb { return }
        defer {
            if messages[id] == "Checking USB…" { messages[id] = nil }
        }
        messages[id] = "Checking USB…"
        let manager = VirtualDisplayManager.shared
        await manager.refreshUSBDevices()
        guard !manager.usbDevices.isEmpty else {
            messages[id] = manager.usbStatus
            return
        }
        for target in manager.usbDevices {
            guard case .usb(let serial, _) = target,
                  let peer = await ConnectorUSB.endpoint(serial, id: id) else { continue }
            let args = ["-s", serial, "forward", "tcp:0", "tcp:\(peer.port)"]
            guard let output = try? await USBCommand.run(adb, args),
                  let port = Int(output), (1...65535).contains(port) else { continue }
            let cleanup: () -> Void = {
                Task { _ = try? await USBCommand.run(adb, ["-s", serial, "forward", "--remove", "tcp:\(port)"]) }
            }
            guard !Task.isCancelled, service.isRunning,
                  ConnectorRoute.preference(id).permits(.usb, current: service.connectedDevices[id]?.route),
                  service.trustStore.isTrusted(deviceId: id) else { cleanup(); return }
            let conn = DeviceConnection(host: "127.0.0.1", port: port, targetDeviceId: id, isOutgoing: true, usbSerial: serial)
            conn.releaseRoute = cleanup
            service.connectBridge(conn, id: id)
            messages[id] = "Verifying USB connection…"
            return
        }
        messages[id] = "Open Interlay Connector and authorise USB debugging on the paired device."
    }

    func failed(_ id: String) {
        messages[id] = "Could not verify the connection. Check pairing and try again."
    }

    func connected(_ connection: DeviceConnection, id: String) {
        messages[id] = nil
        if let serial = connection.usbSerial {
            UserDefaults.standard.set(serial, forKey: "display.usbReceiver." + id)
        }
    }
}

struct ConnectionPicker: View {
    let device: DeviceViewModel
    @State private var showing = false
    @State private var mode = ConnectorRoute.automatic
    @ObservedObject private var bluetooth = BluetoothService.shared
    var body: some View {
        Button {
            mode = ConnectorRoute.preference(device.id)
            showing = true
        } label: {
            Label(device.isConnected ? device.transportName : "Connection", systemImage: "cable.connector")
                .font(.caption.weight(.medium)).padding(.horizontal, 7).padding(.vertical, 5)
                .background(.secondary.opacity(0.1), in: Capsule()).accessibilityLabel("Connection")
        }.help("Connection options").popover(isPresented: $showing) {
            VStack(alignment: .leading, spacing: 12) {
                Text("Connection").font(.headline)
                Picker("Connection", selection: $mode) {
                    ForEach(ConnectorRoute.allCases, id: \.self) { route in
                        Text(route.rawValue).tag(route).disabled(route == .bluetooth && !bluetooth.isListening)
                    }
                }.labelsHidden().pickerStyle(.segmented)
                .onChange(of: mode) { _, route in ConnectorRoutes.shared.choose(route, id: device.id) }
                if device.isConnected { Text("Connected via " + device.transportName) }
                if let message = ConnectorRoutes.shared.messages[device.id] { Text(message) }
                Text("Auto keeps the active connection and can use a remembered cable for display extension. Use USB or Wi-Fi for video and files. Bluetooth supports control messages only.")
                    .font(.callout).foregroundStyle(.secondary)
                if !bluetooth.isListening {
                    Text("To use Bluetooth, enable it in Settings and pair both devices in system settings.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                if mode == .usb && !device.isConnected {
                    Button("Retry USB") { Task { await ConnectorRoutes.shared.connectUSB(device.id) } }
                }
            }.frame(width: 330).fixedSize(horizontal: false, vertical: true).padding()
        }
    }
}
