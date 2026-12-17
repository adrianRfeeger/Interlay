import Foundation
import Testing
@testable import Interlay

@MainActor
struct PairingStorageTests {
    @Test func testHostUsesAnIsolatedIdentityAndTrustStore() {
        #expect(PairingStorage.isTestHost)
        #expect(PairingStorage.current.defaults !== UserDefaults.standard)
        #expect(PairingStorage.current.library != FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask).first)
    }

    @Test func reinstallPreservesPeersAndLegacyAdvertisedID() throws {
        let session = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: session))
        let library = FileManager.default.temporaryDirectory.appendingPathComponent(session)
        defer {
            defaults.removePersistentDomain(forName: session)
            try? FileManager.default.removeItem(at: library)
        }
        let storage = PairingStorage(library: library, defaults: defaults)
        let original = DeviceIdentity(storage: storage)
        let directory = library.appendingPathComponent("Application Support/Interlay")
        let peer = PairedDevice(deviceId: "phone", deviceName: "Phone", deviceType: .phone, certificateFingerprint: "AA")
        TrustStore(storage: storage).add(device: peer)
        // Simulate an older installation with only the advertised ID in preferences.
        try FileManager.default.removeItem(at: directory.appendingPathComponent("device-id.json"))
        defaults.set("legacy-advertised-id", forKey: "interlay_device_id")
        #expect(DeviceIdentity(storage: storage).deviceId == "legacy-advertised-id")
        defaults.set("unrelated-id", forKey: "interlay_device_id")
        try FileManager.default.removeItem(at: directory.appendingPathComponent("identity.p12"))
        let restored = DeviceIdentity(storage: storage)
        #expect(restored.deviceId == "legacy-advertised-id")
        #expect(restored.certificateFingerprint == original.certificateFingerprint)
        #expect(TrustStore(storage: storage).pairedDevice(for: "phone")?.certificateFingerprint == "AA")
        try FileManager.default.removeItem(at: directory.appendingPathComponent("device-id.json"))
        defaults.removeObject(forKey: "interlay_device_id")
        #expect(DeviceIdentity(storage: storage).deviceId == original.deviceId)
    }
}
