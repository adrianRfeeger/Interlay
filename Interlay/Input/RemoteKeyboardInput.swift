import AppKit
import Carbon.HIToolbox

struct RemoteUnlockShortcut {
    enum Modifier: String, CaseIterable {
        case option = "Option"
        case control = "Control"
        case command = "Command"
        case controlOption = "Control–Option"
        case commandShift = "Command–Shift"

        var flags: NSEvent.ModifierFlags {
            switch self {
            case .option: .option
            case .control: .control
            case .command: .command
            case .controlOption: [.control, .option]
            case .commandShift: [.command, .shift]
            }
        }

        var symbol: String {
            switch self {
            case .option: "⌥"
            case .control: "⌃"
            case .command: "⌘"
            case .controlOption: "⌃⌥"
            case .commandShift: "⇧⌘"
            }
        }
    }

    static let modifierPreference = "remoteInput.unlockModifier"
    static let keyPreference = "remoteInput.unlockKey"
    static let keys = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789").map(String.init)
    var modifier: Modifier = .option
    var key = "X"

    func matches(_ event: NSEvent) -> Bool {
        event.modifierFlags.intersection([.option, .control, .command, .shift]) == modifier.flags
            && event.characters(byApplyingModifiers: [])?.uppercased() == key
    }
}

enum RemoteKeyboardInput {
    static func body(for event: NSEvent) -> [String: Any]? {
        let flags = event.modifierFlags
        var body: [String: Any] = [:]
        if let special = InputSynthesizer.remoteSpecialKey(for: event.keyCode) {
            body["specialKey"] = special
        } else {
            // Control and Option can turn a shortcut letter into a control character
            // or a symbol. The receiver needs its base key together with the modifiers.
            let shortcut = !flags.intersection([.command, .control, .option]).isEmpty
            let text = shortcut ? event.characters(byApplyingModifiers: []) : event.characters
            guard let text, !text.isEmpty else { return nil }
            body["key"] = text
        }
        if flags.contains(.command) { body["super"] = true }
        if flags.contains(.control) { body["ctrl"] = true }
        if flags.contains(.option) { body["alt"] = true }
        if flags.contains(.shift) { body["shift"] = true }
        return body
    }

    static func modifier(for keyCode: UInt16) -> (flag: NSEvent.ModifierFlags, special: Int)? {
        switch Int(keyCode) {
        case kVK_Control, kVK_RightControl: (.control, 17)
        case kVK_Option, kVK_RightOption: (.option, 18)
        case kVK_Shift, kVK_RightShift: (.shift, 19)
        case kVK_Command, kVK_RightCommand: (.command, 20)
        default: nil
        }
    }
}
