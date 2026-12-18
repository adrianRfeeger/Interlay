import Foundation
import Testing
@testable import Interlay

@MainActor
struct ScreenAwakeTests {
    @Test func defaultsToOffAndShowsUnavailableWhenDisconnectedOrUnsupported() throws {
        let suite = "ScreenAwakeTests-" + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        var capability = (connected: false, supported: false)
        var sent: [(String, NetworkPacket)] = []
        let manager = ScreenAwakeManager(
            defaults: defaults,
            isDeviceCapable: { _ in capability },
            sendPacket: { id, pkt in sent.append((id, pkt)); return true },
            observeWorkspace: false
        )

        #expect(!manager.isEnabled(for: "tab"))
        #expect(!manager.isAvailable(for: "tab"))
        #expect(manager.state(for: "tab") == .unavailable("connect your device first."))

        capability = (true, false)
        #expect(!manager.isAvailable(for: "tab"))
        #expect(manager.state(for: "tab") == .unavailable("requires Interlay Connector on Android."))

        capability = (true, true)
        #expect(manager.isAvailable(for: "tab"))
        #expect(manager.state(for: "tab") == .off)
        #expect(sent.isEmpty)
    }

    @Test func leasePreventsTimeoutWithoutForcingWakeAndReleasesOnSleepDisconnectOrToggleOff() throws {
        let suite = "ScreenAwakeLease-" + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        var capability = (connected: true, supported: true)
        var sent: [NetworkPacket] = []
        let manager = ScreenAwakeManager(
            defaults: defaults,
            isDeviceCapable: { _ in capability },
            sendPacket: { _, pkt in sent.append(pkt); return true },
            observeWorkspace: false
        )

        manager.setEnabled(true, for: "phone")
        #expect(manager.isEnabled(for: "phone"))
        #expect(manager.state(for: "phone") == .requesting)
        #expect(sent.count == 1)
        #expect(sent[0].string(for: "action") == "keepAwake")
        #expect(sent[0].bool(for: "enabled") == true)
        #expect(sent[0].bool(for: "wakeIfSleeping") == false)
        #expect(sent[0].int(for: "leaseMs") == ScreenAwakeManager.leaseDurationMs)

        // Android reports sleeping (never woken automatically), then locked, then active once unlocked.
        manager.handleRemoteState(from: "phone", remoteState: "sleeping")
        #expect(manager.state(for: "phone") == .sleepingOnAndroid)
        #expect(!manager.state(for: "phone").isActiveHold)

        manager.handleRemoteState(from: "phone", remoteState: "locked")
        #expect(manager.state(for: "phone") == .lockedOnAndroid)

        manager.handleRemoteState(from: "phone", remoteState: "active")
        #expect(manager.state(for: "phone") == .active)
        #expect(manager.state(for: "phone").isActiveHold)

        // Mac sleep immediately sends enabled=false release packet.
        manager.handleMacSleep()
        #expect(manager.state(for: "phone") == .pausedForMacSleep)
        #expect(sent.last?.bool(for: "enabled") == false)

        // Disconnect clears active hold and shows unavailable while preserving user's preference for reconnect.
        capability = (false, false)
        manager.handleMacWake()
        manager.onDeviceDisconnected("phone")
        #expect(manager.isEnabled(for: "phone"))
        #expect(manager.state(for: "phone") == .unavailable("device is disconnected."))

        // Reconnect resumes lease request, and turning off sends explicit release.
        capability = (true, true)
        manager.onDeviceConnected("phone")
        #expect(sent.last?.bool(for: "enabled") == true)

        manager.setEnabled(false, for: "phone")
        #expect(!manager.isEnabled(for: "phone"))
        #expect(manager.state(for: "phone") == .off)
        #expect(sent.last?.bool(for: "enabled") == false)
    }

    @Test func staleRepliesAndFailedRenewalsCannotClaimAnActiveHold() throws {
        let suite = "ScreenAwakeFailure-" + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        var canSend = false
        let manager = ScreenAwakeManager(
            defaults: defaults, isDeviceCapable: { _ in (true, true) },
            sendPacket: { _, _ in canSend }, observeWorkspace: false
        )
        defer { manager.releaseAllForShutdown() }
        manager.setEnabled(true, for: "phone")
        #expect(manager.state(for: "phone") == .unavailable("could not send the screen timeout request."))
        canSend = true
        manager.onDeviceConnected("phone")
        manager.handleRemoteState(from: "phone", remoteState: "active")
        manager.renewLease(for: "phone", now: .now + .seconds(46))
        #expect(!manager.state(for: "phone").isActiveHold)
        manager.handleRemoteState(from: "phone", remoteState: "active")
        #expect(manager.state(for: "phone").isActiveHold)
        canSend = false
        manager.renewLease(for: "phone")
        #expect(!manager.state(for: "phone").isActiveHold)
        canSend = true
        manager.handleRemoteState(from: "phone", remoteState: "active")
        manager.handleRemoteState(from: "phone", remoteState: "unavailable")
        #expect(!manager.state(for: "phone").isActiveHold)
        manager.onDeviceDisconnected("phone")
        manager.handleRemoteState(from: "phone", remoteState: "active")
        #expect(!manager.state(for: "phone").isActiveHold)
    }
}
