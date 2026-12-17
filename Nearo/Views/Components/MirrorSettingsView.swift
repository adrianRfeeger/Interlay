import SwiftUI

struct MirrorSettingsView: View {
    let device: DeviceViewModel
    @State private var mirror = AndroidMirror.shared
    @State private var display = VirtualDisplayManager.shared
    @State private var profile: MirrorProfile
    @Environment(\.openWindow) private var openWindow

    init(device: DeviceViewModel) {
        self.device = device
        _profile = State(initialValue: MirrorProfile.load(for: device.id))
    }

    var body: some View {
        Form {
            Section("Android Mirroring") {
                LabeledContent("Device", value: device.name)
                if mirror.blocksExtension && mirror.deviceID == device.id {
                    if let codec = mirror.videoCodec {
                        LabeledContent("Current Codec", value: codec == "hevc" ? "HEVC (H.265)" : "H.264")
                    }
                    Button("Stop Mirroring", role: .destructive) { mirror.stop() }
                        .disabled(mirror.stopping)
                } else if display.isActive {
                    Text("Stop Extend Mac Display before mirroring Android.")
                        .foregroundStyle(.secondary)
                } else if device.isConnected && device.isViaBluetooth {
                    Text("Use USB or Wi-Fi for screen mirroring.")
                        .foregroundStyle(.secondary)
                } else if AndroidMirror.supports(device.id) {
                    Button("Mirror Android Screen") {
                        if mirror.start(device.id) {
                            openWindow(id: "android-mirror", value: device.id)
                        }
                    }
                    .disabled(mirror.blocksExtension)
                } else {
                    Text("Connect a paired Android device with Interlay mirroring support to start.")
                        .foregroundStyle(.secondary)
                }
            }

            Section("Video Quality") {
                Picker("Video Codec", selection: $profile.codec) {
                    ForEach(MirrorProfile.Codec.allCases, id: \.self) { codec in
                        Text(codec.title).tag(codec)
                    }
                }
                Picker("Maximum Resolution", selection: $profile.maxPixels) {
                    ForEach(MirrorProfile.resolutions, id: \.self) { pixels in
                        Text("\(pixels.formatted()) px").tag(pixels)
                    }
                }
                Picker("Target Frame Rate", selection: $profile.frameRate) {
                    ForEach(MirrorProfile.frameRates, id: \.self) { fps in
                        Text("\(fps) fps").tag(fps)
                    }
                }
                Text("Resolution limits the longer side of the Android screen. Video settings apply the next time you start mirroring.")
                    .font(.caption).foregroundStyle(.secondary)
            }

            Section("Remote Control") {
                Picker("Control Mode", selection: $profile.remoteControl) {
                    ForEach(MirrorProfile.RemoteControl.allCases, id: \.self) { mode in
                        Text(mode.title).tag(mode)
                    }
                }
                Text("Android asks for screen-sharing permission each time. Manage remembered control approval in KDE Connect on the Android device.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .padding()
        .onChange(of: profile) { _, updated in
            updated.save(for: device.id)
            mirror.applyControlMode(updated.remoteControl, for: device.id)
        }
    }
}
