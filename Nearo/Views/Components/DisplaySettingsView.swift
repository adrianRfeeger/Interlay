import ApplicationServices
import SwiftUI

struct DisplaySessionView: View {
    let pairedTarget: VirtualDisplayManager.Target?
    @State private var manager = VirtualDisplayManager.shared
    @State private var mirror = AndroidMirror.shared

    private var profiles: [VirtualDisplayManager.Target] {
        (pairedTarget.map { [$0] } ?? []) + manager.usbDevices
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(manager.status).font(.headline)
            if let target = manager.target, manager.isActive {
                LabeledContent(target.name, value: target.transport)
                Text("\(String(manager.config.width)) × \(String(manager.config.height)) · \(manager.config.hiDPI ? "HiDPI" : "1×") · \(manager.videoCodec.label)")
                    .foregroundStyle(.secondary)
                if let stats = manager.streamStatistics {
                    if let fps = stats.receiverFPS {
                        if fps < 0.5 {
                            Text(stats.sentFPS < 0.5 ? "Desktop idle" : "Waiting for Android to present frames")
                        } else {
                            Text("\(Int(fps.rounded())) fps on Android")
                        }
                    } else {
                        Text("\(Int(stats.sentFPS.rounded())) fps sent")
                    }
                    DisclosureGroup("Stream Details") {
                        LabeledContent("Video bitrate", value: "\(stats.megabitsPerSecond.formatted(.number.precision(.fractionLength(1)))) Mbps")
                        LabeledContent("Bitrate target", value: "\(manager.bitrateMbps) Mbps")
                        LabeledContent("Encoder drops (last second)", value: "\(manager.encoderDrops)")
                        LabeledContent("Stream queue drops (last second)", value: "\(stats.streamDrops)")
                        if let drops = stats.receiverDrops {
                            LabeledContent("Android frames skipped (last second)", value: "\(drops)")
                        }
                        if let gap = stats.receiverGapMilliseconds, gap > 0 {
                            LabeledContent("Longest Android frame gap", value: "\(gap) ms")
                        }
                    }
                    .font(.caption)
                }
                if manager.phase == .waiting, target.transport == "Wi-Fi" {
                    Text("On Android, open this Mac in Interlay Connector and choose Use as Mac Display.")
                        .foregroundStyle(.secondary)
                }
                Button("Stop Display", role: .destructive) { manager.stop() }
                    .disabled(manager.phase == .stopping)
            } else if mirror.blocksExtension {
                Text("Close the Android mirror window before extending the Mac display.")
                    .foregroundStyle(.secondary)
            } else {
                if profiles.count > 1 {
                    Picker("Device Profile", selection: Binding(
                        get: { manager.profileDevice?.profileKey ?? "" },
                        set: { key in
                            if let device = profiles.first(where: { $0.profileKey == key }) {
                                manager.selectProfile(for: device)
                            }
                        }
                    )) {
                        ForEach(profiles, id: \.profileKey) { device in
                            Text("\(device.name) · \(device.transport)").tag(device.profileKey)
                        }
                    }
                }
                if let device = manager.profileDevice, profiles.contains(device) {
                    if case .paired = device {
                        let automatic = manager.preferredTarget(for: device)
                        Button("Connect to \(device.name)") { manager.start(to: automatic, profile: device) }
                            .buttonStyle(.borderedProminent)
                        Text("Automatic · \(automatic.transport)").font(.caption).foregroundStyle(.secondary)
                        Menu("Connection Options") {
                            Button("Use Wi-Fi") { manager.start(to: device) }
                            ForEach(manager.usbDevices, id: \.self) { usb in
                                Button("Use \(usb.name) over USB This Time") { manager.start(to: usb, profile: device) }
                                Button("Remember \(usb.name) as the USB Receiver") {
                                    manager.rememberUSB(usb, for: device)
                                    manager.start(to: usb, profile: device)
                                }
                            }
                        }
                    } else {
                        Button("Connect to \(device.name) over USB") { manager.start(to: device) }
                            .buttonStyle(.borderedProminent)
                    }
                }
                Text(manager.usbStatus).font(.caption).foregroundStyle(.secondary)
                Button("Refresh USB Devices") { Task { await manager.refreshUSBDevices() } }
            }
            if let error = manager.lastError {
                Text(error).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
            }
        }
        .task { await manager.refreshUSBDevices() }
        .onChange(of: pairedTarget, initial: true) {
            if let selected = pairedTarget ?? manager.usbDevices.first { manager.selectProfile(for: selected) }
        }
        .onChange(of: profiles) {
            if let first = profiles.first,
               !profiles.contains(where: { $0.profileKey == manager.profileDevice?.profileKey }) {
                manager.selectProfile(for: first)
            }
        }
    }
}

struct DisplaySettingsView: View {
    var pairedTarget: VirtualDisplayManager.Target?
    @State private var manager = VirtualDisplayManager.shared

    var body: some View {
        @Bindable var manager = manager
        Form {
            Section("Extended Display") {
                DisplaySessionView(pairedTarget: pairedTarget)
            }
            Section("Display Quality") {
                Picker("Resolution", selection: Binding(
                    get: { manager.pendingResolution ?? (manager.config.width * 10_000 + manager.config.height) },
                    set: { manager.selectResolution(width: $0 / 10_000, height: $0 % 10_000) }
                )) {
                    ForEach(VirtualDisplayConfig.presets, id: \.height) { preset in
                        Text(preset.label).tag(preset.width * 10_000 + preset.height)
                    }
                }
                .disabled(manager.updatingAudio || (manager.isActive && (manager.phase != .streaming || !manager.receiverSupportsResize)))
                Toggle("HiDPI Scaling", isOn: Binding(
                    get: { manager.config.hiDPI },
                    set: { manager.setHiDPI($0) }
                ))
                .disabled(manager.isActive)
                Text("Makes Mac text and controls larger at the selected stream resolution.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Picker("Video Codec", selection: $manager.videoCodec) {
                    ForEach(DisplayVideoCodec.allCases, id: \.self) { codec in
                        Text(codec.label).tag(codec)
                    }
                }
                .disabled(manager.isActive)
                Toggle("Automatic Bitrate", isOn: $manager.automaticBitrate)
                if manager.automaticBitrate {
                    LabeledContent("Target Bitrate", value: "\(manager.bitrateMbps) Mbps")
                } else {
                    Stepper("Target Bitrate: \(manager.manualBitrateMbps) Mbps",
                            value: $manager.manualBitrateMbps, in: 4...48, step: 2)
                }
                Button("Open macOS Displays Settings") {
                    if let url = URL(string: "x-apple.systempreferences:com.apple.Displays-Settings.extension") {
                        NSWorkspace.shared.open(url)
                    }
                }
            }
            Section("Audio & Input") {
                Toggle("Forward Mac Audio to Android", isOn: Binding(
                    get: { manager.forwardAudio },
                    set: { manager.setAudioForwarding($0) }
                ))
                .disabled(manager.updatingAudio || (manager.isActive && manager.phase != .streaming))
                Toggle("Allow Touch Control from Android", isOn: Binding(
                    get: { manager.touchEnabled },
                    set: { enabled in
                        manager.touchEnabled = enabled
                        if enabled {
                            _ = AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)
                        } else {
                            manager.releaseDrag()
                        }
                    }
                ))
            }
        }
        .formStyle(.grouped)
        .padding()
    }
}
