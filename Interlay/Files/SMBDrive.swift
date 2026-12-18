import AppKit
import NetFS

nonisolated struct SMBShare: Sendable {
    let name: String
    let port: UInt16
    let user: String
    let readOnly: Bool

    init?(name: String, port: String, user: String, readOnly: Bool) {
        let account = user.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let port = UInt16(port), port == 445 || port >= 1024,
              !name.isEmpty, name == name.trimmingCharacters(in: .whitespacesAndNewlines), name != ".", name != "..", name.utf8.count <= 255,
              name.rangeOfCharacter(from: CharacterSet(charactersIn: "/\\:%?#").union(.controlCharacters)) == nil,
              !account.isEmpty, account.rangeOfCharacter(from: .controlCharacters) == nil,
              !["guest", "anonymous"].contains(account.lowercased().components(separatedBy: CharacterSet(charactersIn: "\\/;")).last ?? "") else { return nil }
        self.name = name
        self.port = port
        self.user = account
        self.readOnly = readOnly
    }

    func endpoint(host: String, forwarded: UInt16? = nil) -> URL? {
        var parts = URLComponents()
        parts.scheme = "smb"
        if forwarded != nil {
            parts.host = "127.0.0.1"
        } else {
            var address = in_addr()
            guard inet_pton(AF_INET, host, &address) == 1,
                  ![0,127].contains(address.s_addr.bigEndian >> 24),
                  address.s_addr.bigEndian >> 24 < 224 else { return nil }
            parts.host = host
        }
        parts.port = Int(forwarded ?? port)
        parts.path = "/" + name
        return parts.url
    }

    static func modernDialect(_ report: String) -> Bool {
        report.split(separator: "\n").contains { line in
            let fields = line.split(whereSeparator: \.isWhitespace)
            return fields.count == 2 && fields[0] == "SMB_VERSION" &&
                ["SMB_2.002", "SMB_2.1", "SMB_3.0", "SMB_3.0.2", "SMB_3.1.1"].contains(fields[1])
        }
    }

    func mount(url: URL, password: String, at point: URL) -> Bool {
        guard !password.isEmpty, let port = url.port else { return false }
        let session: NSMutableDictionary = ["UIOption": "NoUI", "ForceNewSession": true,
            "Guest": false, "AlternatePort": port, "AllowLoopback": url.host == "127.0.0.1"]
        let flags = MNT_NOSUID | MNT_NODEV | MNT_NOEXEC | (readOnly ? MNT_RDONLY : 0)
        let options: NSMutableDictionary = ["MountAtMountDir": true, "MountFlags": flags, "AlternatePort": port]
        guard NetFSMountURLSync(url as CFURL, point as CFURL, user as CFString, password as CFString,
                                session, options, nil) == 0 else { return false }
        var info = statfs()
        guard statfs(point.path, &info) == 0, !readOnly || info.f_flags & UInt32(MNT_RDONLY) != 0,
              let report = try? USBCommand.execute("/usr/bin/smbutil", ["statshares", "-m", point.path]) else { return false }
        return Self.modernDialect(report)
    }
}

@Observable @MainActor
final class SMBDrive {
    static let shared = SMBDrive()
    private(set) var owner: String?
    private(set) var busy = false
    private(set) var failedFor: String?
    private(set) var ready = false
    private var peer: DeviceConnection?
    private var point: URL?
    private var forward: (adb: String, serial: String, port: UInt16, remote: UInt16)?
    private var revoked = false

    func connect(id: String, share: SMBShare, password: String) async {
        guard owner == nil else { return }
        guard let connection = InterlayService.shared.connection(for: id),
              connection.pairState == .paired, connection.peerDeviceInfo?.deviceId == id,
              !connection.isViaBluetooth, !connection.isDisconnected, !password.isEmpty else {
            failedFor = id
            return
        }
        owner = id
        failedFor = nil
        busy = true
        peer = connection
        revoked = false
        let folder = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("Interlay-SMB-" + UUID().uuidString)
        point = folder
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false,
                                                    attributes: [.posixPermissions: 0o700])
            if let serial = connection.usbSerial {
                guard let adb = ADBTransport.executable else { throw ADBError.notInstalled }
                let port = try await USBCommand.run(adb, ["-s", serial, "forward", "tcp:0", "tcp:\(share.port)"])
                guard let local = UInt16(port), local > 0 else { throw CocoaError(.fileReadUnknown) }
                forward = (adb, serial, local, share.port)
            }
            guard !revoked, !connection.isDisconnected, connection.pairState == .paired,
                  InterlayService.shared.connection(for: id) === connection,
                  let url = share.endpoint(host: connection.host, forwarded: forward?.port) else {
                throw CocoaError(.fileReadUnknown)
            }
            let valid = await Task.detached { share.mount(url: url, password: password, at: folder) }.value
            guard valid, !revoked, !connection.isDisconnected, connection.pairState == .paired,
                  InterlayService.shared.connection(for: id) === connection, PhoneMount.isMounted(folder) else {
                throw CocoaError(.fileReadUnknown)
            }
            ready = true
            busy = false
            open()
        } catch {
            failedFor = id
            busy = false
            await eject()
        }
    }

    func open() {
        if ready, let point, PhoneMount.isMounted(point) { NSWorkspace.shared.open(point) }
    }

    func disconnected(_ connection: DeviceConnection) {
        guard peer === connection else { return }
        revoked = true
        ready = false
        Task { if peer === connection { await eject() } }
    }

    func checkFinder() {
        guard !busy, let point else { return }
        if revoked || !PhoneMount.isMounted(point) {
            Task { if self.point == point { await eject() } }
        }
    }

    func eject() async {
        guard !busy, let point else { return }
        busy = true
        if PhoneMount.isMounted(point) {
            let result = await Task.detached { Darwin.unmount(point.path, 0) }.value
            if result != 0 && PhoneMount.isMounted(point) {
                failedFor = owner
                busy = false
                return
            }
        }
        ready = false
        PhoneMount.removeMountPoint(point)
        if let forward {
            // A restarted ADB daemon may have reassigned our local port.
            let list = try? await USBCommand.run(forward.adb, ["forward", "--list"])
            let local = "tcp:\(forward.port)"
            if list?.split(separator: "\n").contains(where: {
                let columns = $0.split(whereSeparator: \.isWhitespace)
                return columns.count == 3 && columns[0] == forward.serial && columns[1] == local &&
                    columns[2] == "tcp:\(forward.remote)"
            }) == true {
                _ = try? await USBCommand.run(forward.adb, ["-s", forward.serial, "forward", "--remove", local])
            }
        }
        forward = nil
        self.point = nil
        peer = nil
        owner = nil
        busy = false
    }

    func quit() async -> Bool {
        revoked = true
        while busy { try? await Task.sleep(for: .milliseconds(100)) }
        await eject()
        return owner == nil
    }
}
