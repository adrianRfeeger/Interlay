//
//  InterlayLog.swift
//  Interlay
//

import Foundation
import os.log

private let logFileURL: URL = {
    let libraryURL = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask).first
        ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library", isDirectory: true)
    return libraryURL
        .appendingPathComponent("Logs", isDirectory: true)
        .appendingPathComponent("Interlay", isDirectory: true)
        .appendingPathComponent("interlay.log", isDirectory: false)
}()
private let logQueue = DispatchQueue(label: "com.adrianfeeger.interlay.log", qos: .utility)
private let dateFormatter: ISO8601DateFormatter = {
    let formatter = ISO8601DateFormatter()
    formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    return formatter
}()

nonisolated enum InterlayLogStore {
    static func prepareLogFile(at fileURL: URL, fileManager: FileManager = .default) -> Bool {
        let dirURL = fileURL.deletingLastPathComponent()
        do {
            try fileManager.createDirectory(
                at: dirURL,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            try fileManager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dirURL.path)
        } catch {
            return false
        }

        if !fileManager.fileExists(atPath: fileURL.path) {
            return fileManager.createFile(
                atPath: fileURL.path,
                contents: nil,
                attributes: [.posixPermissions: 0o600]
            )
        }

        try? fileManager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
        return true
    }
}

nonisolated public func InterlayLog(_ message: String) {
    let timestamp = dateFormatter.string(from: Date())
    let formatted = "[\(timestamp)] \(message)\n"
    print(formatted, terminator: "")

    logQueue.async {
        guard let data = formatted.data(using: .utf8),
              InterlayLogStore.prepareLogFile(at: logFileURL) else { return }
        if let handle = try? FileHandle(forWritingTo: logFileURL) {
            handle.seekToEndOfFile()
            handle.write(data)
            try? handle.close()
        }
    }
}
