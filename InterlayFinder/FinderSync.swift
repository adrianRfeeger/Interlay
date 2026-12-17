//
//  FinderSync.swift
//  InterlayFinder
//
//  "Send to <phone>" in Finder's right-click menu. Hands the selection to
//  Interlay through ShareHandoff, like the Share extension does.
//

import Cocoa
import FinderSync

final class FinderSync: FIFinderSync {
    /// Finder runs actions on a copy of the menu that drops representedObject
    /// but keeps tags, so each item's tag indexes this list.
    private var menuDevices: [ShareHandoff.Device] = []

    private lazy var interlayIcon: NSImage = {
        let icon = NSWorkspace.shared.icon(forFile: ShareHandoff.containingAppURL.path)
        icon.size = NSSize(width: 16, height: 16)
        return icon
    }()

    override init() {
        super.init()
        FIFinderSyncController.default().directoryURLs = [URL(fileURLWithPath: "/")]
    }

    override func menu(for menuKind: FIMenuKind) -> NSMenu? {
        guard menuKind == .contextualMenuForItems,
              let selection = FIFinderSyncController.default().selectedItemURLs(),
              selection.contains(where: { !$0.hasDirectoryPath }) else { return nil }

        menuDevices = ShareHandoff.connectedDevices()
        let menu = NSMenu()
        switch menuDevices.count {
        case 0:
            // Interlay isn't running or nothing is connected; Interlay explains which.
            menu.addItem(sendItem("Send with Interlay", image: interlayIcon, tag: -1))
        case 1:
            let device = menuDevices[0]
            menu.addItem(sendItem("Send to \(device.name)", image: interlayIcon, tag: 0))
        default:
            let submenu = NSMenu()
            for (index, device) in menuDevices.enumerated() {
                let symbol = NSImage(systemSymbolName: device.symbol, accessibilityDescription: nil)
                submenu.addItem(sendItem(device.name, image: symbol, tag: index))
            }
            let parent = NSMenuItem(title: "Send with Interlay", action: nil, keyEquivalent: "")
            parent.image = interlayIcon
            parent.submenu = submenu
            menu.addItem(parent)
        }
        return menu
    }

    @IBAction func send(_ sender: AnyObject?) {
        guard let selection = FIFinderSyncController.default().selectedItemURLs(), !selection.isEmpty else { return }
        let tag = (sender as? NSMenuItem)?.tag ?? -1
        let deviceId = menuDevices.indices.contains(tag) ? menuDevices[tag].id : nil
        ShareHandoff.write(selection.map { .file(path: $0.path) }, deviceId: deviceId)
        ShareHandoff.deliver()
    }

    private func sendItem(_ title: String, image: NSImage?, tag: Int) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: #selector(send(_:)), keyEquivalent: "")
        item.image = image
        item.tag = tag
        return item
    }
}
