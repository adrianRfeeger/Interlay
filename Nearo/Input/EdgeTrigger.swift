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
        guard frame.contains(point), distance <= 0.5,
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
        fields["nearoUseEdgeKeyboard"] = true
        fields["nearoEdgeSession"] = id
        return fields
    }

    func returnHeight(from device: String, packet: NetworkPacket) -> Double? {
        let fraction = packet.double(for: "nearoHeight", default: -1)
        guard deviceID == device, packet.type == MousepadPlugin.edgeReturn,
              packet.string(for: "nearoEdgeSession") == id,
              packet.has("nearoEnterLeft"), packet.bool(for: "nearoEnterLeft") == (side == .right),
              (0...1).contains(fraction) else { return nil }
        return fraction
    }
}
