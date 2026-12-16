import SwiftUI

struct MirrorInputView: NSViewRepresentable {
    let mirror: AndroidMirror
    let focusRequest: Int

    func makeNSView(context: Context) -> InputSurface {
        InputSurface(mirror: mirror)
    }

    func updateNSView(_ nsView: InputSurface, context: Context) {
        nsView.focusIfRequested(focusRequest)
    }

    @MainActor
    final class InputSurface: NSView, NSTextInputClient {
        private let mirror: AndroidMirror
        private var points: [CGPoint] = []
        private var downTime: TimeInterval = 0
        private var lastScroll: TimeInterval = 0
        private var lastFocusRequest: Int?
        private var composition = ""
        private var compositionSelection = NSRange(location: 0, length: 0)

        init(mirror: AndroidMirror) {
            self.mirror = mirror
            super.init(frame: .zero)
            setAccessibilityElement(true)
            setAccessibilityRole(.group)
            setAccessibilityLabel("Android touch and keyboard input")
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("Use init(mirror:)") }

        override var acceptsFirstResponder: Bool { true }
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
        override func resetCursorRects() { addCursorRect(bounds, cursor: .crosshair) }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if window != nil { focusKeyboard() }
        }

        func focusIfRequested(_ generation: Int) {
            guard lastFocusRequest != generation else { return }
            lastFocusRequest = generation
            focusKeyboard()
        }

        private func focusKeyboard() {
            Task { @MainActor [weak self] in
                guard let self, self.mirror.inputState == .active else { return }
                self.window?.makeFirstResponder(self)
            }
        }

        override func mouseDown(with event: NSEvent) {
            window?.makeFirstResponder(self)
            downTime = event.timestamp
            points = [position(event)]
        }

        override func mouseDragged(with event: NSEvent) {
            guard !points.isEmpty else { return }
            if points.count >= 60 {
                points = points.enumerated().compactMap { index, point in index.isMultiple(of: 2) ? point : nil }
            }
            points.append(position(event))
        }

        override func mouseUp(with event: NSEvent) {
            guard let first = points.first else { return }
            let last = position(event)
            let duration = Int(max(45, min(700, (event.timestamp - downTime) * 1_000)))
            if points.count == 1 && hypot(last.x - first.x, last.y - first.y) < 0.008 {
                mirror.sendGesture([first], duration: duration >= 480 ? 550 : 48)
            } else {
                points.append(last)
                mirror.sendGesture(points, duration: duration)
            }
            points.removeAll(keepingCapacity: true)
        }

        override func scrollWheel(with event: NSEvent) {
            guard event.timestamp - lastScroll > 0.20 else { return }
            let delta = event.scrollingDeltaY
            guard abs(delta) > 0.2 else { return }
            lastScroll = event.timestamp
            let cursor = position(event)
            let startY = max(0.25, min(0.75, cursor.y))
            let distance = max(0.10, min(0.34, abs(delta) / 100))
            let endY = max(0.04, min(0.96, startY + (delta > 0 ? distance : -distance)))
            mirror.sendGesture([CGPoint(x: cursor.x, y: startY), CGPoint(x: cursor.x, y: endY)], duration: 170)
        }

        override func keyDown(with event: NSEvent) {
            if !event.modifierFlags.intersection([.command, .control]).isEmpty {
                super.keyDown(with: event)
                return
            }
            interpretKeyEvents([event])
        }

        override func performKeyEquivalent(with event: NSEvent) -> Bool {
            guard window?.firstResponder === self,
                  event.modifierFlags.intersection([.command, .control, .option, .shift]) == .command else {
                return super.performKeyEquivalent(with: event)
            }
            switch event.charactersIgnoringModifiers?.lowercased() {
            case "v":
                paste(nil)
                return true
            case "a":
                mirror.sendInput("edit", fields: ["key": "select-all"])
                return true
            default:
                return super.performKeyEquivalent(with: event)
            }
        }

        override func doCommand(by selector: Selector) {
            switch NSStringFromSelector(selector) {
            case "deleteBackward:":
                mirror.sendInput("delete")
            case "deleteForward:":
                mirror.sendInput("edit", fields: ["key": "delete-forward"])
            case "moveLeft:", "moveRight:":
                let key = NSStringFromSelector(selector) == "moveLeft:" ? "left" : "right"
                mirror.sendInput("edit", fields: ["key": key])
            case "insertNewline:":
                mirror.sendInput("edit", fields: ["key": "enter"])
            case "cancelOperation:":
                mirror.sendInput("navigation", fields: ["key": "back"])
            default:
                super.doCommand(by: selector)
            }
        }

        func insertText(_ string: Any, replacementRange: NSRange) {
            unmarkText()
            let text = (string as? NSAttributedString)?.string ?? (string as? String) ?? ""
            mirror.sendText(text)
        }

        func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
            composition = (string as? NSAttributedString)?.string ?? (string as? String) ?? ""
            compositionSelection = selectedRange
        }

        func unmarkText() {
            composition = ""
            compositionSelection = NSRange(location: 0, length: 0)
        }

        func selectedRange() -> NSRange { compositionSelection }
        func markedRange() -> NSRange {
            NSRange(location: hasMarkedText() ? 0 : NSNotFound, length: composition.utf16.count)
        }
        func hasMarkedText() -> Bool { !composition.isEmpty }
        func validAttributesForMarkedText() -> [NSAttributedString.Key] { [] }

        func attributedSubstring(forProposedRange range: NSRange, actualRange: NSRangePointer?) -> NSAttributedString? {
            guard let selected = Range(range, in: composition) else { return nil }
            actualRange?.pointee = range
            return NSAttributedString(string: String(composition[selected]))
        }

        func firstRect(forCharacterRange range: NSRange, actualRange: NSRangePointer?) -> NSRect {
            actualRange?.pointee = range
            guard let window else { return .zero }
            return window.convertToScreen(convert(NSRect(x: 16, y: 16, width: 1, height: 20), to: nil))
        }

        func characterIndex(for point: NSPoint) -> Int { NSNotFound }

        @objc func paste(_ sender: Any?) {
            if let text = NSPasteboard.general.string(forType: .string) { mirror.sendText(text) }
        }

        private func position(_ event: NSEvent) -> CGPoint {
            let local = convert(event.locationInWindow, from: nil)
            return CGPoint(x: max(0, min(1, local.x / max(1, bounds.width))),
                           y: max(0, min(1, 1 - local.y / max(1, bounds.height))))
        }
    }
}
