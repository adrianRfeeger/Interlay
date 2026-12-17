import CoreGraphics
import Foundation

struct EdgeTrigger {
    enum Side: String { case left, right }
    private var since: Int?
    private var blocked = false

    mutating func update(point: CGPoint, frame: CGRect, neighbours: [CGRect],
                         side: Side, buttons: Int, nowMS: Int) -> Bool {
        let distance = side == .left ? point.x - frame.minX : frame.maxX - 1 - point.x
        if distance >= 12 { blocked = false }
        let beyond = CGPoint(x: side == .left ? frame.minX - 0.5 : frame.maxX + 0.5, y: point.y)
        // Allow a little trackpad drift once the user has reached the edge.
        guard frame.contains(point), distance <= (since == nil ? 0.5 : 3),
              point.y >= frame.minY + 24, point.y < frame.maxY - 24,
              !neighbours.contains(where: { $0.contains(beyond) }) else {
            since = nil
            return false
        }
        if buttons != 0 { blocked = true }
        guard !blocked else { since = nil; return false }
        guard let since else { self.since = nowMS; return false }
        guard nowMS - since >= 250 else { return false }
        self.since = nil
        blocked = true
        return true
    }
}

struct EdgeToken {
    let deviceID: String
    let side: EdgeTrigger.Side
    let id = UUID().uuidString

    func route(_ body: [String: Any], keyboard: Bool, dedicated: Bool) -> [String: Any]? {
        guard body["key"] != nil || body["specialKey"] != nil else { return body }
        guard keyboard else { return nil }
        guard dedicated else { return body }
        var fields = body
        fields["interlayUseEdgeKeyboard"] = true
        fields["interlayEdgeSession"] = id
        return fields
    }

    func returnHeight(from device: String, packet: NetworkPacket) -> Double? {
        let fraction = packet.double(for: "interlayHeight", default: -1)
        guard deviceID == device, packet.type == MousepadPlugin.edgeReturn,
              packet.string(for: "interlayEdgeSession") == id,
              packet.has("interlayEnterLeft"), packet.bool(for: "interlayEnterLeft") == (side == .right),
              (0...1).contains(fraction) else { return nil }
        return fraction
    }
}

/// Keep the pointer under the panel without a cross-screen warp. Coordinates are
/// in AppKit points until the final conversion to Quartz display coordinates.
struct EdgePlacement {
    let frame: CGRect
    let side: EdgeTrigger.Side
    let entryY: CGFloat

    var panelOrigin: CGPoint {
        CGPoint(x: side == .left ? frame.minX : frame.maxX - 340, y: entryY - 22)
    }

    var anchor: CGPoint {
        CGPoint(x: side == .left ? frame.minX + 8 : frame.maxX - 8, y: entryY)
    }

    // Ignore a single discontinuous outward jump during the entry transition.
    // Trackpad motion and deliberate reversals still pass through.
    func isEntryJump(dx: Double, elapsed: TimeInterval) -> Bool {
        let outward = side == .left ? dx : -dx
        return elapsed < 0.4 && outward >= max(320, frame.width * 0.4)
    }
}

/// Only unpressed movement may survive a wake delay. Never replay clicks or
/// text into a field that gained focus during the transition.
struct EdgeWake {
    let token: EdgeToken
    let deadline: TimeInterval
    private(set) var motion = CGPoint.zero

    mutating func buffer(_ body: [String: Any], buttons: Int) {
        guard buttons == 0, body["scroll"] == nil,
              let dx = body["dx"] as? Double, let dy = body["dy"] as? Double else { return }
        motion.x += dx
        motion.y += dy
    }

    func matches(_ packet: NetworkPacket, from device: String) -> Bool {
        packet.type == MousepadPlugin.edgeReady && token.deviceID == device &&
            packet.string(for: "interlayEdgeSession") == token.id
    }
}
