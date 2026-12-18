//
//  TelephonyPlugin.swift
//  Interlay
//

import AppKit
import UserNotifications

/// Incoming call and messaging events from the phone.
///
/// The peer sends `kdeconnect.telephony` with `event` set to `ringing`,
/// `missedCall`, `talking` or `sms`, plus `phoneNumber`, and `contactName` and
/// a JPEG `phoneThumbnail` when the phone knows the caller. `isCancel` marks a
/// previously announced event as no longer relevant.
public final class TelephonyPlugin: InterlayPlugin, @unchecked Sendable {
    static let requestMuteType = "kdeconnect.telephony.request_mute"
    static let callCategory = "INTERLAY_CALL_CATEGORY"
    static let muteAction = "INTERLAY_MUTE_RINGER_ACTION"

    public let supportedPacketTypes = ["kdeconnect.telephony", "interlay.calls.history", "interlay.calls.dial.result"]

    static let dialType = "interlay.calls.dial"

    static func dialNumber(_ input: String) -> String? {
        guard input.utf8.count <= 64 else { return nil }
        let number = input.filter { !" ()-.".contains($0) }
        let digits = number.hasPrefix("+") ? number.dropFirst() : number[...]
        guard (1...15).contains(digits.count), digits.utf8.allSatisfy({ (48...57).contains($0) }) else { return nil }
        return number
    }

    private struct DialRequest {
        let id: String
        let connection: DeviceConnection
        let continuation: CheckedContinuation<String, Never>
    }
    private var dialRequests: [String: DialRequest] = [:]

    func requestDial(_ input: String, deviceId: String) async -> String {
        guard let number = Self.dialNumber(input),
              let connection = InterlayService.shared.connection(for: deviceId),
              !connection.isDisconnected, connection.pairState == .paired,
              connection.peerDeviceInfo?.deviceId == deviceId,
              connection.peerDeviceInfo?.incomingCapabilities.contains(Self.dialType) == true,
              dialRequests[deviceId] == nil else { return "offline" }
        let id = UUID().uuidString
        return await withCheckedContinuation { continuation in
            dialRequests[deviceId] = DialRequest(id: id, connection: connection, continuation: continuation)
            connection.send(packet: NetworkPacket(type: Self.dialType, body: ["number": number, "requestId": id]))
            Task {
                try? await Task.sleep(for: .seconds(10))
                guard dialRequests[deviceId]?.id == id else { return }
                dialRequests.removeValue(forKey: deviceId)?.continuation.resume(returning: "timeout")
            }
        }
    }

    let history = CallHistory()

    static let historyRequest = "interlay.calls.request"
    private struct Request {
        let id: String
        let connection: DeviceConnection
        let continuation: CheckedContinuation<[CallEntry], Error>
    }
    private var pending: [String: Request] = [:]

    enum SyncFailure: LocalizedError {
        case disabled, permission, invalid, offline, timeout
        var errorDescription: String? {
            switch self {
            case .disabled: "Enable “Share recent calls with Interlay” in Android’s Telephony notifier settings, then sync again."
            case .permission: "Allow call log access for the Android companion, then sync again."
            case .invalid: "Android couldn’t provide a readable call history. Try syncing again."
            case .offline: "Reconnect the Android companion to sync calls."
            case .timeout: "Android didn’t respond. Check the Telephony plugin and sync again."
            }
        }
    }

    static func decodeHistory(_ packet: NetworkPacket) throws -> [CallEntry] {
        switch packet.string(for: "error") {
        case "disabled": throw SyncFailure.disabled
        case "permission": throw SyncFailure.permission
        case nil: break
        default: throw SyncFailure.invalid
        }
        struct Row: Decodable {
            let date: Int64
            let number: String?
            let kind: CallEntry.Kind
        }
        guard let json = packet.string(for: "calls"), json.utf8.count <= 32768,
              let rows = try? JSONDecoder().decode([Row].self, from: Data(json.utf8)),
              rows.count <= 50 else { throw SyncFailure.invalid }
        return try rows.map {
            guard $0.date > 0, ($0.number?.count ?? 0) <= 64,
                  [.incoming, .outgoing, .missed].contains($0.kind) else { throw SyncFailure.invalid }
            return CallEntry(date: Date(timeIntervalSince1970: Double($0.date) / 1000),
                             kind: $0.kind, number: $0.number, fromPhone: true)
        }
    }

    func fetchHistory(_ connection: DeviceConnection, deviceId: String) async throws -> [CallEntry] {
        guard connection.pairState == .paired, pending[deviceId] == nil,
              InterlayService.shared.connection(for: deviceId) === connection else { throw SyncFailure.offline }
        let id = UUID().uuidString
        return try await withCheckedThrowingContinuation { continuation in
            pending[deviceId] = Request(id: id, connection: connection, continuation: continuation)
            connection.send(packet: NetworkPacket(type: Self.historyRequest, body: ["requestId": id]))
            Task {
                try? await Task.sleep(for: .seconds(12))
                guard pending[deviceId]?.id == id else { return }
                pending.removeValue(forKey: deviceId)?.continuation.resume(throwing: SyncFailure.timeout)
            }
        }
    }

    public init() {}

    public func onConnected(connection: DeviceConnection) {
        if let id = connection.peerDeviceInfo?.deviceId { history.disconnect(id) }
    }

    public func onDisconnected(connection: DeviceConnection) {
        if let id = connection.peerDeviceInfo?.deviceId, dialRequests[id]?.connection === connection {
            dialRequests.removeValue(forKey: id)?.continuation.resume(returning: "offline")
        }
        if let id = connection.peerDeviceInfo?.deviceId, pending[id]?.connection === connection {
            pending.removeValue(forKey: id)?.continuation.resume(throwing: SyncFailure.offline)
        }
        if let id = connection.peerDeviceInfo?.deviceId { history.disconnect(id) }
    }

    public func handlePacket(connection: DeviceConnection, packet: NetworkPacket) {
        if packet.type == "interlay.calls.dial.result" {
            guard let id = connection.peerDeviceInfo?.deviceId, connection.pairState == .paired,
                  InterlayService.shared.connection(for: id) === connection,
                  let request = dialRequests[id], request.connection === connection,
                  request.id == packet.string(for: "requestId") else { return }
            dialRequests[id] = nil
            request.continuation.resume(returning: packet.string(for: "status") ?? "unknown")
            return
        }
        if packet.type == "interlay.calls.history" {
            guard let id = connection.peerDeviceInfo?.deviceId, connection.pairState == .paired,
                  InterlayService.shared.connection(for: id) === connection,
                  let request = pending[id], request.connection === connection,
                  request.id == packet.string(for: "requestId") else { return }
            pending[id] = nil
            request.continuation.resume(with: Result { try Self.decodeHistory(packet) })
            return
        }
        guard packet.type == "kdeconnect.telephony",
              let deviceId = connection.peerDeviceInfo?.deviceId else { return }

        if connection.pairState == .paired, InterlayService.shared.connection(for: deviceId) === connection {
            history.record(packet, for: deviceId)
        }
        let event = packet.string(for: "event") ?? ""
        let identifier = "interlay-telephony-\(deviceId)-\(event)"
        let isCall = event == "ringing" || event == "talking"
        InterlayLog("[TelephonyPlugin] \(event)\(packet.bool(for: "isCancel") ? " cancelled" : "") from \(connection.peerDeviceInfo?.deviceName ?? deviceId)")

        // A cancel retracts what was posted for this event; for a call, it ended.
        if packet.bool(for: "isCancel") {
            UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: [identifier])
            if isCall {
                Task { @MainActor in
                    CallMediaPauser.shared.callEnded(deviceId)
                    CallCard.shared.ended(deviceId: deviceId)
                }
            }
            return
        }
        if isCall {
            Task { @MainActor in CallMediaPauser.shared.callStarted(deviceId) }
        }

        // The phone's own contact name wins; otherwise Interlay's copy of the
        // contacts; otherwise the number.
        let number = packet.string(for: "phoneNumber")
        let contact = number.flatMap { InterlayService.shared.contactsPlugin.contactNow(for: $0, on: deviceId) }
        let name = packet.string(for: "contactName").flatMap { $0.isEmpty ? nil : $0 } ?? contact?.name
        let who = name ?? number ?? "Unknown number"
        let photo = packet.string(for: "phoneThumbnail").flatMap { Data(base64Encoded: $0, options: .ignoreUnknownCharacters) }
            ?? contact?.photo

        // Calls go to the floating card instead of a banner; a missed call
        // closes it and is posted as usual.
        if CallCard.isEnabled, event == "ringing" || event == "talking" || event == "missedCall" {
            let caller = CallCard.Caller(
                name: who, isContact: name != nil, number: name != nil ? number : nil,
                photo: photo.flatMap(NSImage.init(data:)),
                deviceName: connection.peerDeviceInfo?.deviceName ?? "your phone"
            )
            Task { @MainActor in
                switch event {
                case "ringing": CallCard.shared.ringing(deviceId: deviceId, caller: caller)
                case "talking": CallCard.shared.talking(deviceId: deviceId, caller: caller)
                default: CallCard.shared.missed(deviceId: deviceId)
                }
            }
            if event != "missedCall" { return }
        }

        let content = UNMutableNotificationContent()
        switch event {
        case "ringing":
            content.title = who
            content.subtitle = "Incoming call"
            if name != nil, let number { content.body = number }
            content.sound = .default
            content.interruptionLevel = .timeSensitive
            content.categoryIdentifier = Self.callCategory
            content.userInfo = ["deviceId": deviceId]
        case "missedCall":
            content.title = who
            content.subtitle = "Missed call"
            if name != nil, let number { content.body = number }
            content.sound = .default
        case "talking":
            content.title = who
            content.subtitle = "Call in progress"
        case "sms":
            content.title = "Message from \(who)"
            content.body = packet.string(for: "messageBody") ?? ""
        default:
            InterlayLog("[TelephonyPlugin] Ignoring unknown telephony event '\(event)'")
            return
        }
        if let photo, let attachment = Self.attachment(photo) {
            content.attachments = [attachment]
        }

        let request = UNNotificationRequest(identifier: identifier, content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request) { error in
            if let error {
                InterlayLog("[TelephonyPlugin] Failed to post notification: \(error)")
            }
        }
    }

    /// Asks the phone to silence its ringer, from the incoming-call notification.
    static func muteRinger(deviceId: String) {
        guard let connection = InterlayService.shared.connection(for: deviceId) else { return }
        connection.send(packet: NetworkPacket(type: requestMuteType))
        InterlayLog("[TelephonyPlugin] Asked the phone to mute its ringer")
    }

    /// The caller's photo as a notification attachment. The notification
    /// center moves the file into its own store.
    private static func attachment(_ photo: Data) -> UNNotificationAttachment? {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("interlay-caller-\(UUID().uuidString).jpg")
        guard (try? photo.write(to: url)) != nil else { return nil }
        return try? UNNotificationAttachment(identifier: "photo", url: url, options: nil)
    }
}
