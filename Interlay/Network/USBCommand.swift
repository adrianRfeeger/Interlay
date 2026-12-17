import Foundation

nonisolated enum USBCommand {
    static func run(_ path: String, _ args: [String]) async throws -> String {
        try await Task.detached { try execute(path, args) }.value
    }

    // Blocking variant for the dedicated outgoing file queue.
    static func execute(_ path: String, _ args: [String]) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = args
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        try process.run()
        let deadline = DispatchWorkItem { if process.isRunning { process.terminate() } }
        DispatchQueue.global().asyncAfter(deadline: .now() + 8, execute: deadline)
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        deadline.cancel()
        let output = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        guard process.terminationStatus == 0 else {
            throw ADBError.failed("ADB could not complete the USB operation. Check the cable and USB debugging.")
        }
        return output
    }
}

// Only map the standard KDE payload port range. Use ephemeral local ports so
// concurrent transfers never take ownership of an existing mapping.
nonisolated final class USBPayloadMapping: Sendable {
    let port: UInt16
    let remotePort: UInt16
    private let path: String
    private let prefix: [String]

    init(serial: String, remote: UInt16, reverse: Bool) throws {
        guard (PayloadPort.min...PayloadPort.max).contains(remote),
              let adb = ADBTransport.executable else { throw PayloadError.noPortAvailable }
        remotePort = remote
        path = adb
        prefix = ["-s", serial, reverse ? "reverse" : "forward"]
        let output = try USBCommand.execute(adb, prefix + ["tcp:0", "tcp:\(remote)"])
        guard let allocated = UInt16(output), allocated != 0 else { throw PayloadError.noPortAvailable }
        port = allocated
    }

    deinit {
        let args = prefix + ["--remove", "tcp:\(port)"]
        let executable = path
        Task.detached { _ = try? USBCommand.execute(executable, args) }
    }
}
