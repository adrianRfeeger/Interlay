import AppKit
import ApplicationServices
import Carbon.HIToolbox

/// Snapshot of the Mac workspace and Interlay's window state around an edge handoff session.
@MainActor
struct EdgeWorkspaceState: Equatable {
    let frontmostPID: pid_t?
    let frontmostBundleID: String?
    let interlayActive: Bool
    let interlayHidden: Bool
    let keyWindowNumber: Int?
    let visibleWindowOrder: [Int]
    let miniaturizedWindows: Set<Int>
    let activeSpaceWindows: Set<Int>

    static func capture(excluding hud: NSWindow? = nil) -> Self {
        let front = NSWorkspace.shared.frontmostApplication
        let appWindows = NSApp.windows.filter { window in
            window !== hud && !(window is NSPanel && window.styleMask.contains(.nonactivatingPanel))
        }
        let visible = NSApp.orderedWindows
            .filter { $0 !== hud && $0.isVisible && !$0.isMiniaturized }
            .map(\.windowNumber)
        let miniaturized = Set(appWindows.filter(\.isMiniaturized).map(\.windowNumber))
        let onActiveSpace = Set(appWindows.filter { $0.isVisible && $0.isOnActiveSpace }.map(\.windowNumber))
        let keyNumber = (NSApp.keyWindow === hud) ? nil : NSApp.keyWindow?.windowNumber
        return Self(
            frontmostPID: front?.processIdentifier,
            frontmostBundleID: front?.bundleIdentifier,
            interlayActive: NSApp.isActive,
            interlayHidden: NSApp.isHidden,
            keyWindowNumber: keyNumber,
            visibleWindowOrder: visible,
            miniaturizedWindows: miniaturized,
            activeSpaceWindows: onActiveSpace
        )
    }

    func preservesWorkspace(comparedTo other: Self) -> Bool {
        self == other
    }
}

/// Testable event processor for non-activating edge capture.
/// Ensures zero stray clicks or typing reach the frontmost Mac app while releasing pre-held keys cleanly.
struct EdgeInputProcessor {
    enum Action: Equatable {
        case swallow
        case passThrough
        case send([String: AnyHashable])
        case stop
    }

    let shortcut: RemoteUnlockShortcut
    var isPhone: Bool
    private(set) var dragging = false
    private var dragStart = RemoteDragStart()
    private var phoneScroll: PhoneScroll?
    private var soloModifier: UInt16?
    private(set) var capturedKeys = Set<CGKeyCode>()
    private var unlockKeyCode: CGKeyCode?

    init(isPhone: Bool, shortcut: RemoteUnlockShortcut) {
        self.isPhone = isPhone
        self.shortcut = shortcut
        self.phoneScroll = isPhone ? PhoneScroll() : nil
    }

    mutating func processKeyDown(keyCode: CGKeyCode, matchesShortcut: Bool, remoteBody: [String: Any]?) -> Action {
        soloModifier = nil
        if matchesShortcut {
            unlockKeyCode = keyCode
            return .stop
        }
        capturedKeys.insert(keyCode)
        if let remoteBody {
            return .send(Self.hashable(remoteBody))
        }
        return .swallow
    }

    mutating func processKeyUp(keyCode: CGKeyCode) -> Action {
        if unlockKeyCode == keyCode {
            unlockKeyCode = nil
            return .swallow
        }
        // If a key was already held down in the Mac app before crossing the edge,
        // pass its keyUp through so the frontmost app never sees a stuck repeating key.
        if capturedKeys.remove(keyCode) != nil {
            return .swallow
        }
        return .passThrough
    }

    mutating func processFlagsChanged(keyCode: UInt16, flags: NSEvent.ModifierFlags) -> Action {
        guard let modifier = RemoteKeyboardInput.modifier(for: keyCode) else {
            return .swallow
        }
        let relevant = flags.intersection([.command, .option, .control, .shift])
        if relevant == modifier.flag {
            soloModifier = keyCode
            return .swallow
        }
        let emitSolo = relevant.isEmpty && soloModifier == keyCode
        soloModifier = nil
        if emitSolo {
            return .send(["specialKey": modifier.special])
        }
        return .swallow
    }

    mutating func processMouseDown(isLeft: Bool, pressedButtonsMask: Int) -> Action {
        soloModifier = nil
        if isLeft { dragStart = RemoteDragStart() }
        if pressedButtonsMask & 3 == 3 {
            return .stop
        }
        return .swallow
    }

    mutating func processMouseUp(buttonNumber: Int) -> Action {
        switch buttonNumber {
        case 0:
            let payload: [String: AnyHashable] = dragging ? ["singlerelease": true] : ["singleclick": true]
            dragging = false
            return .send(payload)
        case 1:
            return .send(["rightclick": true])
        case 2:
            return .send(["middleclick": true])
        default:
            return .swallow
        }
    }

    mutating func processMouseMotion(dx: Double, dy: Double, isLeftDragged: Bool) -> [[String: AnyHashable]] {
        var motion = CGPoint(x: dx, y: dy)
        var packets: [[String: AnyHashable]] = []
        if isLeftDragged, !dragging {
            guard let initial = dragStart.add(motion) else { return [] }
            motion = initial
            dragging = true
            packets.append(["singlehold": true])
        }
        if motion != .zero {
            packets.append(["dx": Double(motion.x), "dy": Double(motion.y)])
        }
        return packets
    }

    mutating func processScroll(deltaX: CGFloat, deltaY: CGFloat, precise: Bool, began: Bool, momentum: Bool) -> Action {
        if phoneScroll != nil {
            guard !momentum else { return .swallow }
            if began { phoneScroll = PhoneScroll() }
            if let dy = phoneScroll?.step(delta: deltaY, precise: precise) {
                return .send(["scroll": true, "dx": 0, "dy": dy])
            }
            return .swallow
        }
        return .send(["scroll": true, "dx": Double(deltaX), "dy": Double(deltaY)])
    }

    /// Packets required on teardown to release any held remote drag and hide the remote cursor.
    mutating func teardownPackets() -> [[String: Any]] {
        var packets: [[String: Any]] = []
        if dragging {
            packets.append(["singlerelease": true])
        }
        packets.append([:])
        dragging = false
        dragStart = RemoteDragStart()
        soloModifier = nil
        capturedKeys.removeAll()
        unlockKeyCode = nil
        return packets
    }

    private static func hashable(_ dict: [String: Any]) -> [String: AnyHashable] {
        var out: [String: AnyHashable] = [:]
        for (k, v) in dict {
            if let h = v as? AnyHashable { out[k] = h }
        }
        return out
    }
}

/// Non-activating session event-tap capture that keeps the user's frontmost Mac app,
/// key window, window order, Space, and hidden state untouched during pointer/keyboard handoff.
@MainActor
final class EdgeEventTapCapture {
    var onStop: (() -> Void)?
    private(set) var isLocked = false
    private(set) var error: String?

    private var tap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    private var processor: EdgeInputProcessor?
    private var anchor = CGPoint.zero
    private var send: (([String: Any]) -> Void)?

    static let blankCursor: NSCursor = {
        let image = NSImage(size: NSSize(width: 16, height: 16))
        image.lockFocus()
        NSColor.clear.set()
        NSRect(x: 0, y: 0, width: 16, height: 16).fill()
        image.unlockFocus()
        return NSCursor(image: image, hotSpot: NSPoint(x: 8, y: 8))
    }()

    func start(
        isPhone: Bool,
        shortcut: RemoteUnlockShortcut,
        anchor: CGPoint,
        tapFactory: ((CGEventMask, @escaping CGEventTapCallBack, UnsafeMutableRawPointer?) -> CFMachPort?)? = nil,
        send: @escaping ([String: Any]) -> Void
    ) {
        guard !isLocked, RemotePointerCapture.owner == nil else { return }
        error = nil

        guard tapFactory != nil || InputSynthesizer.shared.isAccessibilityTrusted else {
            error = "Allow Interlay in System Settings → Privacy & Security → Accessibility to use pointer handoff without leaving your active app."
            return
        }

        let types: [CGEventType] = [
            .mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged,
            .leftMouseDown, .leftMouseUp, .rightMouseDown, .rightMouseUp,
            .otherMouseDown, .otherMouseUp, .scrollWheel,
            .keyDown, .keyUp, .flagsChanged
        ]
        let mask = types.reduce(CGEventMask(0)) { $0 | (1 << $1.rawValue) }
        let userInfo = Unmanaged.passUnretained(self).toOpaque()
        let callback: CGEventTapCallBack = { _, type, event, refcon in
            guard let refcon else { return Unmanaged.passUnretained(event) }
            let owner = Unmanaged<EdgeEventTapCapture>.fromOpaque(refcon).takeUnretainedValue()
            return MainActor.assumeIsolated {
                owner.handle(type: type, event: event)
            }
        }

        let createdTap = if let tapFactory {
            tapFactory(mask, callback, userInfo)
        } else {
            CGEvent.tapCreate(
                tap: .cgSessionEventTap,
                place: .headInsertEventTap,
                options: .defaultTap,
                eventsOfInterest: mask,
                callback: callback,
                userInfo: userInfo
            )
        }

        guard let createdTap else {
            error = "Couldn’t start non-activating input capture. Check Accessibility access in System Settings."
            return
        }

        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, createdTap, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: createdTap, enable: true)
        _ = CGAssociateMouseAndMouseCursorPosition(0)
        _ = CGWarpMouseCursorPosition(anchor)

        self.tap = createdTap
        self.runLoopSource = source
        self.processor = EdgeInputProcessor(isPhone: isPhone, shortcut: shortcut)
        self.anchor = anchor
        self.send = send
        self.isLocked = true
    }

    func stop() {
        guard isLocked else { return }
        if let tap {
            CGEvent.tapEnable(tap: tap, enable: false)
            CFMachPortInvalidate(tap)
        }
        if let runLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), runLoopSource, .commonModes)
        }
        tap = nil
        runLoopSource = nil
        _ = CGAssociateMouseAndMouseCursorPosition(1)
        isLocked = false

        let packets = processor?.teardownPackets() ?? [[:]]
        processor = nil
        let sender = send
        send = nil
        for packet in packets {
            sender?(packet)
        }
        onStop?()
    }

    private func handle(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        guard isLocked else { return Unmanaged.passUnretained(event) }

        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let tap {
                CGEvent.tapEnable(tap: tap, enable: true)
                if CGEvent.tapIsEnabled(tap: tap) {
                    return nil
                }
            }
            Task { @MainActor [weak self] in self?.stop() }
            return Unmanaged.passUnretained(event)
        }

        guard var proc = processor else { return Unmanaged.passUnretained(event) }
        defer { if isLocked { processor = proc } }

        switch type {
        case .keyDown:
            let keyCode = CGKeyCode(event.getIntegerValueField(.keyboardEventKeycode))
            let nsEvent = NSEvent(cgEvent: event)
            let matches = nsEvent.map { proc.shortcut.matches($0) } ?? false
            let body = matches ? nil : nsEvent.flatMap(RemoteKeyboardInput.body(for:))
            let action = proc.processKeyDown(keyCode: keyCode, matchesShortcut: matches, remoteBody: body)
            return apply(action, event: event, updated: proc)

        case .keyUp:
            let keyCode = CGKeyCode(event.getIntegerValueField(.keyboardEventKeycode))
            let action = proc.processKeyUp(keyCode: keyCode)
            return apply(action, event: event, updated: proc)

        case .flagsChanged:
            let keyCode = UInt16(event.getIntegerValueField(.keyboardEventKeycode))
            let flags = NSEvent(cgEvent: event)?.modifierFlags ?? []
            let action = proc.processFlagsChanged(keyCode: keyCode, flags: flags)
            return apply(action, event: event, updated: proc)

        case .leftMouseDown, .rightMouseDown, .otherMouseDown:
            _ = CGWarpMouseCursorPosition(anchor)
            let action = proc.processMouseDown(isLeft: type == .leftMouseDown, pressedButtonsMask: NSEvent.pressedMouseButtons)
            return apply(action, event: event, updated: proc)

        case .leftMouseUp:
            _ = CGWarpMouseCursorPosition(anchor)
            return apply(proc.processMouseUp(buttonNumber: 0), event: event, updated: proc)

        case .rightMouseUp:
            _ = CGWarpMouseCursorPosition(anchor)
            return apply(proc.processMouseUp(buttonNumber: 1), event: event, updated: proc)

        case .otherMouseUp:
            _ = CGWarpMouseCursorPosition(anchor)
            let button = Int(event.getIntegerValueField(.mouseEventButtonNumber))
            return apply(proc.processMouseUp(buttonNumber: button), event: event, updated: proc)

        case .mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged:
            let dx = event.getDoubleValueField(.mouseEventDeltaX)
            let dy = event.getDoubleValueField(.mouseEventDeltaY)
            _ = CGWarpMouseCursorPosition(anchor)
            let packets = proc.processMouseMotion(dx: dx, dy: dy, isLeftDragged: type == .leftMouseDragged)
            processor = proc
            for packet in packets {
                send?(packet.reduce(into: [String: Any]()) { $0[$1.key] = $1.value.base })
            }
            return nil

        case .scrollWheel:
            _ = CGWarpMouseCursorPosition(anchor)
            if let nsEvent = NSEvent(cgEvent: event) {
                let action = proc.processScroll(
                    deltaX: nsEvent.scrollingDeltaX,
                    deltaY: nsEvent.scrollingDeltaY,
                    precise: nsEvent.hasPreciseScrollingDeltas,
                    began: nsEvent.phase.contains(.began),
                    momentum: !nsEvent.momentumPhase.isEmpty
                )
                return apply(action, event: event, updated: proc)
            }
            let dy = CGFloat(event.getIntegerValueField(.scrollWheelEventDeltaAxis1))
            let dx = CGFloat(event.getIntegerValueField(.scrollWheelEventDeltaAxis2))
            let action = proc.processScroll(deltaX: dx, deltaY: dy, precise: false, began: false, momentum: false)
            return apply(action, event: event, updated: proc)

        default:
            return Unmanaged.passUnretained(event)
        }
    }

    private func apply(_ action: EdgeInputProcessor.Action, event: CGEvent, updated: EdgeInputProcessor) -> Unmanaged<CGEvent>? {
        processor = updated
        switch action {
        case .swallow:
            return nil
        case .passThrough:
            return Unmanaged.passUnretained(event)
        case .send(let payload):
            send?(payload.reduce(into: [String: Any]()) { $0[$1.key] = $1.value.base })
            return nil
        case .stop:
            Task { @MainActor [weak self] in self?.stop() }
            return nil
        }
    }
}
