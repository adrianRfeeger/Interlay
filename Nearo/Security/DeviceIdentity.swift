//
//  DeviceIdentity.swift
//  Nearo
//

import Foundation
import Security
import Network
import CryptoKit

public final class DeviceIdentity: @unchecked Sendable {
    public static let shared = DeviceIdentity(storage: .current)

    public let deviceId: String
    public var deviceName: String
    public let certificateFingerprint: String
    public let certificatePEM: String
    public let secIdentity: SecIdentity
    public let secCertificate: SecCertificate

    /// TCP port we advertise in identity packets. Updated by the listener once it
    /// has bound, since 1716 may be taken and it then walks up to 1764.
    public var advertisedTCPPort: Int {
        get { portLock.withLock { tcpPort } }
        set { portLock.withLock { tcpPort = newValue } }
    }
    private let portLock = NSLock()
    private var tcpPort = 1716

    /// PKCS#12 passwords used by builds before 1.3. Only tried so an existing
    /// identity can be re-wrapped with a per-install passphrase.
    private static let legacyPassphrases = ["kdeconnect"]

    private struct Paths {
        let directory: URL
        let p12: URL
        let cert: URL
        let key: URL
        let passphrase: URL

        init(directory: URL) {
            self.directory = directory
            p12 = directory.appendingPathComponent("identity.p12")
            cert = directory.appendingPathComponent("certificate.pem")
            key = directory.appendingPathComponent("key.pem")
            passphrase = directory.appendingPathComponent("identity.pass")
        }

        var all: [URL] { [p12, cert, key, passphrase] }
    }

    private struct StoredID: Codable, Equatable {
        let fingerprint: String
        let id: String
    }

    init(storage: PairingStorage) {
        let fm = FileManager.default
        let appSupportRoot = storage.library.appendingPathComponent("Application Support", isDirectory: true)
        let paths = Paths(directory: appSupportRoot.appendingPathComponent("Nearo", isDirectory: true))

        try? fm.createDirectory(at: paths.directory, withIntermediateDirectories: true)
        try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: paths.directory.path)

        // Migration from previous KDEConnect installation if available
        let oldAppSupport = appSupportRoot.appendingPathComponent("KDEConnect", isDirectory: true)
        let oldCertURL = oldAppSupport.appendingPathComponent("certificate.pem")
        let oldKeyURL = oldAppSupport.appendingPathComponent("key.pem")

        let libraryDir = storage.library
        let kdePrefDir = libraryDir.appendingPathComponent("Preferences/kdeconnect", isDirectory: true)
        let kdeCertURL = kdePrefDir.appendingPathComponent("certificate.pem")
        let kdeKeyURL = kdePrefDir.appendingPathComponent("privateKey.pem")
        let kdeConfigURL = kdePrefDir.appendingPathComponent("config")

        if !fm.fileExists(atPath: paths.key.path) && !fm.fileExists(atPath: paths.p12.path) {
            if fm.fileExists(atPath: kdeKeyURL.path), fm.fileExists(atPath: kdeCertURL.path) {
                try? fm.copyItem(at: kdeCertURL, to: paths.cert)
                try? fm.copyItem(at: kdeKeyURL, to: paths.key)
                let passphrase = Self.storedOrNewPassphrase(paths: paths)
                Self.exportPKCS12(paths: paths, passphrase: passphrase)
                
                // Extract commonName as deviceId
                if let pem = try? String(contentsOf: kdeCertURL, encoding: .utf8) {
                    let b64 = pem.replacingOccurrences(of: "-----BEGIN CERTIFICATE-----", with: "")
                        .replacingOccurrences(of: "-----END CERTIFICATE-----", with: "")
                        .components(separatedBy: .whitespacesAndNewlines)
                        .joined()
                    if let der = Data(base64Encoded: b64),
                       let cert = SecCertificateCreateWithData(nil, der as CFData) {
                        var commonName: CFString?
                        SecCertificateCopyCommonName(cert, &commonName)
                        if let cn = commonName as String?, !cn.isEmpty {
                            storage.defaults.set(cn, forKey: "nearo_device_id")
                        }
                    }
                }
                
                // Extract deviceName from config
                if let configStr = try? String(contentsOf: kdeConfigURL, encoding: .utf8) {
                    for line in configStr.components(separatedBy: .newlines) {
                        if line.hasPrefix("name=") {
                            let nameVal = String(line.dropFirst(5)).trimmingCharacters(in: .whitespacesAndNewlines)
                            if !nameVal.isEmpty {
                                storage.defaults.set(nameVal, forKey: "nearo_device_name")
                            }
                        }
                    }
                }
            } else if fm.fileExists(atPath: oldKeyURL.path), fm.fileExists(atPath: oldCertURL.path) {
                try? fm.copyItem(at: oldCertURL, to: paths.cert)
                try? fm.copyItem(at: oldKeyURL, to: paths.key)
                Self.exportPKCS12(paths: paths, passphrase: Self.storedOrNewPassphrase(paths: paths))
                if let oldId = storage.defaults.string(forKey: "kdeconnect_device_id") {
                    storage.defaults.set(oldId, forKey: "nearo_device_id")
                }
            }
        }

        var id = storage.defaults.string(forKey: "nearo_device_id")
            ?? storage.defaults.string(forKey: "kdeconnect_device_id")
        let name = storage.defaults.string(forKey: "nearo_device_name")
            ?? storage.defaults.string(forKey: "kdeconnect_device_name")
            ?? Host.current().localizedName ?? "Mac"

        // Remove any legacy on-disk keychain that caused password prompts
        try? fm.removeItem(at: paths.directory.appendingPathComponent("nearo.keychain-db"))

        var identity = Self.importIdentity(paths: paths)
        if identity == nil, fm.fileExists(atPath: paths.cert.path), fm.fileExists(atPath: paths.key.path) {
            // A missing container or password does not invalidate the certificate and private key.
            Self.exportPKCS12(paths: paths, passphrase: Self.storedOrNewPassphrase(paths: paths))
            identity = Self.importIdentity(paths: paths)
        }
        if identity == nil {
            Self.quarantine(paths: paths)
            id = Self.generateIdentity(paths: paths)
            identity = Self.importIdentity(paths: paths)
        }

        guard let identity else {
            fatalError("Interlay could not create a TLS identity. Check that /usr/bin/openssl exists and ~/Library/Application Support/Nearo is writable.")
        }

        var certRef: SecCertificate?
        guard SecIdentityCopyCertificate(identity, &certRef) == errSecSuccess, let certRef else {
            fatalError("Interlay identity has no certificate")
        }

        let fingerprint = SocketTLS.fingerprint(of: certRef).uppercased()
        let idFile = paths.directory.appendingPathComponent("device-id.json")
        let saved = (try? Data(contentsOf: idFile)).flatMap { try? JSONDecoder().decode(StoredID.self, from: $0) }
        var commonName: CFString?
        SecCertificateCopyCommonName(certRef, &commonName)
        // Existing installations can advertise a legacy ID different from their certificate CN.
        // Preserve it on migration, then bind it to this identity across preference resets.
        let stableID = [saved?.fingerprint == fingerprint ? saved?.id : nil, id, commonName as String?]
            .compactMap { $0 }.first { !$0.isEmpty }
        guard let stableID else { fatalError("Interlay's TLS certificate has no device identifier") }
        let record = StoredID(fingerprint: fingerprint, id: stableID)
        if saved != record {
            do { try JSONEncoder().encode(record).write(to: idFile, options: .atomic) }
            catch { NearoLog("[DeviceIdentity] Could not persist device ID: \(error.localizedDescription)") }
        }
        if storage.defaults.string(forKey: "nearo_device_id") != stableID {
            storage.defaults.set(stableID, forKey: "nearo_device_id")
        }
        self.deviceId = stableID
        self.deviceName = name
        self.secIdentity = identity
        self.secCertificate = certRef
        self.certificatePEM = (try? String(contentsOf: paths.cert, encoding: .utf8)) ?? ""
        self.certificateFingerprint = fingerprint
    }

    // MARK: - Identity storage

    /// Imports the PKCS#12 bundle, upgrading a legacy fixed-password bundle to
    /// the per-install passphrase on the way. Returns nil if nothing works.
    private static func importIdentity(paths: Paths) -> SecIdentity? {
        guard let p12Data = try? Data(contentsOf: paths.p12) else { return nil }

        let stored = try? String(contentsOf: paths.passphrase, encoding: .utf8)
        let candidates = [stored].compactMap { $0 } + legacyPassphrases

        for passphrase in candidates {
            guard let identity = importPKCS12(p12Data, passphrase: passphrase) else { continue }

            if passphrase != stored {
                // Re-wrap with a random passphrase so the bundle is no longer
                // protected by a password shared by every install.
                let fresh = newPassphrase()
                if FileManager.default.fileExists(atPath: paths.key.path) {
                    exportPKCS12(paths: paths, passphrase: fresh)
                    if importPKCS12((try? Data(contentsOf: paths.p12)) ?? Data(), passphrase: fresh) != nil {
                        writePassphrase(fresh, paths: paths)
                    } else {
                        // Re-wrap failed; put the working bundle back untouched.
                        try? p12Data.write(to: paths.p12, options: .atomic)
                    }
                }
            }
            return identity
        }
        return nil
    }

    private static func importPKCS12(_ data: Data, passphrase: String) -> SecIdentity? {
        // Memory-only: the identity never touches the login keychain. Keys there
        // cost ~10s on their first signature in each process (securityd ACL work)
        // and ~90ms after, which stalled every TLS handshake and could push the
        // first connection past its timeout. In memory a signature takes well
        // under a millisecond, and there is nothing for macOS to prompt about.
        let options: [CFString: Any] = [
            kSecImportExportPassphrase: passphrase,
            kSecImportToMemoryOnly: true
        ]

        var items: CFArray?
        guard SecPKCS12Import(data as CFData, options as CFDictionary, &items) == errSecSuccess,
              let first = (items as? [[String: Any]])?.first,
              let value = first[kSecImportItemIdentity as String] else { return nil }
        let identity = value as! SecIdentity

        var privateKey: SecKey?
        guard SecIdentityCopyPrivateKey(identity, &privateKey) == errSecSuccess, privateKey != nil else { return nil }
        return identity
    }

    /// Creates a fresh key, certificate and bundle, and returns the new device ID.
    private static func generateIdentity(paths: Paths) -> String {
        let newId = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        let passphrase = newPassphrase()

        runOpenSSL("""
        openssl ecparam -name prime256v1 -genkey -noout -out "$KEY" && \
        chmod 600 "$KEY" && \
        openssl req -new -x509 -key "$KEY" -out "$CERT" -days 3650 -subj "/CN=\(newId)/O=KDE/OU=KDE Connect" && \
        openssl pkcs12 -export -in "$CERT" -inkey "$KEY" -out "$P12" -passout env:NEARO_P12_PASS
        """, paths: paths, passphrase: passphrase)

        writePassphrase(passphrase, paths: paths)
        restrictPermissions(paths: paths)
        return newId
    }

    private static func exportPKCS12(paths: Paths, passphrase: String) {
        runOpenSSL(
            #"openssl pkcs12 -export -in "$CERT" -inkey "$KEY" -out "$P12" -passout env:NEARO_P12_PASS"#,
            paths: paths,
            passphrase: passphrase
        )
        restrictPermissions(paths: paths)
    }

    /// Runs an openssl script with paths and the passphrase passed through the
    /// environment, so neither appears in the process list.
    private static func runOpenSSL(_ script: String, paths: Paths, passphrase: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", script]
        process.environment = [
            "PATH": "/usr/bin:/bin",
            "KEY": paths.key.path,
            "CERT": paths.cert.path,
            "P12": paths.p12.path,
            "NEARO_P12_PASS": passphrase
        ]
        do {
            try process.run()
            process.waitUntilExit()
        } catch {
            NearoLog("[DeviceIdentity] openssl failed to launch: \(error)")
        }
    }

    private static func storedOrNewPassphrase(paths: Paths) -> String {
        if let stored = try? String(contentsOf: paths.passphrase, encoding: .utf8), !stored.isEmpty {
            return stored
        }
        let fresh = newPassphrase()
        writePassphrase(fresh, paths: paths)
        return fresh
    }

    private static func newPassphrase() -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        return Data(bytes).base64EncodedString()
    }

    private static func writePassphrase(_ passphrase: String, paths: Paths) {
        try? Data(passphrase.utf8).write(to: paths.passphrase, options: .atomic)
        restrictPermissions(paths: paths)
    }

    private static func restrictPermissions(paths: Paths) {
        for url in paths.all where FileManager.default.fileExists(atPath: url.path) {
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        }
    }

    private static func quarantine(paths: Paths) {
        let stamp = Int(Date().timeIntervalSince1970)
        for url in paths.all where FileManager.default.fileExists(atPath: url.path) {
            let aside = url.deletingLastPathComponent().appendingPathComponent("\(url.lastPathComponent).broken-\(stamp)")
            try? FileManager.default.moveItem(at: url, to: aside)
        }
    }

    public func createSecIdentityProtocol() -> sec_identity_t? {
        sec_identity_create(secIdentity)
    }

    public func toDeviceInfo(tcpPort: Int? = nil) -> DeviceInfo {
        DeviceInfo(
            deviceId: deviceId,
            deviceName: deviceName,
            deviceType: .laptop,
            protocolVersion: NetworkPacket.protocolVersion,
            incomingCapabilities: DeviceInfo.defaultIncomingCapabilities,
            outgoingCapabilities: DeviceInfo.defaultOutgoingCapabilities,
            tcpPort: tcpPort ?? advertisedTCPPort
        )
    }
}

