import Foundation
import Testing
@testable import Interlay

@MainActor
struct SMSDeviceTests {
    @Test func phonesMayReuseThreadNumbersAndAttachmentNames() async throws {
        let plugin = SMSPlugin()
        for id in ["pixel", "mi"] {
            let packet = NetworkPacket(type: SMSPlugin.messagesType, body: [
                "messages": [["thread_id": 7, "body": "From " + id, "addresses": [["address": id]]]]
            ])
            plugin.handleBatchMessages(packet: packet, deviceId: id)
        }
        // Drain the main-queue publications from both packets.
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
        for id in ["pixel", "mi"] {
            let thread = try #require(plugin.conversations[id]?[7])
            #expect(thread.addresses == [id])
            #expect(thread.messages.map(\.body) == ["From " + id])
        }
        let cache = FileManager.default.temporaryDirectory
        let first = SMSPlugin.attachmentDirectory(in: cache, for: "pixel").appendingPathComponent("photo.jpg")
        let second = SMSPlugin.attachmentDirectory(in: cache, for: "mi").appendingPathComponent("photo.jpg")
        #expect(first != second)
    }
}
