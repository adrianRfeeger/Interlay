import AppKit
import Observation

extension NSScreen {
    var edgeID: String {
        let number = (deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value ?? 0
        guard let uuid = CGDisplayCreateUUIDFromDisplayID(number)?.takeRetainedValue() else { return "" }
        return CFUUIDCreateString(nil, uuid) as String
    }
}

private final class EdgePanel: NSPanel {
    override var canBecomeKey: Bool { true }
}

private final class EdgeSurface: NSVisualEffectView {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

@MainActor @Observable
final class EdgeSession: NSObject, NSWindowDelegate {
    static let shared = EdgeSession()
    private let defaults = ProcessInfo.processInfo.arguments.contains("-NearoDemoData")
        ? UserDefaults(suiteName: "Nearo.EdgeDemo")! : UserDefaults.standard
    private(set) var target = ""
    private(set) var screenID = ""
    private(set) var side = EdgeTrigger.Side.right
    private(set) var keyboardEnabled = false

    func setKeyboard(_ enabled: Bool) {
        guard !target.isEmpty else { return }
        stop()
        keyboardEnabled = enabled
        defaults.set(enabled, forKey: "edge.keyboard." + target)
    }

    private(set) var error: String?
    private weak var device: DeviceViewModel?
    private var timer: Timer?
    private var activity: NSObjectProtocol?
    private var heartbeat: ((Double) -> Bool)?
    private var detector = EdgeTrigger()
    private let capture = RemotePointerCapture()
    private var panel: NSPanel?
    private var token: EdgeToken?
    private var entryHeight = 0.5
    private var deadline = 0.0
    private var suspended = false

    private override init() {
        super.init()
        target = defaults.string(forKey: "edge.device") ?? ""
        keyboardEnabled = defaults.bool(forKey: "edge.keyboard." + target)
        screenID = defaults.string(forKey: "edge.display") ?? ""
        side = EdgeTrigger.Side(rawValue: defaults.string(forKey: "edge.side") ?? "") ?? .right
        capture.onStop = { [weak self] in self?.finish() }
        let workspace = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.willSleepNotification, NSWorkspace.screensDidSleepNotification,
                     NSWorkspace.sessionDidResignActiveNotification] {
            workspace.addObserver(self, selector: #selector(pause), name: name, object: nil)
        }
        for name in [NSWorkspace.didWakeNotification, NSWorkspace.screensDidWakeNotification,
                     NSWorkspace.sessionDidBecomeActiveNotification] {
            workspace.addObserver(self, selector: #selector(resume), name: name, object: nil)
        }
        NotificationCenter.default.addObserver(self, selector: #selector(layoutChanged),
            name: NSApplication.didChangeScreenParametersNotification, object: nil)
    }

    @objc private func pause() { suspended = true; stop(); schedule() }
    @objc private func resume() { suspended = false; schedule() }
    @objc private func layoutChanged() { stop(); detector = EdgeTrigger(); schedule() }

    func configure(_ peer: DeviceViewModel?, display: String, edge: EdgeTrigger.Side) {
        stop()
        target = peer?.id ?? ""
        keyboardEnabled = defaults.bool(forKey: "edge.keyboard." + target)
        screenID = display
        side = edge
        error = nil
        defaults.set(target, forKey: "edge.device")
        defaults.set(screenID, forKey: "edge.display")
        defaults.set(side.rawValue, forKey: "edge.side")
        detector = EdgeTrigger()
        refresh(peer.map { [$0] } ?? [])
    }

    func refresh(_ peers: [DeviceViewModel]) {
        let next = peers.first { $0.id == target && $0.isConnected && $0.onRemoteInput != nil }
        if device !== next || next == nil { stop() }
        device = next
        schedule()
    }

    private var screen: NSScreen? { NSScreen.screens.first { $0.edgeID == screenID } }

    private func schedule() {
        guard device?.isConnected == true, !suspended, screen != nil else {
            timer?.invalidate()
            timer = nil
            if let activity { ProcessInfo.processInfo.endActivity(activity) }
            activity = nil
            return
        }
        guard timer == nil else { return }
        // App Nap can coalesce the dwell timer when all Nearo windows are covered.
        activity = ProcessInfo.processInfo.beginActivity(options: .userInitiatedAllowingIdleSystemSleep,
                                                         reason: "Watch the selected pointer handoff edge")
        let t = Timer(timeInterval: 0.05, target: self, selector: #selector(sample), userInfo: nil, repeats: true)
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    @objc private func sample() {
        guard let device, device.isConnected, let screen else { stop(); schedule(); return }
        let now = ProcessInfo.processInfo.systemUptime
        if let panel {
            if capture.isLocked {
                if !panel.isKeyWindow || heartbeat?(now) == false { stop() }
            } else if panel.isKeyWindow {
                begin(device)
            } else if now > deadline {
                error = "Couldn’t focus Nearo. Try Lock input."
                stop()
            }
            return
        }
        guard RemotePointerCapture.owner == nil, NSApp.modalWindow == nil else { return }
        let point = NSEvent.mouseLocation
        guard detector.update(point: point, frame: screen.frame,
            neighbours: NSScreen.screens.filter { $0 != screen }.map(\.frame), side: side,
            buttons: NSEvent.pressedMouseButtons, nowMS: Int(now * 1000)) else { return }
        entryHeight = (screen.frame.maxY - point.y) / screen.frame.height
        error = nil
        let hud = EdgePanel(contentRect: NSRect(x: 0, y: 0, width: 340, height: 44),
                          styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        hud.isMovable = false
        hud.isOpaque = false
        hud.backgroundColor = .clear
        let background = EdgeSurface(frame: hud.contentView!.bounds)
        background.material = .hudWindow
        background.state = .active
        background.wantsLayer = true
        background.layer?.cornerRadius = 12
        background.layer?.masksToBounds = true
        hud.contentView = background
        hud.isReleasedWhenClosed = false
        hud.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        hud.level = .floating
        hud.delegate = self
        let mode = keyboardEnabled ? "Keyboard on" : "Pointer only"
        let label = NSTextField(labelWithString: "\(device.name)    ·    \(mode)    ·    \(shortcut.modifier.symbol)\(shortcut.key) to return")
        label.alignment = .center
        label.lineBreakMode = .byTruncatingHead
        label.frame = NSRect(x: 8, y: 12, width: 324, height: 20)
        hud.contentView?.addSubview(label)
        // Park the mouse over the first-click surface, outside the text label.
        label.isSelectable = false
        hud.setFrameOrigin(CGPoint(x: screen.frame.midX - 170, y: screen.visibleFrame.minY + 16))
        panel = hud
        deadline = now + 1
        hud.hidesOnDeactivate = false
        hud.orderFrontRegardless()
        hud.makeKey()
    }

    private var shortcut: RemoteUnlockShortcut {
        let prefs = UserDefaults.standard
        return RemoteUnlockShortcut(modifier: .init(rawValue: prefs.string(forKey: RemoteUnlockShortcut.modifierPreference) ?? "") ?? .option,
                                    key: prefs.string(forKey: RemoteUnlockShortcut.keyPreference) ?? "X")
    }

    private func begin(_ device: DeviceViewModel) {
        guard let send = device.onRemoteInput, NSEvent.pressedMouseButtons == 0,
              let panel, let primary = NSScreen.screens.first else { stop(); return }
        // Keep clicks inside the nonactivating panel while the mouse is disassociated.
        // Otherwise the first click can land in the app beneath the display edge.
        let anchor = CGPoint(x: panel.frame.midX, y: primary.frame.maxY - panel.frame.minY - 8)
        guard CGWarpMouseCursorPosition(anchor) == .success else { stop(); return }
        let session = EdgeToken(deviceID: device.id, side: side)
        token = session
        let enhanced = device.supportsEdgeReturn
        let keyboard = keyboardEnabled
        let dedicated = enhanced && device.supportsEdgeKeyboard
        capture.start(isPhone: true, shortcut: shortcut) { [weak self] body in
            guard var fields = session.route(body, keyboard: keyboard, dedicated: dedicated) else { return }
            if enhanced && !fields.isEmpty {
                fields["nearoEdgeSession"] = session.id
                fields["nearoDragging"] = NSEvent.pressedMouseButtons != 0
            }
            if !send(fields) {
                Task { @MainActor in
                    if self?.token?.id == session.id { self?.stop() }
                }
            }
        }
        guard capture.isLocked else { error = capture.error; stop(); return }
        if enhanced {
            guard send(["nearoEdgeSession": session.id, "nearoEnterLeft": side == .right,
                        "nearoKeyboard": keyboard && dedicated, "nearoHeight": entryHeight]) else { stop(); return }
            var next = ProcessInfo.processInfo.systemUptime + 10
            heartbeat = { now in
                guard now >= next else { return true }
                next = now + 10
                // Zero motion keeps older receivers from interpreting this as a hide request.
                return send(["nearoEdgeSession": session.id, "nearoKeepAwake": true, "dx": 0, "dy": 0])
            }
        }
    }

    func receive(_ packet: NetworkPacket, from id: String) {
        guard let height = token?.returnHeight(from: id, packet: packet),
              device?.supportsEdgeReturn == true else { return }
        entryHeight = height
        stop()
    }

    func windowDidResignKey(_ notification: Notification) {
        if notification.object as? NSWindow === panel { stop() }
    }

    func stop() {
        if capture.isLocked { capture.stop() } else { finish() }
    }

    private func finish() {
        guard let hud = panel else { return }
        panel = nil
        token = nil
        heartbeat = nil
        hud.delegate = nil
        let restore = hud.isKeyWindow
        hud.orderOut(nil)
        if restore, let frame = screen?.frame, let primary = NSScreen.screens.first {
            let x = side == .left ? frame.minX + 16 : frame.maxX - 16
            let y = frame.maxY - min(frame.height - 2, max(2, entryHeight * frame.height))
            CGWarpMouseCursorPosition(CGPoint(x: x, y: primary.frame.maxY - y))
        }
    }
}
