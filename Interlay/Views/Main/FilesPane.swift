//
//  FilesPane.swift
//  Interlay
//

import SwiftUI
import AppKit

struct FilesPane: View {
    let device: DeviceViewModel

    var body: some View {
        GlassPage("Files", subtitle: "Send files and browse phone storage.") {
            Button {
                device.sendFiles(FilePicker.chooseFiles(sendingTo: device.name))
            } label: { WorkspaceLabel("Choose files", .plus) }
            .buttonStyle(.borderedProminent)
        } content: {
            PhoneDriveSection(device: device)
            SMBSection(id: device.id).id(device.id)

            GlassSection("Send to phone") { SendDropArea(device: device).padding(13) }

            GlassSection("Transfer activity", footer: "Change the download folder for \(device.name) in Settings › Devices.") {
                Button {
                    NSWorkspace.shared.open(ReceiveFolder.url(for: device.id))
                } label: { WorkspaceLabel("Open downloads", .folder) }
                .glassButton()
            } content: {
                if device.transfers.isEmpty {
                    Label("Nothing sent or received yet.", systemImage: "arrow.up.arrow.down")
                        .foregroundStyle(.secondary)
                        .glassRow()
                } else {
                    ForEach(Array(device.transfers.enumerated()), id: \.element.id) { index, item in
                        if index > 0 { Divider().padding(.leading, 56) }
                        TransferRow(item: item)
                            .glassRow()
                    }
                }
            }
        }
    }
}

/// The phone's drive in Finder: whether it's mounted, and eject or mount it.
private struct PhoneDriveSection: View {
    let device: DeviceViewModel
    @Bindable private var files = PhoneFilesController.shared
    @State private var driveError: String?
    @State private var checking = false
    @State private var driveOptions = false

    private func checkDrive() async {
        checking = true
        defer { checking = false }
        do {
            _ = try await files.storageFolders(for: device.id)
            if !Task.isCancelled { driveError = nil }
        } catch {
            if !Task.isCancelled { driveError = error.localizedDescription }
        }
    }

    var body: some View {
        let state = files.driveState(for: device.id)
        VStack(alignment: .leading, spacing: 13) {
            HStack {
                Text("Phone drive").font(.headline)
                Spacer()
                Button("Drive settings", systemImage: "slider.horizontal.3") { driveOptions = true }
                    .labelStyle(.iconOnly).help("Drive settings")
                    .popover(isPresented: $driveOptions) {
                        Form {
                            PhoneFilesSection(deviceId: device.id, name: device.name, type: device.deviceType)
                        }.formStyle(.grouped).frame(width: 420, height: 350)
                    }
                ConnectionDot(connected: state == .mounted && driveError == nil)
                Text(state == .mounted && driveError != nil ? "Storage unavailable" : title(for: state)).font(.caption).foregroundStyle(.secondary)
            }
            HStack(spacing: 12) {
                WorkspaceIcon.drive.view(23).foregroundStyle(.white)
                    .frame(width: 44, height: 44)
                    .background(Color.gray.gradient, in: .rect(cornerRadius: 9))
                VStack(alignment: .leading, spacing: 3) {
                    Text("\(device.name) storage").fontWeight(.semibold)
                    Text(state == .mounted ? driveError ?? detail(for: state) : detail(for: state)).font(.callout).foregroundStyle(.secondary)
                }
            }
            HStack(spacing: 8) {
                switch state {
                case .mounted:
                    Button("Check drive") { Task { await checkDrive() } }
                        .disabled(checking)
                    Button("Eject") { files.eject(device.id) }
                        .glassButton()
                    Button("Show in Finder") { files.showInFinder(device.id) }
                        .buttonStyle(.borderedProminent)
                case .ejected, .failed:
                    Button("Mount") { files.mountAgain(device.id) }
                        .buttonStyle(.borderedProminent)
                case .turnedOff:
                    Button("Turn On") { files.isEnabled = true }
                        .glassButton()
                case .mounting:
                    ProgressView().controlSize(.small)
                case .notConnected:
                    EmptyView()
                }
            }
        }
        .padding(15).workspaceCard()
        .task(id: device.id + String(describing: state)) {
            driveError = nil
            if state == .mounted { await checkDrive() }
        }
    }

    private func title(for state: PhoneFilesController.DriveState) -> String {
        switch state {
        case .mounted: "Mounted in Finder"
        case .mounting: "Mounting…"
        case .ejected: "Ejected"
        case .failed: "Couldn't mount"
        case .turnedOff: "Turned off"
        case .notConnected: "Not connected"
        }
    }

    private func detail(for state: PhoneFilesController.DriveState) -> String {
        switch state {
        case .mounted: "\(device.name)'s storage is a drive in Finder's sidebar. Ejecting stops it until you mount it again."
        case .mounting: "Connecting to \(device.name)'s storage."
        case .ejected: "The drive was ejected. Mount it again, or it comes back the next time \(device.name) connects."
        case .failed(let reason): reason
        case .turnedOff: "Phones aren't mounted as drives. You can change this in Settings › Files."
        case .notConnected: "The drive appears when \(device.name) connects."
        }
    }
}

struct TransferRow: View {
    let item: TransferItem

    var body: some View {
        HStack(spacing: 12) {
            WorkspaceIcon.file.view(17).foregroundStyle(.white)
                .frame(width: 30, height: 30).background(Color.gray.gradient, in: .rect(cornerRadius: 7))

            VStack(alignment: .leading, spacing: 4) {
                Text(item.filename)
                    .lineLimit(1)
                    .truncationMode(.middle)

                if item.status == .transferring {
                    ProgressView(value: item.progress)
                        .controlSize(.small)
                }

                // Darker than the system's secondary grey, which washes out on glass
                // and reads as an inactive window.
                Text(detail)
                    .font(.caption)
                    .foregroundStyle(.primary.opacity(0.7))
                    .lineLimit(1)
            }

            Spacer(minLength: 8)

            trailing
        }
        .contentShape(.rect)
        .onTapGesture(count: 2) {
            if let url = item.localURL, item.status == .completed { NSWorkspace.shared.open(url) }
        }
        .contextMenu {
            if let url = item.localURL {
                Button("Open") { NSWorkspace.shared.open(url) }
                Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([url]) }
            }
        }
    }

    private var detail: String {
        let direction = item.direction == .incoming ? "From \(item.deviceName)" : "To \(item.deviceName)"
        let size = ByteCountFormatter.string(fromByteCount: item.totalBytes, countStyle: .file)
        switch item.status {
        case .transferring:
            let done = ByteCountFormatter.string(fromByteCount: item.transferredBytes, countStyle: .file)
            return "\(direction) · \(done) of \(size)"
        case .failed(let reason):
            return "\(direction) · Failed: \(reason)"
        case .queued:
            return "\(direction) · Waiting"
        case .cancelled:
            return "\(direction) · Cancelled"
        case .completed:
            return "\(direction) · \(size) · \(item.timestamp.formatted(.relative(presentation: .named)))"
        }
    }

    @ViewBuilder
    private var trailing: some View {
        switch item.status {
        case .transferring:
            Text(item.progress, format: .percent.precision(.fractionLength(0)))
                .font(.callout.monospacedDigit())
                .foregroundStyle(.secondary)
        case .completed:
            if let url = item.localURL {
                Button("Show in Finder", systemImage: "magnifyingglass.circle.fill") {
                    NSWorkspace.shared.activateFileViewerSelecting([url])
                }
                .labelStyle(.iconOnly)
                .buttonStyle(.borderless)
                .imageScale(.large)
                .foregroundStyle(.secondary)
                .help("Show in Finder")
            } else {
                Image(systemName: "checkmark.circle.fill")
                    .foregroundStyle(.green)
                    .accessibilityLabel("Sent")
            }
        case .failed(let reason):
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
                .help(reason)
                .accessibilityLabel("Failed: \(reason)")
        case .queued, .cancelled:
            EmptyView()
        }
    }
}

#if DEBUG
#Preview {
    FilesPane(device: .mockConnectedPhone())
        .frame(width: 760, height: 600)
}
#endif

private struct SMBSection: View {
    let id: String
    private let drive = SMBDrive.shared
    @State private var expanded = false
    @State private var name = ""
    @State private var port = "445"
    @State private var account = ""
    @State private var password = ""
    @State private var readOnly = true

    var body: some View {
        GlassSection("SMB") {
            VStack(alignment: .leading, spacing: 10) {
                if drive.owner == id {
                    HStack {
                        if drive.busy { ProgressView().controlSize(.small) }
                        Spacer()
                        Button("Eject") { Task { await drive.eject() } }
                        Button("Show in Finder") { drive.open() }.disabled(!drive.ready)
                    }.disabled(drive.busy)
                } else if drive.owner == nil {
                    DisclosureGroup("Connect to an Android SMB share", isExpanded: $expanded) {
                        VStack(alignment: .leading, spacing: 10) {
                            Text("For USB, open USB file sharing (SMB) in Interlay Connector and share a folder. Enter the details shown on Android and keep Read only on. For Wi-Fi, use a separate SMB 2 or 3 server with guest access disabled.")
                                .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                            HStack {
                                TextField("Share name", text: $name)
                                TextField("Port", text: $port).frame(width: 85)
                            }
                            HStack {
                                TextField("Username", text: $account)
                                SecureField("Password", text: $password)
                            }
                            HStack {
                                Toggle("Read only", isOn: $readOnly)
                                Spacer()
                                let share = SMBShare(name: name, port: port, user: account, readOnly: readOnly)
                                Button("Mount") {
                                    guard let share else { return }
                                    let secret = password
                                    password = ""
                                    Task { await drive.connect(id: id, share: share, password: secret) }
                                }.disabled(share == nil || password.isEmpty)
                            }
                        }.textFieldStyle(.roundedBorder).padding(.top, 8)
                    }.onChange(of: expanded) { if !expanded { password = "" } }
                } else {
                    Text("Eject the other SMB share first.")
                }
                if drive.failedFor == id && !drive.busy {
                    if drive.owner == id {
                        Text("Close open files and try ejecting again.").foregroundStyle(.orange)
                    } else {
                        Text("Check the Wi-Fi or USB connection, share name, port and login.").foregroundStyle(.orange)
                    }
                }
            }.padding(13).onDisappear { password = "" }
        }
    }
}
