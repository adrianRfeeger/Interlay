import Foundation

/// Public version 1 response. Keep the private widget pasteboard format independent.
struct StatusResponse: Encodable {
    struct Device: Encodable {
        let id: String
        let name: String
        let connected: Bool
        let batteryPercent: Int?
        let charging: Bool
    }

    let version = 1
    let primaryDeviceId: String?
    let devices: [Device]

    init(snapshot: DeviceWidgetSnapshot?) {
        primaryDeviceId = snapshot?.device(pinnedTo: nil)?.id
        devices = (snapshot?.devices ?? []).map { device in
            let battery = device.battery.flatMap { (0...100).contains($0) ? $0 : nil }
            return Device(id: device.id, name: device.name, connected: device.connected,
                          batteryPercent: device.connected ? battery : nil,
                          charging: device.connected && device.charging)
        }
    }
}

let usage = "Usage: interlay widget-status --json\n"
let arguments = Array(CommandLine.arguments.dropFirst())
if arguments == ["--help"] || arguments == ["-h"] {
    print(usage, terminator: "")
    exit(EXIT_SUCCESS)
}
guard arguments == ["widget-status", "--json"] else {
    FileHandle.standardError.write(Data(usage.utf8))
    exit(EX_USAGE)
}

let encoder = JSONEncoder()
encoder.outputFormatting = [.sortedKeys]
var output = try encoder.encode(StatusResponse(snapshot: DeviceWidgetSnapshot.read()))
output.append(0x0A)
try FileHandle.standardOutput.write(contentsOf: output)
