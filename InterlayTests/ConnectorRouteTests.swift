import Foundation
import Testing
@testable import Interlay

struct ConnectorRouteTests {
    @Test func manualRoutesNeverSilentlySwitch() {
        for mode in [ConnectorRoute.network, .usb, .bluetooth] {
            for candidate in [ConnectorRoute.network, .usb, .bluetooth] {
                #expect(mode.permits(candidate, current: nil) == (mode == candidate))
            }
        }
    }

    @Test func autoKeepsHealthyLinksAndRecovers() {
        #expect(!ConnectorRoute.automatic.permits(.network, current: .usb))
        #expect(!ConnectorRoute.automatic.permits(.usb, current: .network))
        #expect(ConnectorRoute.automatic.permits(.usb, current: nil))
        #expect(ConnectorRoute.automatic.permits(.network, current: .bluetooth))
        #expect(!ConnectorRoute.automatic.permits(.bluetooth, current: .network))
    }

    @Test func usbDiscoveryRequiresConnectorReplyAndValidPort() {
        func parse(_ response: String) -> ConnectorUSB? {
            ConnectorUSB.parse(response, serial: "serial", package: "package")
        }
        let peer = parse("Broadcast completed: result=0, data=\"Interlay/tablet/1716\"")
        #expect(peer?.id == "tablet")
        #expect(peer?.port == 1716)
        #expect(parse("data=\"Interlay//1716\"") == nil)
        #expect(parse("data=\"Interlay/tablet/22\"") == nil)
        #expect(parse("Broadcast completed: result=0") == nil)
    }

    @Test func cancelledUploadCompletesExactlyOnce() {
        let sender = PayloadUploader()
        var results = 0
        sender.start(fileURL: URL(fileURLWithPath: #filePath), localOnly: true,
                     onReady: { _ in sender.cancel() }, onProgress: { _ in },
                     onComplete: { result in
                         results += 1
                         if case .failure(PayloadError.cancelled) = result { return }
                         Issue.record("Expected cancellation")
                     })
        sender.cancel()
        #expect(results == 1)
    }
}
