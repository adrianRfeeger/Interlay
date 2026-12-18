import AppKit
import Testing
@testable import Interlay

@MainActor
struct CameraPreviewTests {
    @Test func onlyTheCurrentSessionCanApproveAndReleaseOneFrame() {
        for source in [PreviewExchange.Source.android, .mac] {
            var session = PreviewExchange(source: source)
            func accept(token: String, action: String, sequence: Int) -> Bool {
                session.accept(token: token, action: action, sequence: sequence)
            }
            let id = session.token
            let expected = source == .android ? "frame" : "ack"
            let other = source == .android ? "ack" : "frame"
            #expect(session.takeCredit() == nil)
            #expect(!accept(token: UUID().uuidString, action: "ready", sequence: 0))
            #expect(!accept(token: id, action: expected, sequence: 0))
            #expect(accept(token: id, action: "ready", sequence: 0))
            #expect(!accept(token: id, action: "ready", sequence: 0))
            #expect(session.takeCredit() == 1)
            #expect(session.takeCredit() == nil)
            #expect(!accept(token: id, action: other, sequence: 1))
            #expect(!accept(token: id, action: expected, sequence: 2))
            #expect(accept(token: id, action: expected, sequence: 1))
            #expect(session.takeCredit() == 2)
            #expect(!accept(token: id, action: expected, sequence: 1))
        }
    }

    @Test func previewAcceptsOnlyBoundedJPEGs() throws {
        func sample(_ width: Int, _ format: NSBitmapImageRep.FileType) throws -> Data {
            let bitmap = try #require(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: 24,
                bitsPerSample: 8, samplesPerPixel: 3, hasAlpha: false, isPlanar: false, colorSpaceName: .deviceRGB,
                bytesPerRow: 0, bitsPerPixel: 0))
            return try #require(bitmap.representation(using: format, properties: [:]))
        }
        #expect(try PreviewExchange.image(sample(640, .jpeg)) != nil)
        #expect(try PreviewExchange.image(sample(641, .jpeg)) == nil)
        #expect(try PreviewExchange.image(sample(64, .png)) == nil)
        #expect(PreviewExchange.image(Data(repeating: 0, count: 196609)) == nil)
        #expect(DeviceInfo.defaultIncomingCapabilities.contains(CameraPreviewPlugin.type))
        #expect(DeviceInfo.defaultOutgoingCapabilities.contains(CameraPreviewPlugin.type))
    }
}
