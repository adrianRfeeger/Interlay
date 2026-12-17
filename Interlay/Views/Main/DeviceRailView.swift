import SwiftUI

struct InterlayPreferences: View {
    @Bindable var model: InterlayAppModel
    @AppStorage(WorkspaceTheme.key) private var theme = WorkspaceTheme.interlay

    var body: some View {
        let device = model.selectedDevice
        let target = device.flatMap { peer in
            VirtualDisplayManager.shared.supportsDisplay(peer.id)
                ? VirtualDisplayManager.Target.paired(id: peer.id, name: peer.name) : nil
        }
        SettingsView(displayTarget: target, mirrorDevice: device.flatMap {
            $0.status != .available && ($0.deviceType == .phone || $0.deviceType == .tablet) ? $0 : nil
        }, viewModel: model.settingsModel, webAccess: model.webAccess, tab: $model.preferencesPage)
        .environment(\.workspaceTheme, theme)
        .tint(theme.color(.accent))
        .frame(minWidth: 620, minHeight: 480)
    }
}

struct DeviceRailView: View {
    let model: InterlayAppModel
    let connect: () -> Void
    let settings: () -> Void
    let select: (DeviceViewModel) -> Void
    let unpair: (DeviceViewModel) -> Void
    @Environment(\.workspaceTheme) private var theme

    var body: some View {
        VStack(spacing: 12) {
            WorkspaceBrand(size: 48).padding(.top, 8)
            ScrollView(.vertical, showsIndicators: false) {
                VStack(spacing: 10) {
                    ForEach(model.pairedDevices.sorted { $0.isConnected && !$1.isConnected }) { tile($0) }
                    if !model.availableDevices.isEmpty {
                        Divider()
                        Text("Nearby").font(.caption).foregroundStyle(.secondary)
                        ForEach(model.availableDevices) { tile($0) }
                    }
                }.padding(.horizontal, 7)
            }
            Divider().padding(.horizontal, 14)
            Button(action: connect) { Image(systemName: "plus").frame(width: 36, height: 30) }
                .help("Connect by Address… (⇧⌘K)").accessibilityLabel("Connect a device")
            Button(action: settings) { Image(systemName: "gearshape").frame(width: 36, height: 30) }
                .help("Settings (⌘,)").accessibilityLabel("Settings")
        }
        .buttonStyle(.plain).font(.system(size: 17, weight: .medium))
        .padding(.bottom, 15).frame(maxWidth: .infinity)
        .background(theme.color(.sidebar).opacity(0.74))
        .overlay(alignment: .trailing) { Divider() }
    }

    private func tile(_ device: DeviceViewModel) -> some View {
        let selected = model.selectedDeviceId == device.id
        let transport = device.isViaUSB ? "USB" : device.isViaBluetooth ? "BT" : device.isViaTailscale ? "TS" : "LAN"
        let accent = theme.color(.accent)
        return Button { select(device) } label: {
            VStack(spacing: 5) {
                ZStack {
                    Circle().stroke(.secondary.opacity(0.2), lineWidth: 3)
                    if device.isConnected, let percent = device.batteryPercent {
                        Circle().trim(from: 0, to: min(1, max(0, CGFloat(percent) / 100)))
                            .stroke(percent < 20 ? Color.orange : Color.teal,
                                    style: StrokeStyle(lineWidth: 3, lineCap: .round))
                            .rotationEffect(.degrees(-90))
                    }
                    Image(systemName: device.deviceType.systemImageName)
                        .font(.system(size: 19, weight: .medium))
                    if device.isConnected {
                        Circle().fill(.green).frame(width: 9, height: 9)
                            .overlay(Circle().stroke(theme.color(.sidebar), lineWidth: 1.5)).offset(x: 15, y: 15)
                    }
                }.frame(width: 42, height: 42)
                Text(device.name).font(.caption.weight(.semibold)).lineLimit(2)
                    .multilineTextAlignment(.center).truncationMode(.tail)
                Text(device.isConnected ? transport : device.status.rawValue)
                    .font(.system(size: 9, weight: .bold, design: .rounded)).foregroundStyle(.secondary)
            }
            .frame(width: 70).padding(.vertical, 10)
            .background(selected ? accent.opacity(0.12) : Color.clear, in: .rect(cornerRadius: 17))
            .overlay {
                RoundedRectangle(cornerRadius: 17).stroke(selected ? accent.opacity(0.65) : .secondary.opacity(device.status == .available ? 0.5 : 0),
                    style: StrokeStyle(lineWidth: 1, dash: device.status == .available ? [4, 3] : []))
            }
            .overlay(alignment: .topTrailing) {
                if !device.notifications.isEmpty { Circle().fill(.orange).frame(width: 7, height: 7).padding(6) }
            }
            .contentShape(.rect)
        }
        .help(device.name + " · " + device.statusLine)
        .accessibilityLabel(device.name + ", " + device.statusLine)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .contextMenu {
            if device.isConnected {
                Button("Ring Phone") { device.findMyPhone() }
                Button("Send Files…") { device.sendFiles(FilePicker.chooseFiles(sendingTo: device.name)) }
                Button("Ping") { device.ping() }
                if device.canLock { Button("Lock") { device.lockDevice() } }
            }
            if device.status != .available {
                Button("Unpair…", role: .destructive) { unpair(device) }
            }
        }
        .dropDestination(for: URL.self) { urls, _ in
            let files = urls.filter(\.isFileURL)
            guard device.isConnected, !files.isEmpty else { return false }
            device.sendFiles(files)
            return true
        }
    }
}

enum WorkspaceHub: String, CaseIterable {
    case screens = "Screens & Input", comms = "Comms", storage = "Drop & Photos", control = "Control"

    var sections: [DeviceSection] {
        switch self {
        case .screens: [.screens, .overview]
        case .comms: [.messages, .notifications, .calls, .contacts]
        case .storage: [.files, .photos, .clipboard]
        case .control: [.commands, .rules]
        }
    }

    var symbol: String {
        switch self {
        case .screens: "display.2"
        case .comms: "bubble.left.and.bubble.right"
        case .storage: "photo.on.rectangle"
        case .control: "slider.horizontal.3"
        }
    }

    func destination(for device: DeviceViewModel) -> DeviceSection? {
        sections.first { $0.isAvailable(for: device) }
    }
}

extension DeviceSection {
    var hub: WorkspaceHub { WorkspaceHub.allCases.first { $0.sections.contains(self) } ?? .screens }
    var tabTitle: String {
        switch self {
        case .screens: "Display & input"
        case .notifications: "Alerts"
        case .files: "Files & Drive"
        case .rules: "Device rules"
        case .commands: "Media & Commands"
        default: title
        }
    }
}

struct HubSwitcher: View {
    let device: DeviceViewModel
    let section: DeviceSection
    let select: (DeviceSection) -> Void
    @Environment(\.workspaceTheme) private var theme
    @State private var dismissed: String?
    @State private var previous: [WorkspaceHub: DeviceSection] = [:]

    var body: some View {
        VStack(spacing: 10) {
            HStack(spacing: 3) {
                ForEach(Array(WorkspaceHub.allCases.enumerated()), id: \.offset) { index, hub in
                    let active = section.hub == hub
                    Button {
                        previous[section.hub] = section
                        if let saved = previous[hub], saved.isAvailable(for: device) { select(saved) }
                        else if let destination = hub.destination(for: device) { select(destination) }
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: hub.symbol)
                            Text(hub.rawValue).lineLimit(1)
                            if hub == .comms && !device.notifications.isEmpty {
                                Text("\(device.notifications.count)").font(.caption2.bold())
                                    .padding(.horizontal, 5).padding(.vertical, 1)
                                    .background(.primary.opacity(0.13), in: Capsule())
                            }
                        }
                        .font(.system(size: 13, weight: .semibold))
                        .frame(maxWidth: .infinity).frame(height: 36)
                        .foregroundStyle(active ? Color.white : Color.primary)
                        .background(active ? Color(red: 0.12, green: 0.36, blue: 0.71) : .clear, in: Capsule())
                        .contentShape(.capsule)
                    }
                    .keyboardShortcut(KeyEquivalent(Character(String(index + 1))))
                    .disabled(hub.destination(for: device) == nil)
                    .accessibilityAddTraits(active ? .isSelected : [])
                    .help(hub.rawValue + " (⌘\(index + 1))")
                }
            }
            .padding(4).frame(maxWidth: 704)
            .background(.regularMaterial, in: Capsule())
            .overlay(Capsule().stroke(.primary.opacity(0.09)))
            HStack(spacing: 5) {
                ConnectionPicker(device: device)
                ForEach(section.hub.sections) { tab in
                    Button { select(tab) } label: {
                        Text(tab.tabTitle).font(.system(size: 12, weight: .medium))
                            .padding(.horizontal, 13).padding(.vertical, 5)
                            .background(tab == section ? theme.color(.accent).opacity(0.14) : Color.clear, in: Capsule())
                            .foregroundStyle(tab == section ? theme.color(.accent) : Color.secondary)
                    }
                    .disabled(!tab.isAvailable(for: device))
                    .accessibilityAddTraits(tab == section ? .isSelected : [])
                }
            }
            if section.hub == .comms,
               let notice = device.notifications.first(where: { $0.code != nil && $0.id != dismissed }),
               let code = notice.code {
                HStack {
                    Label(notice.appName, systemImage: "key").font(.callout)
                    CopyCodeButton(code: code)
                    Button("Dismiss", systemImage: "xmark") { dismissed = notice.id }.labelStyle(.iconOnly)
                }.padding(8).background(.regularMaterial, in: Capsule())
            }
        }.buttonStyle(.plain).padding(.horizontal, 14).padding(.vertical, 10)
    }
}
