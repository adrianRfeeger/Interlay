import AppKit
import Carbon.HIToolbox
import Testing
@testable import Interlay

@MainActor
struct RemoteInputPacketTests {
    @Test func submittedTextUsesAndroidsOrdinaryKeyCode() throws {
        let draft = "Hello, ফোন 👋"
        let data = try MousepadPlugin.request(body: ["key": draft]).serialize()
        let packet = try JSONDecoder().decode(NetworkPacket.self, from: data)
        #expect(packet.type == MousepadPlugin.requestType)
        #expect(packet.string(for: "key") == draft)
        #expect(packet.int(for: "specialKey", default: -1) == 0)
        #expect(!MousepadPlugin.request(body: ["singleclick": true]).has("specialKey"))
    }

    private func key(_ code: Int, _ text: String, flags: NSEvent.ModifierFlags = []) throws -> NSEvent {
        try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0,
                                      windowNumber: 0, context: nil, characters: text, charactersIgnoringModifiers: text,
                                      isARepeat: false, keyCode: UInt16(code)))
    }

    @Test func directKeysCarryTextNavigationAndShortcuts() throws {
        let ordinary = try #require(RemoteKeyboardInput.body(for: key(kVK_ANSI_A, "a")))
        #expect(ordinary["key"] as? String == "a")
        let letter = try #require(RemoteKeyboardInput.body(for: key(kVK_ANSI_A, "A", flags: .shift)))
        #expect(letter["key"] as? String == "A")
        #expect(letter["shift"] as? Bool == true)
        let arrow = try #require(RemoteKeyboardInput.body(for: key(kVK_LeftArrow, "", flags: [.control, .shift])))
        #expect(arrow["specialKey"] as? Int == 4)
        #expect(arrow["ctrl"] as? Bool == true && arrow["shift"] as? Bool == true)
        let command = try #require(RemoteKeyboardInput.body(for: key(kVK_ANSI_W, "w", flags: .command)))
        #expect(command["key"] as? String == "w" && command["super"] as? Bool == true)
        for code in [kVK_Return, kVK_ANSI_KeypadEnter] {
            let enter = try #require(RemoteKeyboardInput.body(for: key(code, "\r")))
            #expect(MousepadPlugin.request(body: enter).int(for: "specialKey") == 12)
        }
    }

    @Test func onlyTheConfiguredUnlockChordMatches() throws {
        let original = try key(kVK_ANSI_X, "x", flags: .option)
        let custom = RemoteUnlockShortcut(modifier: .controlOption, key: "K")
        #expect(RemoteUnlockShortcut().matches(original))
        #expect(!custom.matches(original))
        #expect(try custom.matches(key(kVK_ANSI_K, "k", flags: [.control, .option])))
        #expect(try !custom.matches(key(kVK_ANSI_K, "k", flags: [.control, .option, .shift])))
    }

    @Test func lockedPresentationCentersWindowAndRestoresDesktop() throws {
        let window = NSWindow(contentRect: NSRect(x: 45, y: 70, width: 520, height: 400),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.orderFront(nil)
        defer { window.orderOut(nil) }
        let screen = try #require(window.screen)
        let visible = screen.visibleFrame
        let normalLevel = window.level
        let options = NSApp.presentationOptions
        let presentation = RemoteInputPresentation(window: window)
        defer { presentation.restore() }
        #expect(window.level.rawValue > NSWindow.Level.floating.rawValue)
        #expect(abs(window.frame.midX - visible.midX) <= 1)
        #expect(abs(window.frame.midY - visible.midY) <= 1)
        let backdrop = try #require(presentation.backdrop)
        #expect(backdrop.isVisible && backdrop.frame == screen.frame)
        presentation.restore()
        #expect(!backdrop.isVisible && window.level == normalLevel)
        #expect(NSApp.presentationOptions == options)
    }
}
