//
//  TrustStore.swift
//  Interlay
//

import Foundation
import Combine
import CryptoKit

public final class TrustStore: ObservableObject, @unchecked Sendable {
    public static let shared = TrustStore(storage: .current)

    @Published public private(set) var pairedDevices: [String: PairedDevice] = [:]

    private let userDefaultsKey = "interlay_paired_devices"
    private let lock = NSLock()

    private let storage: PairingStorage

    init(storage: PairingStorage) {
        self.storage = storage
        loadDevices()
    }

    private func loadDevices() {
        let stored = decode(key: userDefaultsKey) ?? []
        self.pairedDevices = Dictionary(stored.map { ($0.deviceId, $0) }, uniquingKeysWith: { _, latest in latest })
    }

    private func decode(key: String) -> [PairedDevice]? {
        guard let data = storage.defaults.data(forKey: key) else { return nil }
        do {
            let list = try JSONDecoder().decode([PairedDevice].self, from: data)
            return list.isEmpty ? nil : list
        } catch {
            // Never silently treat unreadable pairings as "none": that would let
            // the next save overwrite them. Keep the raw bytes for recovery.
            InterlayLog("[TrustStore] Could not read \(key): \(error)")
            storage.defaults.set(data, forKey: "\(key)_unreadable_backup")
            return nil
        }
    }

    private func saveDevices() {
        let list = Array(pairedDevices.values)
        if let data = try? JSONEncoder().encode(list) {
            storage.defaults.set(data, forKey: userDefaultsKey)
        }
    }

    public func isTrusted(deviceId: String) -> Bool {
        lock.withLock {
            pairedDevices[deviceId] != nil
        }
    }

    public func pairedDevice(for deviceId: String) -> PairedDevice? {
        lock.withLock {
            pairedDevices[deviceId]
        }
    }

    public func add(device: PairedDevice) {
        lock.withLock {
            self.pairedDevices[device.deviceId] = device
            self.saveDevices()
        }
        DispatchQueue.main.async {
            self.objectWillChange.send()
        }
    }

    /// Forgets a paired device. `reason` is logged so a lost pairing can always be traced.
    public func remove(deviceId: String, reason: String) {
        lock.withLock {
            let name = self.pairedDevices[deviceId]?.deviceName ?? "unknown"
            InterlayLog("[TrustStore] Removing \(name) (\(deviceId)): \(reason)")
            self.pairedDevices.removeValue(forKey: deviceId)
            self.saveDevices()
        }
        DispatchQueue.main.async {
            self.objectWillChange.send()
        }
    }

    public func updateLastSeen(deviceId: String) {
        lock.withLock {
            guard var device = self.pairedDevices[deviceId] else { return }
            device.lastSeenDate = Date()
            self.pairedDevices[deviceId] = device
            self.saveDevices()
        }
        DispatchQueue.main.async {
            self.objectWillChange.send()
        }
    }

    public func updateSettings(deviceId: String, clipboard: Bool, notifications: Bool) {
        lock.withLock {
            guard var device = self.pairedDevices[deviceId] else { return }
            device.isClipboardSyncEnabled = clipboard
            device.isNotificationSyncEnabled = notifications
            self.pairedDevices[deviceId] = device
            self.saveDevices()
        }
        DispatchQueue.main.async {
            self.objectWillChange.send()
        }
    }
}
