import SwiftUI

struct ScreensHub: View {
    let device: DeviceViewModel
    let model: InterlayAppModel
    @Environment(\.openWindow) private var openWindow
    private let edge = EdgeSession.shared
    @State private var displays = NSScreen.screens
    @State private var selected = ""
    @State private var dock = EdgeTrigger.Side.right
    private var active: Bool { edge.target == device.id }
    private var side: EdgeTrigger.Side { active ? edge.side : dock }
    private var display: String {
        if active { return edge.screenID }
        return displays.contains { $0.edgeID == selected } ? selected : displays.first?.edgeID ?? ""
    }

    var body: some View {
        ScrollView {
            VStack(spacing: 16) {
                VStack(spacing: 22) {
                    HStack {
                        Label("Screen layout", systemImage: "rectangle.connected.to.line.below")
                            .font(.headline)
                        Spacer()
                        Picker("Mac display", selection: Binding(get: { display }, set: { id in
                            selected = id
                            if active { edge.configure(device, display: id, edge: side) }
                        })) {
                            if !displays.contains(where: { $0.edgeID == display }) {
                                Text("Disconnected").tag(display)
                            }
                            ForEach(displays, id: \.edgeID) { Text($0.localizedName).tag($0.edgeID) }
                        }.labelsHidden().frame(maxWidth: 200)
                    }
                    HStack(spacing: 12) {
                        slot(.left)
                        VStack(spacing: 0) {
                            RoundedRectangle(cornerRadius: 12)
                                .fill(.linearGradient(colors: [Color(red: 0.31, green: 0.63, blue: 1), .indigo], startPoint: .topLeading, endPoint: .bottomTrailing))
                                .overlay { WorkspaceBrand(size: 52) }
                                .overlay { RoundedRectangle(cornerRadius: 12).stroke(.white.opacity(0.72), lineWidth: 3) }
                                .frame(height: 114)
                            Rectangle().frame(width: 26, height: 12)
                            Capsule().frame(width: 62, height: 3)
                            Text("This Mac").padding(.top, 8)
                        }.frame(maxWidth: 204)
                        slot(.right)
                    }.font(.callout.weight(.medium))
                    HStack {
                        Toggle("Pointer handoff", isOn: Binding(get: { active }, set: { on in
                            selected = display
                            dock = side
                            edge.configure(on ? device : nil, display: display, edge: side)
                        })).toggleStyle(.switch)
                            .disabled(!active && (device.onRemoteInput == nil || display.isEmpty))
                        Spacer()
                        if active {
                            Toggle("Use Mac keyboard", isOn: Binding(get: { edge.keyboardEnabled }, set: { edge.setKeyboard($0) }))
                        }
                    }
                    Text(active ? edge.error ?? (device.supportsEdgeReturn
                         ? "Pause at the selected edge to switch. Move back across it to return."
                         : "Pause at the selected edge to switch. Press both mouse buttons to return.")
                         : edge.target.isEmpty ? "Choose a side, then turn on pointer handoff to move between screens."
                         : "Turning on handoff here will replace the current device.")
                        .font(.callout).foregroundStyle(.white.opacity(0.8))
                        .frame(maxWidth: .infinity, alignment: .leading)
                }.padding(22).foregroundStyle(.white).environment(\.colorScheme, .dark)
                    .background(LinearGradient(colors: [Color(red: 0.07, green: 0.12, blue: 0.25), Color(red: 0.03, green: 0.25, blue: 0.28)], startPoint: .topLeading, endPoint: .bottomTrailing), in: RoundedRectangle(cornerRadius: 22))
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 12), count: 3), spacing: 12) {
                    action("Extend Mac display", "Use Android as a second display.", "display.2", .blue) { model.settingsTab = .display }
                    action("Mirror Android", "View your Android screen on this Mac.", "rectangle.on.rectangle", .teal) { model.settingsTab = .mirroring }
                    action("Remote input", "Control Android with your mouse and keyboard.", "keyboard", .purple) {
                        openWindow(id: "remote-input", value: device.id)
                    }.disabled(device.onRemoteInput == nil)
                }
                CameraPreviewCard(device: device).id(device.id)
                KeepAndroidAwakeCard(device: device)
            }.padding(20)
        }.onReceive(NotificationCenter.default.publisher(for: NSApplication.didChangeScreenParametersNotification)) { _ in
            displays = NSScreen.screens
        }
    }

    private func slot(_ position: EdgeTrigger.Side) -> some View {
        VStack(spacing: 8) {
            if position == side {
                RoundedRectangle(cornerRadius: 12).fill(.linearGradient(colors: [.mint, .teal], startPoint: .topLeading, endPoint: .bottomTrailing))
                    .overlay { RoundedRectangle(cornerRadius: 12).stroke(.white.opacity(0.8), lineWidth: 2) }
                    .overlay {
                        if let percent = device.batteryPercent { Text("\(percent)%").foregroundStyle(.black.opacity(0.76)) }
                    }
                    .frame(width: device.deviceType == .tablet ? 110 : 55, height: device.deviceType == .tablet ? 78 : 108)
                Text(device.name).lineLimit(1).truncationMode(.middle)
            } else {
                let label = position == .left ? "Move left" : "Move right"
                Button {
                    dock = position
                    if active { edge.configure(device, display: display, edge: position) }
                } label: {
                    VStack {
                        Image(systemName: position == .left ? "arrow.left" : "arrow.right")
                        Text(label)
                    }.frame(width: 90, height: 78)
                        .overlay { RoundedRectangle(cornerRadius: 12).stroke(.white.opacity(0.45), style: StrokeStyle(dash: [5])) }
                }.buttonStyle(.plain)
            }
        }.frame(maxWidth: .infinity)
    }

    private func action(_ title: String, _ subtitle: String, _ icon: String, _ color: Color, run: @escaping () -> Void) -> some View {
        Button(action: run) {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Image(systemName: icon).font(.title2).foregroundStyle(color)
                    Spacer()
                    Image(systemName: "arrow.up.right").foregroundStyle(.secondary)
                }
                Text(title).font(.headline)
                Text(subtitle).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }.padding(16).frame(maxWidth: .infinity, minHeight: 134, alignment: .topLeading)
                .background(color.opacity(0.09), in: RoundedRectangle(cornerRadius: 16))
        }.buttonStyle(.plain)
    }
}

private struct KeepAndroidAwakeCard: View {
    let device: DeviceViewModel
    private let awake = ScreenAwakeManager.shared

    var body: some View {
        let state = awake.state(for: device.id)
        let enabled = awake.isEnabled(for: device.id)
        HStack(spacing: 14) {
            Image(systemName: state.isActiveHold ? "sun.max.fill" : "sun.max")
                .font(.title3)
                .foregroundStyle(state.isActiveHold ? .orange : .secondary)
                .frame(width: 38, height: 38)
                .background((state.isActiveHold ? Color.orange : Color.secondary).opacity(0.12), in: RoundedRectangle(cornerRadius: 10))
            VStack(alignment: .leading, spacing: 3) {
                Text("Keep Android screen awake").font(.headline)
                Text(state.statusText)
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Toggle("Keep Android screen awake", isOn: Binding(
                get: { enabled },
                set: { awake.setEnabled($0, for: device.id) }
            ))
            .labelsHidden()
            .toggleStyle(.switch)
            .disabled(!enabled && !awake.isAvailable(for: device.id))
        }
        .padding(16)
        .workspaceCard(radius: 16)
    }
}

struct ClipboardWorkspace: View {
    let device: DeviceViewModel
    @State private var draft = ""
    @State private var status = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Send text to \(device.name)").font(.title2.bold())
            TextEditor(text: $draft).font(.body).padding(10)
                .background(.background, in: RoundedRectangle(cornerRadius: 12))
                .accessibilityLabel("Text to share")
                .onChange(of: draft) { status = "" }
            HStack {
                Button("Paste from Mac") {
                    if let text = NSPasteboard.general.string(forType: .string) { draft = text }
                    else { status = "No text on the clipboard." }
                }
                Text(status).foregroundStyle(.secondary)
                Spacer()
                Button("Send text") {
                    status = device.shareClipboardText(draft) ? "Sent" : "Couldn’t send text."
                }.buttonStyle(.borderedProminent).disabled(draft.isEmpty || device.onShareClipboardText == nil)
            }
        }.padding(22)
    }
}

private struct CameraPreviewCard: View {
    let device: DeviceViewModel
    private let preview = CameraPreview.shared
    @Environment(\.scenePhase) private var phase

    private func stopIfOwned() {
        if preview.owner == device.id { preview.stop() }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label("Camera preview", systemImage: "video").font(.headline)
                Spacer()
                if preview.owner == device.id {
                    if preview.exchange?.approved == true {
                        Label("Live", systemImage: "circle.fill").foregroundStyle(.red)
                    }
                    Button("Stop", role: .destructive) { stopIfOwned() }
                }
            }
            if preview.owner == device.id {
                if let image = preview.image {
                    Image(nsImage: image).resizable().scaledToFit()
                        .frame(maxWidth: .infinity, maxHeight: 300).background(.black)
                        .accessibilityLabel("Camera preview")
                } else {
                    Text("On Android, open this Mac’s menu and choose Camera preview, then Start preview.")
                }
            } else {
                Text("Preview only over Wi-Fi or USB. Both devices must approve. Leaving this view stops the preview.")
                HStack {
                    Button("View Android camera") { preview.start(.android, id: device.id) }
                    Button("Share Mac camera") { preview.start(.mac, id: device.id) }
                }.disabled(!device.isConnected || preview.owner != nil)
                if preview.failedFor == device.id {
                    Text("Check camera access and connect the updated connector over Wi-Fi or USB.")
                        .foregroundStyle(.secondary)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16).workspaceCard()
        .onDisappear { stopIfOwned() }
        .onChange(of: phase) { if phase == .background { stopIfOwned() } }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.willSleepNotification)) { _ in stopIfOwned() }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.screensDidSleepNotification)) { _ in stopIfOwned() }
        .onReceive(DistributedNotificationCenter.default().publisher(for: .init("com.apple.screenIsLocked"))) { _ in stopIfOwned() }
    }
}
