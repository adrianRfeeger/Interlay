import SwiftUI

struct RemoteInputView: View {
    let device: DeviceViewModel
    @State private var capture = RemotePointerCapture()
    @State private var text = ""
    @State private var showsComposer = false
    @AppStorage(RemoteUnlockShortcut.modifierPreference) private var unlockModifier = RemoteUnlockShortcut.Modifier.option
    @AppStorage(RemoteUnlockShortcut.keyPreference) private var unlockKey = "X"
    @State private var sendProblem: String?
    @FocusState private var editing: Bool
    @AppStorage(WorkspaceTheme.key) private var theme = WorkspaceTheme.interlay
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    private let edge = EdgeSession.shared
    @State private var screens = NSScreen.screens

    private var available: Bool { device.isConnected && device.onRemoteInput != nil }

    var body: some View {
        VStack(spacing: 14) {
            VStack(spacing: 14) {
                Image(systemName: capture.isLocked ? "cursorarrow.motionlines" : "computermouse")
                    .font(.system(size: 30, weight: .light))
                    .foregroundStyle(theme.color(.accent))
                    .frame(width: 68, height: 68)
                    .background(theme.color(.accent).opacity(0.12), in: .circle)
                if available {
                    if capture.isLocked {
                        Text("Controlling " + device.name).font(.headline)
                        HStack(spacing: 8) {
                            Text(unlockModifier.symbol + " " + unlockKey).font(.headline.monospaced())
                                .padding(.horizontal, 9).padding(.vertical, 4)
                                .foregroundStyle(theme.color(.accent))
                                .background(theme.color(.accent).opacity(0.14), in: .rect(cornerRadius: 6))
                            Text("Unlock input").fontWeight(.medium)
                        }
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel(unlockModifier.rawValue + " " + unlockKey + " to unlock")
                        Text("Or click the left and right mouse buttons together.")
                    } else {
                        Button("Lock input", systemImage: "lock") {
                            editing = false
                            showsComposer = false
                            capture.start(isPhone: device.deviceType == .phone || device.deviceType == .tablet,
                                          shortcut: RemoteUnlockShortcut(modifier: unlockModifier, key: unlockKey)) {
                                _ = device.onRemoteInput?($0)
                            }
                        }
                        Text(capture.error ?? "Use your Mac keyboard and pointer to control this device.")
                    }
                } else {
                    Text(device.isConnected ? "Enable remote input on your device in KDE Connect." : "Reconnect your device to resume control.")
                }
            }
            .font(.callout)
            .foregroundStyle(.secondary)
            .multilineTextAlignment(.center)
            .padding(24)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .workspaceCard(radius: 16)

            if device.deviceType == .phone || device.deviceType == .tablet {
                edgeOptions
            }

            if showsComposer {
                HStack(spacing: 10) {
                    Image(systemName: "keyboard").foregroundStyle(.secondary)
                    TextField("Text to send", text: $text)
                        .textFieldStyle(.plain)
                        .focused($editing)
                        .task {
                            await Task.yield()
                            editing = true
                        }
                        .onSubmit(sendText)
                    Button("Send", systemImage: "arrow.up", action: sendText)
                        .disabled(text.isEmpty)
                }
                .padding(8)
                .padding(.leading, 5)
                .workspaceField()
                .disabled(!available)

                if let sendProblem {
                    Text(sendProblem).font(.callout).foregroundStyle(.secondary)
                }
            }

            HStack(spacing: 10) {
                clickButton("Left click", command: "singleclick")
                clickButton("Middle click", command: "middleclick")
                clickButton("Right click", command: "rightclick")
                Button {
                    showsComposer.toggle()
                } label: {
                    Label("Text", systemImage: showsComposer ? "chevron.down" : "chevron.up")
                        .frame(maxWidth: .infinity)
                }
                .accessibilityLabel(showsComposer ? "Hide text field" : "Show text field")
                .help(showsComposer ? "Hide text field" : "Compose text here")
            }
            .disabled(!available || capture.isLocked)
        }
        .padding(20)
        .frame(minWidth: 520, minHeight: 400)
        .toolbar {
            if #available(macOS 26, *) {
                titleItem.sharedBackgroundVisibility(.hidden)
                ToolbarSpacer(.flexible, placement: .primaryAction)
                deviceItem.sharedBackgroundVisibility(.hidden)
            } else {
                titleItem
                deviceItem
            }
        }
        .background(theme.color(.background).opacity(reduceTransparency ? 1 : 0.30))
        .background { if !reduceTransparency { WorkspaceBackdrop().ignoresSafeArea() } }
        .containerBackground(.clear, for: .window)
        .buttonStyle(RemoteInputButtonStyle())
        .environment(\.workspaceTheme, theme)
        .tint(theme.color(.accent))
        .onChange(of: available) { if !available { capture.stop() } }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didResignKeyNotification)) {
            capture.stop(ifWindow: $0.object as? NSWindow)
        }
        .onDisappear { capture.stop() }
    }

    private var edgeOptions: some View {
        let enabled = edge.target == device.id
        let display = screens.first(where: { $0.edgeID == edge.screenID }) ?? screens.first
        return VStack(alignment: .leading, spacing: 6) {
            HStack {
                Toggle("Pointer handoff", isOn: Binding(get: { enabled }, set: { on in
                    edge.configure(on ? device : nil, display: display?.edgeID ?? "", edge: edge.side)
                }))
                .toggleStyle(.switch)
                .disabled(!enabled && (!available || display == nil))
                Spacer()
                if enabled {
                    Picker("Display", selection: Binding(get: { edge.screenID }, set: {
                        edge.configure(device, display: $0, edge: edge.side)
                    })) {
                        if !screens.contains(where: { $0.edgeID == edge.screenID }) {
                            Text("Disconnected").tag(edge.screenID)
                        }
                        ForEach(screens, id: \.edgeID) { Text($0.localizedName).tag($0.edgeID) }
                    }
                    .labelsHidden()
                    .frame(maxWidth: 190)
                    Picker("Edge", selection: Binding(get: { edge.side }, set: {
                        edge.configure(device, display: edge.screenID, edge: $0)
                    })) {
                        Text("Left").tag(EdgeTrigger.Side.left)
                        Text("Right").tag(EdgeTrigger.Side.right)
                    }
                    .labelsHidden().pickerStyle(.segmented).frame(width: 120)
                }
            }
            if enabled {
                Toggle("Use Mac keyboard during handoff", isOn: Binding(
                    get: { edge.keyboardEnabled }, set: { edge.setKeyboard($0) }
                ))
                .toggleStyle(.checkbox)
                .help(device.supportsEdgeKeyboard
                    ? "Click a field on Android to type, including password fields. Return the pointer to the Mac to stop."
                    : "Uses KDE Connect’s remote keyboard. Supported fields depend on your Android keyboard settings.")
                Text(edge.error ?? (device.supportsEdgeReturn
                    ? "Pause at the outer edge to switch without leaving your active Mac app. Move back across the same boundary to return."
                    : "Pause at the outer edge to switch without leaving your active Mac app. Use the unlock shortcut or both mouse buttons to return."))
                    .font(.caption).foregroundStyle(.secondary)
                if !InputSynthesizer.shared.isAccessibilityTrusted {
                    HStack(spacing: 8) {
                        Text("Requires macOS Accessibility permission so your active app stays in focus.")
                            .font(.caption).foregroundStyle(.secondary)
                        Button("Allow Accessibility…") { InputSynthesizer.shared.promptAccessibilityPermission() }
                            .controlSize(.small)
                    }
                }
            } else if !edge.target.isEmpty {
                Text("Enabling handoff here replaces the current device.").font(.caption)
            }
        }
        .disabled(capture.isLocked)
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didChangeScreenParametersNotification)) { _ in
            screens = NSScreen.screens
        }
    }

    private var titleItem: some ToolbarContent {
        ToolbarItem(placement: .navigation) { Text("Remote Input").font(.headline) }
    }

    private var deviceItem: some ToolbarContent {
        ToolbarItem(placement: .primaryAction) {
            Label(device.name, systemImage: "iphone").labelStyle(.titleAndIcon)
                .padding(.trailing, 12)
                .foregroundStyle(.secondary)
        }
    }

    private func clickButton(_ title: String, command: String) -> some View {
        Button { _ = device.onRemoteInput?([command: true]) } label: {
            Text(title).frame(maxWidth: .infinity)
        }
    }

    private func sendText() {
        guard !text.isEmpty else { return }
        guard device.onRemoteInput?(["key": text]) == true else {
            sendProblem = "Reconnect your phone to send this text."
            return
        }
        sendProblem = nil
        text = ""
    }
}

private struct RemoteInputButtonStyle: ButtonStyle {
    @Environment(\.workspaceTheme) private var theme
    @Environment(\.isEnabled) private var enabled

    func makeBody(configuration: Configuration) -> some View {
        let accent = theme.color(.accent)
        configuration.label
            .font(.callout.weight(.medium))
            .foregroundStyle(accent)
            .padding(.horizontal, 14).padding(.vertical, 8)
            .background(accent.opacity(configuration.isPressed ? 0.24 : 0.10), in: .capsule)
            .overlay { Capsule().strokeBorder(accent.opacity(0.24)) }
            .contentShape(.capsule)
            .opacity(enabled ? 1 : 0.45)
    }
}
