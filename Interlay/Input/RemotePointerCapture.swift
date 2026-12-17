import AppKit

/// Captures events only while the Remote Input window is key.
@MainActor
@Observable
final class RemotePointerCapture {
    private(set) static weak var owner: RemotePointerCapture?
    var onStop: (() -> Void)?
    private(set) var isLocked = false
    private(set) var error: String?
    private var monitor: Any?
    private weak var window: NSWindow?
    private var previouslyAcceptedMouseMoves = false
    private var presentation: RemoteInputPresentation?
    private var shortcut = RemoteUnlockShortcut()
    private var soloModifier: UInt16?
    private var dragging = false
    private var dragStart = RemoteDragStart()
    private var send: (([String: Any]) -> Void)?

    private var phoneScroll: PhoneScroll?

    func start(isPhone: Bool, shortcut: RemoteUnlockShortcut, in target: NSWindow? = nil, send: @escaping ([String: Any]) -> Void) {
        guard Self.owner == nil, !EdgeSession.shared.isCapturing, !isLocked, let window = target ?? NSApp.keyWindow, window.isKeyWindow else { return }
        error = nil
        let mask: NSEvent.EventTypeMask = [.mouseMoved, .leftMouseDragged, .rightMouseDragged,
            .otherMouseDragged, .leftMouseDown, .leftMouseUp, .rightMouseDown, .rightMouseUp,
            .otherMouseDown, .otherMouseUp, .scrollWheel, .keyDown, .keyUp, .flagsChanged]
        guard let monitor = NSEvent.addLocalMonitorForEvents(matching: mask, handler: { [weak self] event in
            guard let self else { return event }
            return self.handle(event)
        }) else {
            error = "Couldn’t start pointer capture."
            return
        }
        guard CGAssociateMouseAndMouseCursorPosition(0) == .success else {
            NSEvent.removeMonitor(monitor)
            error = "Couldn’t lock the Mac pointer."
            return
        }
        phoneScroll = isPhone ? PhoneScroll() : nil
        self.monitor = monitor
        previouslyAcceptedMouseMoves = window.acceptsMouseMovedEvents
        window.acceptsMouseMovedEvents = true
        self.window = window
        self.send = send
        self.shortcut = shortcut
        window.makeFirstResponder(nil)
        Self.owner = self
        if onStop == nil { presentation = RemoteInputPresentation(window: window) }
        NSCursor.hide()
        isLocked = true
    }

    func stop(ifWindow closingWindow: NSWindow?) {
        if closingWindow === window { stop() }
    }

    func stop() {
        guard isLocked else { return }
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        CGAssociateMouseAndMouseCursorPosition(1)
        soloModifier = nil
        presentation?.restore()
        presentation = nil
        window?.acceptsMouseMovedEvents = previouslyAcceptedMouseMoves
        NSCursor.unhide()
        isLocked = false
        if dragging { send?(["singlerelease": true]) }
        send?([:]) // KDE Connect hides the remote pointer on an empty mouse request.
        dragging = false
        dragStart = RemoteDragStart()
        send = nil
        window = nil
        Self.owner = nil
        onStop?()
    }

    private func handle(_ event: NSEvent) -> NSEvent? {
        guard window?.isKeyWindow == true else {
            stop()
            return event
        }
        if event.type != .flagsChanged && event.type != .mouseMoved { soloModifier = nil }
        switch event.type {
        case .keyDown:
            if shortcut.matches(event) { stop() }
            else if let body = RemoteKeyboardInput.body(for: event) { send?(body) }
        case .flagsChanged:
            if let modifier = RemoteKeyboardInput.modifier(for: event.keyCode) {
                let flags = event.modifierFlags.intersection([.command, .option, .control, .shift])
                if flags == modifier.flag {
                    soloModifier = event.keyCode
                } else {
                    if flags.isEmpty, soloModifier == event.keyCode { send?(["specialKey": modifier.special]) }
                    soloModifier = nil
                }
            }
        case .leftMouseDown, .rightMouseDown:
            if event.type == .leftMouseDown { dragStart = RemoteDragStart() }
            if NSEvent.pressedMouseButtons & 3 == 3 { stop() }
        case .leftMouseUp:
            send?(dragging ? ["singlerelease": true] : ["singleclick": true])
            dragging = false
        case .rightMouseUp: send?(["rightclick": true])
        case .otherMouseUp:
            if event.buttonNumber == 2 { send?(["middleclick": true]) }
        case .mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged:
            var motion = CGPoint(x: event.deltaX, y: event.deltaY)
            if event.type == .leftMouseDragged, !dragging {
                guard let initial = dragStart.add(motion) else { return nil }
                motion = initial
                dragging = true
                send?(["singlehold": true])
            }
            if motion != .zero {
                send?(["dx": Double(motion.x), "dy": Double(motion.y)])
            }
        case .scrollWheel:
            if phoneScroll != nil {
                guard event.momentumPhase.isEmpty else { return nil }
                if event.phase.contains(.began) { phoneScroll = PhoneScroll() }
                if let dy = phoneScroll?.step(delta: event.scrollingDeltaY, precise: event.hasPreciseScrollingDeltas) {
                    send?(["scroll": true, "dx": 0, "dy": dy])
                }
            } else {
                send?(["scroll": true, "dx": Double(event.scrollingDeltaX), "dy": Double(event.scrollingDeltaY)])
            }
        default: break
        }
        return nil
    }
}

/// Applies the desktop presentation for one lock session.
@MainActor
final class RemoteInputPresentation {
    private let window: NSWindow
    private let previousLevel: NSWindow.Level
    private let presentationOptions: NSApplication.PresentationOptions
    private(set) var backdrop: NSPanel?

    init(window: NSWindow) {
        self.window = window
        previousLevel = window.level
        window.level = NSWindow.Level(rawValue: NSWindow.Level.floating.rawValue + 1)
        if let screen = window.screen {
            let visible = screen.visibleFrame
            if !window.styleMask.contains(.fullScreen) {
                window.setFrameOrigin(NSPoint(x: visible.midX - window.frame.width / 2,
                                              y: visible.midY - window.frame.height / 2))
            }
            let panel = NSPanel(contentRect: screen.frame, styleMask: [.borderless, .nonactivatingPanel],
                                backing: .buffered, defer: false)
            panel.isOpaque = false
            panel.backgroundColor = NSColor.black.withAlphaComponent(0.42)
            panel.hasShadow = false
            panel.ignoresMouseEvents = true
            panel.isExcludedFromWindowsMenu = true
            panel.collectionBehavior = [.fullScreenAuxiliary, .transient, .ignoresCycle]
            panel.level = .floating
            backdrop = panel
            panel.order(.below, relativeTo: window.windowNumber)
        }
        // Keep Command-Tab available for the remote peer during capture.
        presentationOptions = NSApp.presentationOptions
        var lockedOptions = presentationOptions
        if !lockedOptions.contains(.hideDock) { lockedOptions.insert(.autoHideDock) }
        lockedOptions.insert(.disableProcessSwitching)
        NSApp.presentationOptions = lockedOptions
    }

    func restore() {
        backdrop?.orderOut(nil)
        backdrop = nil
        window.level = previousLevel
        NSApp.presentationOptions = presentationOptions
    }
}

// Android's accessibility receiver performs one scroll action at ±500 and drops
// the excess. Accumulate trackpad points locally so a swipe sends discrete steps.
struct PhoneScroll {
    private var distance: CGFloat = 0

    mutating func step(delta: CGFloat, precise: Bool) -> Int? {
        guard delta != 0 else { return nil }
        if distance * delta < 0 { distance = 0 }
        distance += delta
        if precise && abs(distance) < 32 { return nil }
        distance = precise ? distance.truncatingRemainder(dividingBy: 32) : 0
        return delta < 0 ? 500 : -500
    }
}

/// Buffer small movements until a press becomes a drag. A release before that is a click.
struct RemoteDragStart {
    private var delta = CGPoint.zero

    mutating func add(_ step: CGPoint) -> CGPoint? {
        delta.x += step.x
        delta.y += step.y
        return hypot(delta.x, delta.y) >= 4 ? delta : nil
    }
}
