import AppKit
import Observation

extension NSScreen {
    var edgeID: String {
        let number = (deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value ?? 0
        guard let uuid = CGDisplayCreateUUIDFromDisplayID(number)?.takeRetainedValue() else { return "" }
        return CFUUIDCreateString(nil, uuid) as String
    }
}

final class EdgePanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    static func makeHUD() -> EdgePanel {
        let hud = EdgePanel(
            contentRect: NSRect(x: 0, y: 0, width: 340, height: 44),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        hud.isMovable = false
        hud.isOpaque = false
        hud.backgroundColor = .clear
        hud.isReleasedWhenClosed = false
        hud.canHide = false
        hud.hidesOnDeactivate = false
        hud.isExcludedFromWindowsMenu = true
        hud.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        hud.level = .statusBar
        return hud
    }
}

private final class EdgeSurface: NSVisualEffectView {
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        for area in trackingAreas { removeTrackingArea(area) }
        addTrackingArea(NSTrackingArea(
            rect: bounds,
            options: [.cursorUpdate, .mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        ))
    }

    override func cursorUpdate(with event: NSEvent) {
        EdgeEventTapCapture.blankCursor.set()
    }

    override func mouseEntered(with event: NSEvent) {
        EdgeEventTapCapture.blankCursor.set()
    }
}

@MainActor @Observable
final class EdgeSession: NSObject {
    static let shared = EdgeSession()
    private let defaults = ProcessInfo.processInfo.arguments.contains("-InterlayDemoData")
        ? UserDefaults(suiteName: "Interlay.EdgeDemo")! : UserDefaults.standard
    private(set) var target = ""
    private(set) var screenID = ""
    private(set) var side = EdgeTrigger.Side.right
    private(set) var keyboardEnabled = false

    var isCapturing: Bool { capture.isLocked }
    private(set) var workspaceBefore: EdgeWorkspaceState?
    private(set) var workspaceDuring: EdgeWorkspaceState?
    private(set) var workspaceAfter: EdgeWorkspaceState?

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
    private let capture = EdgeEventTapCapture()
    private var panel: EdgePanel?
    private var placement: EdgePlacement?
    private var wake: EdgeWake?
    private weak var statusLabel: NSTextField?
    private var activeLabel = ""
    private var token: EdgeToken?
    private var entryHeight = 0.5
    private var restoreCursorOnExit = false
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
    @objc private func layoutChanged() {
        // A Dock or menu bar update also posts this notification.
        if let placement, screen?.frame != placement.frame { stop() }
        if panel == nil { detector = EdgeTrigger() }
        schedule()
    }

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
        // App Nap can coalesce the dwell timer when all Interlay windows are covered.
        activity = ProcessInfo.processInfo.beginActivity(options: .userInitiatedAllowingIdleSystemSleep,
                                                         reason: "Watch the selected pointer handoff edge")
        let t = Timer(timeInterval: 0.05, target: self, selector: #selector(sample), userInfo: nil, repeats: true)
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    @objc private func sample() {
        guard let device, device.isConnected, let screen else { stop(); schedule(); return }
        let now = ProcessInfo.processInfo.systemUptime
        if panel != nil {
            if let wake, now >= wake.deadline {
                error = "No response from the tablet. Check the connection and try again."
                stop()
                return
            }
            if capture.isLocked {
                if heartbeat?(now) == false { stop() }
            } else {
                stop()
            }
            return
        }
        guard RemotePointerCapture.owner == nil, !capture.isLocked, NSApp.modalWindow == nil else { return }
        guard let primary = NSScreen.screens.first, let location = CGEvent(source: nil)?.location else { return }
        let point = CGPoint(x: location.x, y: primary.frame.maxY - location.y)
        guard detector.update(point: point, frame: screen.frame,
            neighbours: NSScreen.screens.filter { $0 != screen }.map(\.frame), side: side,
            buttons: NSEvent.pressedMouseButtons, nowMS: Int(now * 1000)) else { return }

        entryHeight = (screen.frame.maxY - point.y) / screen.frame.height
        error = nil
        workspaceBefore = EdgeWorkspaceState.capture()
        workspaceDuring = nil
        workspaceAfter = nil

        let hud = EdgePanel.makeHUD()
        let background = EdgeSurface(frame: hud.contentView!.bounds)
        background.material = .hudWindow
        background.state = .active
        background.wantsLayer = true
        background.layer?.cornerRadius = 12
        background.layer?.masksToBounds = true
        hud.contentView = background

        let mode = keyboardEnabled ? "Keyboard on" : "Pointer only"
        let label = NSTextField(labelWithString: "\(device.name)    ·    \(mode)    ·    \(shortcut.modifier.symbol)\(shortcut.key) to return")
        statusLabel = label
        activeLabel = label.stringValue
        label.alignment = .center
        label.lineBreakMode = .byTruncatingHead
        label.frame = NSRect(x: 14, y: 12, width: 312, height: 20)
        label.isSelectable = false
        hud.contentView?.addSubview(label)

        let entry = EdgePlacement(frame: screen.frame, side: side, entryY: point.y)
        placement = entry
        hud.setFrameOrigin(entry.panelOrigin)
        panel = hud
        restoreCursorOnExit = false

        // Show the non-activating HUD without activating Interlay, reordering windows, or switching Spaces.
        hud.orderFrontRegardless()
        begin(device)
    }

    private var shortcut: RemoteUnlockShortcut {
        let prefs = UserDefaults.standard
        return RemoteUnlockShortcut(modifier: .init(rawValue: prefs.string(forKey: RemoteUnlockShortcut.modifierPreference) ?? "") ?? .option,
                                    key: prefs.string(forKey: RemoteUnlockShortcut.keyPreference) ?? "X")
    }

    private func begin(_ device: DeviceViewModel) {
        guard let send = device.onRemoteInput, NSEvent.pressedMouseButtons == 0,
              let hud = panel, let placement, let primary = NSScreen.screens.first else { stop(); return }
        let anchor = CGPoint(x: placement.anchor.x, y: primary.frame.maxY - placement.anchor.y)
        let session = EdgeToken(deviceID: device.id, side: side)
        token = session
        let enhanced = device.supportsEdgeReturn
        let keyboard = keyboardEnabled
        let dedicated = enhanced && device.supportsEdgeKeyboard
        let started = ProcessInfo.processInfo.systemUptime
        if enhanced && device.supportsEdgeReady {
            wake = EdgeWake(token: session, deadline: started + 5)
            statusLabel?.stringValue = "Connecting to " + device.name + "…"
        }
        capture.start(isPhone: true, shortcut: shortcut, anchor: anchor) { [weak self] body in
            if let dx = body["dx"] as? Double, body["scroll"] == nil,
               NSEvent.pressedMouseButtons == 0,
               placement.isEntryJump(dx: dx, elapsed: ProcessInfo.processInfo.systemUptime - started) { return }
            if self?.wake != nil && !body.isEmpty {
                self?.wake?.buffer(body, buttons: NSEvent.pressedMouseButtons)
                return
            }
            guard var fields = session.route(body, keyboard: keyboard, dedicated: dedicated) else { return }
            if enhanced && !fields.isEmpty {
                fields["interlayEdgeSession"] = session.id
                fields["interlayDragging"] = NSEvent.pressedMouseButtons != 0
            }
            if !send(fields) {
                Task { @MainActor in
                    if self?.token?.id == session.id { self?.stop() }
                }
            }
        }
        guard capture.isLocked else {
            error = capture.error
            stop()
            return
        }
        restoreCursorOnExit = true
        EdgeEventTapCapture.blankCursor.set()
        let during = EdgeWorkspaceState.capture(excluding: hud)
        workspaceDuring = during
        if let before = workspaceBefore, !before.preservesWorkspace(comparedTo: during) {
            InterlayLog("[EdgeSession] Workspace state changed during handoff entry: before=\(before) during=\(during)")
        }
        if enhanced {
            guard send(["interlayEdgeSession": session.id, "interlayEnterLeft": side == .right,
                        "interlayWaitForDisplay": wake != nil, "interlayKeyboard": keyboard && dedicated, "interlayHeight": entryHeight]) else { stop(); return }
            var next = ProcessInfo.processInfo.systemUptime + 10
            heartbeat = { now in
                guard now >= next else { return true }
                next = now + 10
                return send(["interlayEdgeSession": session.id, "interlayKeepAwake": true, "dx": 0, "dy": 0])
            }
        }
    }

    func receive(_ packet: NetworkPacket, from id: String) {
        if let pending = wake, pending.matches(packet, from: id) {
            wake = nil
            statusLabel?.stringValue = activeLabel
            if pending.motion != .zero {
                let fields: [String: Any] = ["dx": Double(pending.motion.x), "dy": Double(pending.motion.y),
                                             "interlayEdgeSession": pending.token.id]
                if device?.onRemoteInput?(fields) != true { stop() }
            }
            return
        }
        guard let height = token?.returnHeight(from: id, packet: packet),
              device?.supportsEdgeReturn == true else { return }
        entryHeight = height
        stop()
    }

    func stop() {
        if capture.isLocked { capture.stop() } else { finish() }
    }

    private func finish() {
        guard let hud = panel else { return }
        let shouldRestoreCursor = restoreCursorOnExit
        restoreCursorOnExit = false
        panel = nil
        placement = nil
        token = nil
        wake = nil
        statusLabel = nil
        heartbeat = nil
        hud.orderOut(nil)
        NSCursor.arrow.set()

        if shouldRestoreCursor, let frame = screen?.frame, let primary = NSScreen.screens.first {
            let x = side == .left ? frame.minX + 16 : frame.maxX - 16
            let y = frame.maxY - min(frame.height - 2, max(2, entryHeight * frame.height))
            if CGWarpMouseCursorPosition(CGPoint(x: x, y: primary.frame.maxY - y)) == .success {
                // A fast second crossing can arrive before the next timer sample.
                detector = EdgeTrigger()
            }
        }

        let after = EdgeWorkspaceState.capture()
        workspaceAfter = after
        if let before = workspaceBefore, !before.preservesWorkspace(comparedTo: after) {
            InterlayLog("[EdgeSession] Workspace state changed after handoff exit: before=\(before) after=\(after)")
        }
    }
}
