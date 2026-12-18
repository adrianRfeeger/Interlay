//
//  InterlayApp.swift
//  Interlay
//

import SwiftUI

@MainActor
final class InterlayAppDelegate: NSObject, NSApplicationDelegate {
    var menuModel: InterlayAppModel?
    var mainWindowAction: OpenWindowAction?
    private var widgetPublisher: DeviceWidgetPublisher?
    private var statusMenu: StatusMenuController?

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationDidFinishLaunching(_ notification: Notification) {
        if let menuModel {
            widgetPublisher = DeviceWidgetPublisher(model: menuModel)
            statusMenu = StatusMenuController(model: menuModel) { [weak self] in self?.mainWindowAction?(id: "main") }
            InterlayControlSession.showPanel = { [weak self] page in self?.statusMenu?.show(page) ?? false }
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        CameraPreview.shared.stop()
        HandsFreeAudio.shared.stop()
        EdgeSession.shared.stop()
        widgetPublisher?.stopped()
    }

    /// Finish drive work before a menu action enters AppKit’s modal termination loop.
    static func quit() {
        if PhoneFilesController.shared.prepareToQuit(completion: { NSApp.terminate(nil) }) {
            NSApp.terminate(nil)
        }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if SMBDrive.shared.owner != nil {
            Task {
                let ejected = await SMBDrive.shared.quit()
                sender.reply(toApplicationShouldTerminate: false)
                if ejected { DispatchQueue.main.async { sender.terminate(nil) } }
            }
            return .terminateLater
        }
        let display = VirtualDisplayManager.shared
        AndroidMirror.shared.stop()
        let finish = {
            Task {
                await display.stopForQuit()
                sender.reply(toApplicationShouldTerminate: true)
            }
        }
        guard PhoneFilesController.shared.prepareToQuit(completion: { _ = finish() }) else {
            return .terminateLater
        }
        guard display.isActive else { return .terminateNow }
        _ = finish()
        return .terminateLater
    }
}

#if INTERLAY_UPDATER_TEST_HOST
// The hosted installer tests need a bundle identity and an event loop, without
// starting discovery or the interactive workspace on the runner.
@main
enum InterlayUpdaterTestHost {
    @MainActor static func main() { NSApplication.shared.run() }
}
#else
@main
struct InterlayApp: App {
    @NSApplicationDelegateAdaptor(InterlayAppDelegate.self) private var delegate
    @AppStorage("workspaceAppearance") private var appearance = WorkspaceAppearance.system
    @State private var appModel: InterlayAppModel
    @Environment(\.openWindow) private var openWindow

    init() {
        #if DEBUG
        // `-InterlayDemoData` fills the UI with sample devices for screenshots and
        // design work, without touching the network.
        // `-InterlayDemoRinging` also shows the Ring panel, without sound.
        // `-InterlayDemoCall` also shows the incoming-call card.
        let isDemo = ProcessInfo.processInfo.arguments.contains("-InterlayDemoData")
        if isDemo {
            let demo = InterlayAppModel.mock()
            _appModel = State(initialValue: demo)
            delegate.menuModel = demo
            InterlayControlSession.model = demo
            demo.webAccess.restore()
            PhoneFilesController.shared.showDemoDrive(for: "mock_phone")
            if ProcessInfo.processInfo.arguments.contains("-InterlayDemoRinging") {
                DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
                    MacRinger.shared.showDemoPanel(deviceName: DemoDevices.phone)
                }
            }
            if ProcessInfo.processInfo.arguments.contains("-InterlayDemoCall") {
                DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
                    CallCard.shared.showDemo()
                }
            }
            return
        }
        #endif

        _appModel = State(initialValue: .shared)

        // Unit tests run inside a copy of the app. Starting the services there
        // would connect to the phone next to the real Interlay and unmount its
        // phone drive as a "leftover".
        if PairingStorage.isTestHost { return }

        delegate.menuModel = .shared
        InterlayControlSession.model = .shared

        // Eagerly initialize identity on main thread
        _ = DeviceIdentity.shared
        // Start background discovery and network services
        InterlayService.shared.start()
        // Receive what's shared from the Share menu
        ShareInbox.shared.start()
        // Look for a newer release once a day
        UpdateController.shared.start()
        // Serve the phone's storage to Finder
        PhoneFilesController.shared.start()
        InterlayAppModel.shared.webAccess.restore()
    }

    /// Demo data opens the main window at `-InterlayDemoSection <section>`
    /// (overview when not given).
    private static var demoSection: DeviceSection? {
        #if DEBUG
        guard ProcessInfo.processInfo.arguments.contains("-InterlayDemoData") else { return nil }
        let key = UserDefaults.standard.string(forKey: "InterlayDemoSection")
        return key.flatMap(DeviceSection.init) ?? .overview
        #else
        return nil
        #endif
    }

    var body: some Scene {
        mainWindow
        Window("Interlay Settings", id: "settings") {
            InterlayPreferences(model: appModel).interlayMotionPreference()
        }
        .defaultSize(width: 760, height: 570)
        .defaultLaunchBehavior(.suppressed)
        .windowResizability(.contentMinSize)
        WindowGroup("Mirror Android Screen", id: "android-mirror", for: String.self) { $deviceID in
            if let deviceID { AndroidMirrorWindow(deviceID: deviceID) }
        }
        .defaultSize(width: 800, height: 600)
        .defaultLaunchBehavior(.suppressed)
        .commandsRemoved()

        WindowGroup("Remote Input", id: "remote-input", for: String.self) { $deviceID in
            if let device = appModel.allDevices.first(where: { $0.id == deviceID }) {
                RemoteInputView(device: device)
            } else {
                ContentUnavailableView("Device unavailable", systemImage: "iphone.slash")
            }
        }
        .defaultSize(width: 590, height: 470)
        .defaultPosition(.center)
        .windowToolbarStyle(.unified(showsTitle: false))
        .defaultLaunchBehavior(.suppressed)
        .commandsRemoved()
    }

    private var mainWindow: some Scene {
        // The AppKit status panel uses the same SwiftUI scene even after its last window closes.
        delegate.mainWindowAction = openWindow
        return Window("Interlay", id: "main") {
            MainWindowView(appModel: appModel, initialSection: Self.demoSection ?? .screens)
                .interlayMotionPreference()
        }
        .defaultSize(width: 1040, height: 700)
        .defaultLaunchBehavior(Self.demoSection == nil ? .automatic : .presented)
        .windowToolbarStyle(.unified(showsTitle: false))
        .onChange(of: appearance, initial: true) { NSApp.appearance = appearance.appKitAppearance }
        .commands {
            InterlayCommands(appModel: appModel)
        }

    }
}
#endif
