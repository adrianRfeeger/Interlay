import SwiftUI

struct CallsPane: View {
    let device: DeviceViewModel

    var searchText = ""

    private var filtered: [CallEntry] {
        guard !searchText.isEmpty else { return device.calls }
        return device.calls.filter { call in
            [call.caller(in: device.contacts), call.number ?? "", call.kind.label]
                .contains { $0.localizedCaseInsensitiveContains(searchText) }
        }
    }

    var body: some View {
        GlassPage("Calls", subtitle: device.isSyncingCalls ? "Syncing recent calls…" :
                      device.callSyncMessage ?? "Recent calls on \(device.name)") {
            Button { device.onSyncCalls?(false) } label: { WorkspaceLabel(device.directCallHistory ? "Sync calls" : "Sync via Bluetooth", .refresh) }
                .glassButton().disabled(device.onSyncCalls == nil || device.isSyncingCalls)
        } content: {
            DialForm(device: device).id(device.id)
            if device.deviceType == .phone {
                CallAudioControls(device: device).id(device.id)
            }
            if device.calls.isEmpty {
                ContentUnavailableView {
                    WorkspaceLabel("No calls yet", .call)
                } description: {
                    Text("Live call alerts work independently of history sharing.")
                }
                .frame(maxWidth: .infinity).workspaceCard()
            } else if filtered.isEmpty {
                ContentUnavailableView.search(text: searchText)
            } else {
                LazyVStack(spacing: 8) {
                    ForEach(filtered) { call in
                        let caller = call.caller(in: device.contacts)
                        HStack(spacing: 12) {
                            WorkspaceIcon.call.view(19)
                                .foregroundStyle(call.kind == .missed ? Color.red : Color.secondary)
                            VStack(alignment: .leading, spacing: 3) {
                                Text(caller).font(.body.weight(.semibold)).foregroundStyle(.primary)
                                if let number = call.number, number != caller {
                                    Text("\(call.kind.label) · \(number)")
                                } else {
                                    Text(call.kind.label)
                                }
                            }
                            .font(.callout).foregroundStyle(.secondary)
                            Spacer()
                            Text(call.date, format: .dateTime.year().month().day().hour().minute())
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        .textSelection(.enabled)
                        .padding(12).workspaceCard()
                    }
                }
            }
        }
        .task(id: device.status) { device.onSyncCalls?(true) }
    }
}

struct ContactDialButton: View {
    let device: DeviceViewModel
    let number: String
    @State private var showing = false

    var body: some View {
        Button { showing = true } label: { WorkspaceIcon.call.view(14) }
            .buttonStyle(.plain)
            .accessibilityLabel("Review call on Android")
            .help("Review call on Android")
            .disabled(!device.isConnected || !device.supportsDial)
            .popover(isPresented: $showing) {
                DialForm(device: device, number: number).frame(width: 360).padding()
            }
    }
}

private struct DialForm: View {
    let device: DeviceViewModel
    @State var number = ""
    @State private var sending = false
    @State private var result: String?

    private var message: LocalizedStringKey {
        if !device.isConnected { return "Connect your phone to send a number." }
        if !device.supportsDial { return "Update Interlay Connector on Android to send a number." }
        switch result {
        case "posted": return "Tap the notification on Android to review the number and confirm the call."
        case "blocked": return "Allow notifications for Interlay Connector on Android, then try again."
        case "unsupported": return "Android has no app to dial this number."
        case nil:
            if !number.isEmpty && TelephonyPlugin.dialNumber(number) == nil {
                return "Enter up to 15 digits, with an optional leading +. Extensions and service codes are unsupported."
            }
            return "Confirm the call on Android. Audio starts on the phone or its connected headset."
        default: return "No confirmation received. Check your phone before trying again."
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Call using \(device.name)").font(.headline)
            HStack {
                TextField("Phone number", text: $number)
                    .textFieldStyle(.roundedBorder)
                    .onChange(of: number) { result = nil }
                    .disabled(sending)
                Button("Send to phone") {
                    let target = device.id
                    let input = number
                    sending = true
                    result = nil
                    Task { @MainActor in
                        result = await InterlayService.shared.telephonyPlugin.requestDial(input, deviceId: target)
                        sending = false
                    }
                }
                .disabled(sending || !device.isConnected || !device.supportsDial || TelephonyPlugin.dialNumber(number) == nil)
            }
            Text(message).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
        .padding(12).workspaceCard()
    }
}

private struct CallAudioControls: View {
    let device: DeviceViewModel
    private let audio = HandsFreeAudio.shared

    private var message: LocalizedStringKey {
        switch audio.state {
        case .idle: "During a call, use the Mac speakers and microphone over Bluetooth. Leaving Calls returns audio to the phone."
        case .connecting: "Connecting to the Bluetooth hands-free service…"
        case .transferring: "Requesting call audio…"
        case .open: "Bluetooth voice link open. Check that both sides can hear each other."
        case .failed(.permission): "Allow Bluetooth access for Interlay in System Settings."
        case .failed(.pairing): "Pair one phone with this exact name in Mac Bluetooth settings."
        case .failed(.route): "Select the built-in Mac microphone and speakers in Sound settings."
        case .failed(.call): "Use one active call on the handset, with no other calls on hold."
        case .failed(.connection): "Check the phone connection and Bluetooth on both devices."
        case .failed(.voice): "Voice link unavailable. Check the audio output on your phone."
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Label("Call audio (experimental)", systemImage: "waveform").font(.headline)
                Spacer()
                if audio.isReturning {
                    ProgressView().controlSize(.small).accessibilityLabel("Return to phone")
                } else if audio.owner == device.id {
                    if audio.state == .open {
                        Button("Return to phone") { audio.stop() }
                    } else {
                        ProgressView().controlSize(.small)
                        Button("Cancel", role: .cancel) { audio.stop() }
                    }
                } else {
                    Button("Use Mac audio", action: start)
                        .disabled(!device.isConnected || audio.owner != nil)
                }
            }
            Text(message).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
        .padding(12).workspaceCard()
        .onDisappear { if audio.owner == device.id || audio.owner == nil { audio.stop() } }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.willSleepNotification)) { _ in
            audio.stop()
        }
    }

    private func start() {
        let id = device.id
        let service = InterlayService.shared
        let connection = service.connection(for: id)
        let pairing = service.trustStore.pairedDevice(for: id)
        audio.start(id: id, name: pairing?.deviceName ?? device.name, address: connection?.bluetoothAddress,
                    link: MacHandsFreeLink(), authorize: {
            await BluetoothService.shared.requestAccessForFeature()
        }, valid: {
            guard let pairing, let connection, !connection.isDisconnected, connection.pairState == .paired,
                  service.connection(for: id) === connection,
                  let current = service.trustStore.pairedDevice(for: id) else { return false }
            return current.pairedDate == pairing.pairedDate && current.certificateFingerprint == pairing.certificateFingerprint
        })
    }
}
