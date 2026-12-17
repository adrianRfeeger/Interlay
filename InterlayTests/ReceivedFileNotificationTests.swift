import Foundation
import Testing
import UserNotifications
@testable import Interlay

@MainActor
struct ReceivedFileNotificationTests {
    @Test func bodyClickUsesTheSavedPath() {
        let path = "/Volumes/Shared/Phone photos/Café #1 (2).jpg"
        let url = SharePlugin.receivedFileURL(for: UNNotificationDefaultActionIdentifier,
                                              userInfo: ["filePath": path])
        #expect(url == URL(fileURLWithPath: path, isDirectory: false))
    }

    @Test func ignoresDismissalsAndOtherNotifications() {
        let info = ["filePath": "/Downloads/photo.jpg"]
        #expect(SharePlugin.receivedFileURL(for: UNNotificationDismissActionIdentifier, userInfo: info) == nil)
        #expect(SharePlugin.receivedFileURL(for: UNNotificationDefaultActionIdentifier, userInfo: [:]) == nil)
        #expect(SharePlugin.receivedFileURL(for: UNNotificationDefaultActionIdentifier,
                                            userInfo: ["filePath": "photo.jpg"]) == nil)
    }
}
