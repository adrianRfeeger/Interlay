import Foundation

struct DisplayProfile: Codable, Equatable {
    var width = 1920
    var height = 1080
    var hiDPI = false
    var codec: DisplayVideoCodec = .h264
    var automaticBitrate = true
    var manualBitrateMbps = 24
    var forwardAudio = false
    var touchEnabled = false

    static func load(_ key: String) -> DisplayProfile? {
        guard let data = UserDefaults.standard.data(forKey: key),
              let profile = try? JSONDecoder().decode(Self.self, from: data),
              VirtualDisplayConfig.presets.contains(where: { $0.width == profile.width && $0.height == profile.height }),
              (4...48).contains(profile.manualBitrateMbps) else { return nil }
        return profile
    }

    func save(_ key: String) {
        guard let data = try? JSONEncoder().encode(self) else { return }
        UserDefaults.standard.set(data, forKey: key)
    }
}
