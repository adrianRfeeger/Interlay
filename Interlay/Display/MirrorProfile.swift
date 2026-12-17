import SwiftUI

struct MirrorProfile: Codable, Equatable {
    enum Codec: String, CaseIterable, Codable {
        case auto, h264

        var title: LocalizedStringKey {
            switch self {
            case .auto: "Automatic (Prefer HEVC)"
            case .h264: "H.264"
            }
        }
    }

    enum RemoteControl: String, CaseIterable, Codable {
        case viewOnly, manual, automatic

        var title: LocalizedStringKey {
            switch self {
            case .viewOnly: "View Only"
            case .manual: "Request Manually"
            case .automatic: "Request When Mirroring Starts"
            }
        }
    }

    static let resolutions = [960, 1280, 1600, 1920]
    static let frameRates = [15, 24, 30]
    var codec: Codec = .auto
    var maxPixels = 1280
    var frameRate = 30
    var remoteControl: RemoteControl = .manual

    static func load(for id: String) -> Self {
        guard let data = UserDefaults.standard.data(forKey: key(for: id)),
              let profile = try? JSONDecoder().decode(Self.self, from: data),
              resolutions.contains(profile.maxPixels), frameRates.contains(profile.frameRate) else { return Self() }
        return profile
    }

    func save(for id: String) {
        if let data = try? JSONEncoder().encode(self) {
            UserDefaults.standard.set(data, forKey: Self.key(for: id))
        }
    }

    private static func key(for id: String) -> String { "display.mirrorProfile." + id }
}
