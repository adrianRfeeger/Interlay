import SwiftUI

struct CommandPaletteView: View {
    let model: InterlayAppModel
    let select: (DeviceSection) -> Void
    let connect: () -> Void
    let settings: () -> Void
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openWindow) private var openWindow
    @State private var query = ""
    @State private var index = 0
    @FocusState private var focused: Bool

    private struct Item {
        let title: String
        let symbol: String
        let run: () -> Void
        init(_ title: String, _ symbol: String, _ run: @escaping () -> Void) {
            self.title = title
            self.symbol = symbol
            self.run = run
        }
    }

    private var results: [Item] {
        var items = [Item]()
        if let device = model.selectedDevice {
            for section in DeviceSection.allCases where section.isAvailable(for: device) {
                items.append(Item(section.tabTitle, section.hub.symbol) { select(section) })
            }
            if device.isConnected {
                if device.onRemoteInput != nil {
                    items.append(Item("Remote input", "keyboard") { openWindow(id: "remote-input", value: device.id) })
                }
                if device.onPing != nil { items.append(Item("Ping " + device.name, "bell", device.ping)) }
                items.append(Item("Mirror Android screen", "ipad") { model.settingsTab = .mirroring })
            }
        }
        for device in model.pairedDevices + model.availableDevices {
            items.append(Item("Switch to " + device.name, "arrow.right.circle") { model.selectedDeviceId = device.id })
        }
        items.append(Item("Extend Mac display", "display.2") { model.settingsTab = .display })
        items.append(Item("Settings", "gearshape", settings))
        items.append(Item("Connect by address", "plus", connect))
        return items.filter { query.isEmpty || $0.title.localizedStandardContains(query) }
    }

    var body: some View {
        let items = results
        VStack(spacing: 10) {
            HStack {
                Image(systemName: "magnifyingglass")
                TextField("Search devices and actions", text: $query)
                    .textFieldStyle(.plain).font(.title3).focused($focused)
                    .onChange(of: query) { index = 0 }
                    .onSubmit { if items.indices.contains(index) { perform(items[index]) } }
                    .onKeyPress(.upArrow) { index = max(0, index - 1); return .handled }
                    .onKeyPress(.downArrow) { index = max(0, min(items.count - 1, index + 1)); return .handled }
                Button("Close", systemImage: "xmark.circle.fill") { dismiss() }.labelStyle(.iconOnly).buttonStyle(.plain)
            }.padding(8)
            Divider()
            ScrollViewReader { proxy in
                ScrollView {
                    if items.isEmpty { Text("No matching actions").foregroundStyle(.secondary).padding() }
                    ForEach(items.indices, id: \.self) { i in
                        Button { perform(items[i]) } label: {
                            HStack {
                                Image(systemName: items[i].symbol).frame(width: 24)
                                Text(items[i].title)
                                Spacer()
                                if index == i { Image(systemName: "return") }
                            }.padding(10).contentShape(Rectangle())
                                .background(Color.accentColor.opacity(index == i ? 0.17 : 0), in: RoundedRectangle(cornerRadius: 10))
                        }.buttonStyle(.plain).id(i)
                    }
                }.onChange(of: index) { proxy.scrollTo(index) }
            }
        }.padding(14).frame(width: 480, height: 400)
            .onAppear { focused = true }
            .onExitCommand { dismiss() }
    }

    private func perform(_ item: Item) {
        dismiss()
        DispatchQueue.main.async { item.run() }
    }
}
