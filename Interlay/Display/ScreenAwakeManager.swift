import AppKit
import Foundation
import Observation

/// Manages the per-device "Keep Android screen awake" lease from macOS.
/// Off by default; prevents Android screen timeout without waking a sleeping or locked device,
/// and expires automatically on disconnect, Mac sleep, app termination, or lease timeout.
@MainActor
@Observable
public final class ScreenAwakeManager {
    public enum State: Equatable {
        case off
        case requesting
        case active
        case sleepingOnAndroid
        case lockedOnAndroid
        case pausedForMacSleep
        case unavailable(String)

        public var statusText: String {
            switch self {
            case .off:
                return "Off — Android uses its normal screen timeout."
            case .requesting:
                return "Requesting Android screen timeout hold…"
            case .active:
                return "Active — preventing screen timeout while unlocked."
            case .sleepingOnAndroid:
                return "Paused — Android screen is asleep (will not wake automatically)."
            case .lockedOnAndroid:
                return "Paused — unlock Android to keep its screen awake."
            case .pausedForMacSleep:
                return "Paused while this Mac is asleep."
            case .unavailable(let reason):
                return "Unavailable — \(reason)"
            }
        }

        public var isActiveHold: Bool {
            self == .active
        }
    }

    public static let shared = ScreenAwakeManager()

    public static let leaseDurationMs = 45_000
    public static let heartbeatInterval: Duration = .seconds(15)

    private let defaults: UserDefaults
    private let sendPacket: (String, NetworkPacket) -> Bool
    private let isDeviceCapable: (String) -> (connected: Bool, supported: Bool)
    private var states: [String: State] = [:]
    private var heartbeatTasks: [String: Task<Void, Never>] = [:]
    private var lastResponse: [String: ContinuousClock.Instant] = [:]
    private var macSleeping = false
    private var revision = 0

    public init(
        defaults: UserDefaults = .standard,
        isDeviceCapable: ((String) -> (connected: Bool, supported: Bool))? = nil,
        sendPacket: ((String, NetworkPacket) -> Bool)? = nil,
        observeWorkspace: Bool = true
    ) {
        self.defaults = defaults
        self.isDeviceCapable = isDeviceCapable ?? { deviceId in
            guard let conn = InterlayService.shared.connection(for: deviceId),
                  conn.pairState == .paired else {
                return (false, false)
            }
            let supported = conn.peerDeviceInfo?.incomingCapabilities.contains(VirtualDisplayPlugin.packetType) == true
            return (true, supported)
        }
        self.sendPacket = sendPacket ?? { deviceId, packet in
            guard let conn = InterlayService.shared.connection(for: deviceId),
                  conn.pairState == .paired,
                  conn.peerDeviceInfo?.incomingCapabilities.contains(VirtualDisplayPlugin.packetType) == true else {
                return false
            }
            conn.send(packet: packet)
            return true
        }

        if observeWorkspace {
            let ws = NSWorkspace.shared.notificationCenter
            for name in [NSWorkspace.willSleepNotification, NSWorkspace.screensDidSleepNotification,
                         NSWorkspace.sessionDidResignActiveNotification] {
                ws.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { self?.handleMacSleep() }
                }
            }
            for name in [NSWorkspace.didWakeNotification, NSWorkspace.screensDidWakeNotification,
                         NSWorkspace.sessionDidBecomeActiveNotification] {
                ws.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { self?.handleMacWake() }
                }
            }
            NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.releaseAllForShutdown() }
            }
        }
    }

    public static func preferenceKey(for deviceId: String) -> String {
        "interlay.display.keepAwake." + deviceId
    }

    public func isEnabled(for deviceId: String) -> Bool {
        _ = revision
        return defaults.bool(forKey: Self.preferenceKey(for: deviceId))
    }

    public func state(for deviceId: String) -> State {
        _ = revision
        let capability = isDeviceCapable(deviceId)
        guard isEnabled(for: deviceId) else {
            if !capability.connected { return .unavailable("connect your device first.") }
            if !capability.supported { return .unavailable("requires Interlay Connector on Android.") }
            return .off
        }
        if macSleeping { return .pausedForMacSleep }
        if !capability.connected { return .unavailable("device is disconnected.") }
        if !capability.supported { return .unavailable("requires Interlay Connector on Android.") }
        return states[deviceId] ?? .requesting
    }

    public func isAvailable(for deviceId: String) -> Bool {
        let capability = isDeviceCapable(deviceId)
        return capability.connected && capability.supported
    }

    public func setEnabled(_ enabled: Bool, for deviceId: String) {
        defaults.set(enabled, forKey: Self.preferenceKey(for: deviceId))
        revision += 1
        if enabled {
            startLeaseIfPossible(for: deviceId)
        } else {
            stopLease(for: deviceId, sendRelease: true)
            states[deviceId] = .off
        }
    }

    public func onDeviceConnected(_ deviceId: String) {
        revision += 1
        if isEnabled(for: deviceId), !macSleeping {
            startLeaseIfPossible(for: deviceId)
        }
    }

    public func onDeviceDisconnected(_ deviceId: String) {
        stopLease(for: deviceId, sendRelease: false)
        states[deviceId] = nil
        revision += 1
    }

    public func handleRemoteState(from deviceId: String, remoteState: String) {
        guard heartbeatTasks[deviceId] != nil, isEnabled(for: deviceId), !macSleeping else { return }
        switch remoteState {
        case "active":
            states[deviceId] = .active
        case "sleeping":
            states[deviceId] = .sleepingOnAndroid
        case "locked":
            states[deviceId] = .lockedOnAndroid
        case "off":
            states[deviceId] = .off
        case "unavailable":
            states[deviceId] = .unavailable("Android could not keep the screen awake.")
        default:
            return
        }
        lastResponse[deviceId] = .now
        revision += 1
    }

    public func handleMacSleep() {
        guard !macSleeping else { return }
        macSleeping = true
        for deviceId in Array(heartbeatTasks.keys) {
            stopLease(for: deviceId, sendRelease: true)
            states[deviceId] = .pausedForMacSleep
        }
        revision += 1
    }

    public func handleMacWake() {
        guard macSleeping else { return }
        macSleeping = false
        revision += 1
        for device in TrustStore.shared.pairedDevices.keys where isEnabled(for: device) {
            startLeaseIfPossible(for: device)
        }
    }

    public func releaseAllForShutdown() {
        for deviceId in Array(heartbeatTasks.keys) {
            stopLease(for: deviceId, sendRelease: true)
        }
        states.removeAll()
    }

    @discardableResult
    public func sendKeepAwakePacket(for deviceId: String, enabled: Bool) -> Bool {
        let packet = NetworkPacket(
            type: VirtualDisplayPlugin.packetType,
            body: [
                "action": "keepAwake",
                "enabled": enabled,
                "wakeIfSleeping": false,
                "leaseMs": Self.leaseDurationMs
            ]
        )
        return sendPacket(deviceId, packet)
    }

    private func startLeaseIfPossible(for deviceId: String) {
        stopLease(for: deviceId, sendRelease: false)
        guard !macSleeping else {
            states[deviceId] = .pausedForMacSleep
            return
        }
        let capability = isDeviceCapable(deviceId)
        guard capability.connected, capability.supported else {
            states[deviceId] = nil
            return
        }
        states[deviceId] = .requesting
        lastResponse[deviceId] = .now
        renewLease(for: deviceId)
        heartbeatTasks[deviceId] = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: Self.heartbeatInterval)
                guard !Task.isCancelled, let self else { return }
                guard self.isEnabled(for: deviceId), !self.macSleeping else { return }
                self.renewLease(for: deviceId)
            }
        }
    }

    func renewLease(for deviceId: String, now: ContinuousClock.Instant = .now) {
        guard let last = lastResponse[deviceId] else { return }
        if !sendKeepAwakePacket(for: deviceId, enabled: true) {
            states[deviceId] = .unavailable("could not send the screen timeout request.")
        } else if last.duration(to: now) >= .milliseconds(Self.leaseDurationMs) {
            states[deviceId] = .unavailable("Android has not confirmed the screen timeout request.")
        }
    }

    private func stopLease(for deviceId: String, sendRelease: Bool) {
        lastResponse[deviceId] = nil
        heartbeatTasks[deviceId]?.cancel()
        heartbeatTasks[deviceId] = nil
        if sendRelease {
            _ = sendKeepAwakePacket(for: deviceId, enabled: false)
        }
    }
}
