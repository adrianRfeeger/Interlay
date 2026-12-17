import AppKit
import Testing
@testable import Interlay

struct EdgeTriggerTests {
    let frame = CGRect(x: -800, y: 0, width: 800, height: 600)

    @Test func dwellAndReset() {
        for side in [EdgeTrigger.Side.left, .right] {
            var trigger = EdgeTrigger()
            let x: CGFloat = side == .left ? -800 : -1
            func sample(_ time: Int, _ offset: CGFloat = 0, buttons: Int = 0) -> Bool {
                trigger.update(point: CGPoint(x: x + (side == .left ? offset : -offset), y: 300),
                               frame: frame, neighbours: [], side: side, buttons: buttons, nowMS: time)
            }
            #expect(!sample(0))
            #expect(!sample(249))
            #expect(sample(250))
            #expect(!sample(500))
            #expect(!sample(501, 11))
            #expect(!sample(502))
            #expect(!sample(900))
            #expect(!sample(901, 12))
            #expect(!sample(902))
            #expect(!sample(1200, buttons: 1))
            #expect(!sample(1201))
            #expect(!sample(1500))
            #expect(!sample(1501, 14))
            #expect(!sample(1502))
            #expect(sample(1752))
        }
    }

    @Test func partiallyCoveredEdge() {
        var trigger = EdgeTrigger()
        func sample(_ y: CGFloat, _ ms: Int) -> Bool {
            trigger.update(point: CGPoint(x: -1, y: y), frame: frame,
                           neighbours: [CGRect(x: 0, y: 300, width: 900, height: 600)],
                           side: .right, buttons: 0, nowMS: ms)
        }
        #expect(!sample(400, 0))
        #expect(!sample(400, 300))
        #expect(!sample(10, 600))
        #expect(!sample(10, 900))
        #expect(!sample(200, 950))
        #expect(!sample(400, 1000))
        #expect(!sample(200, 1250))
        #expect(sample(200, 1500))
    }
}

extension EdgeTriggerTests {
    @Test func returnRequiresMatchingPeerSessionSideAndHeight() {
        let token = EdgeToken(deviceID: "phone", side: .right)
        func receive(peer: String = "phone", session: String? = nil, left: Bool = true, height: Double = 0.4) -> Double? {
            token.returnHeight(from: peer, packet: NetworkPacket(type: MousepadPlugin.edgeReturn,
                body: ["interlayEdgeSession": session ?? token.id, "interlayEnterLeft": left, "interlayHeight": height]))
        }
        #expect(receive() == 0.4)
        #expect(receive(peer: "other") == nil)
        #expect(receive(session: "old") == nil)
        #expect(receive(left: false) == nil)
        #expect(receive(height: 1.1) == nil)
        #expect(receive(height: .nan) == nil)
    }
}

extension EdgeTriggerTests {
    @Test func clickToleratesJitterAndDragKeepsInitialMovement() {
        var start = RemoteDragStart()
        #expect(start.add(.zero) == nil)
        #expect(start.add(CGPoint(x: 1, y: -1)) == nil)
        #expect(start.add(CGPoint(x: -1, y: 1)) == nil)
        #expect(start.add(CGPoint(x: 3, y: 0)) == nil)
        #expect(start.add(CGPoint(x: 1, y: 0)) == CGPoint(x: 4, y: 0))
    }
}

extension EdgeTriggerTests {
    @Test func pointerOnlyDropsKeysAndModifiersWithoutDroppingClicks() {
        let token = EdgeToken(deviceID: "tablet", side: .left)
        #expect(token.route(["key": "x"], keyboard: false, dedicated: true) == nil)
        #expect(token.route(["specialKey": 17], keyboard: false, dedicated: false) == nil)
        #expect(token.route(["singleclick": true], keyboard: false, dedicated: true)?["singleclick"] as? Bool == true)
        #expect(token.route([:], keyboard: false, dedicated: true)?.isEmpty == true)
    }

    @Test func keyboardPacketIsBoundToHandoffAndUsesOneReceiver() throws {
        let token = EdgeToken(deviceID: "tablet", side: .left)
        let body = try #require(token.route(["key": "A"], keyboard: true, dedicated: true))
        let packet = MousepadPlugin.request(body: body)
        #expect(packet.type == "interlay.pointer.keyboard")
        #expect(packet.string(for: "interlayEdgeSession") == token.id)
        #expect(packet.string(for: "key") == "A")
        #expect(!packet.has("interlayUseEdgeKeyboard"))
        let legacy = try #require(token.route(["key": "A"], keyboard: true, dedicated: false))
        #expect(MousepadPlugin.request(body: legacy).type == MousepadPlugin.requestType)
    }
}

extension EdgeTriggerTests {
    @Test func anchorStaysOnEntryEdgeAcrossOffsetDisplays() {
        for side in [EdgeTrigger.Side.left, .right] {
            let placement = EdgePlacement(frame: frame, side: side, entryY: 125)
            let panel = CGRect(origin: placement.panelOrigin, size: CGSize(width: 340, height: 44))
            #expect(panel.contains(placement.anchor))
            #expect(placement.anchor.y == 125)
            #expect(placement.anchor.x == (side == .left ? -792 : -8))
            let sign = side == .left ? 1.0 : -1.0
            #expect(placement.isEntryJump(dx: 400 * sign, elapsed: 0.2))
            #expect(!placement.isEntryJump(dx: -400 * sign, elapsed: 0.2))
            #expect(!placement.isEntryJump(dx: 100 * sign, elapsed: 0.2))
            #expect(!placement.isEntryJump(dx: 400 * sign, elapsed: 0.5))
        }
    }

    @Test func minorDriftDuringDwellDoesNotCancelEntry() {
        var trigger = EdgeTrigger()
        func sample(_ x: CGFloat, _ time: Int) -> Bool {
            trigger.update(point: CGPoint(x: x, y: 200), frame: frame,
                           neighbours: [], side: .left, buttons: 0, nowMS: time)
        }
        #expect(!sample(-798, 0))
        #expect(!sample(-800, 300))
        #expect(!sample(-798, 450))
        #expect(sample(-800, 550))
    }
}

extension EdgeTriggerTests {
    @Test func wakeQueuesOnlyMovementAndRequiresCurrentPeerAndSession() {
        let token = EdgeToken(deviceID: "tablet", side: .left)
        var wake = EdgeWake(token: token, deadline: 5)
        wake.buffer(["dx": -24.0, "dy": 1.0], buttons: 0)
        wake.buffer(["dx": -5.0, "dy": 3.0], buttons: 0)
        wake.buffer(["dx": 100.0, "dy": 20.0], buttons: 1)
        wake.buffer(["dx": 100.0, "dy": 20.0, "scroll": true], buttons: 0)
        wake.buffer(["key": "x"], buttons: 0)
        #expect(wake.motion == CGPoint(x: -29, y: 4))
        let ready = NetworkPacket(type: MousepadPlugin.edgeReady, body: ["interlayEdgeSession": token.id])
        #expect(wake.matches(ready, from: "tablet"))
        #expect(!wake.matches(ready, from: "other"))
        #expect(!wake.matches(NetworkPacket(type: MousepadPlugin.edgeReady, body: ["interlayEdgeSession": "stale"]), from: "tablet"))
    }
}
