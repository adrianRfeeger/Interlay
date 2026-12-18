import AppKit
import CoreBluetooth
import CoreAudio
@preconcurrency import IOBluetooth
import Observation

struct HandsFreePeer: Equatable {
    let name: String
    let address: String

    static func normalize(_ value: String) -> String {
        value.replacingOccurrences(of: "-", with: ":").uppercased()
    }

    // The same Bluetooth address can appear twice in macOS. Never use a
    // partial name match or fall back to a name after an address mismatch.
    static func resolve(_ peers: [Self], name: String, address: String?) -> String? {
        let matches = Set(peers.compactMap { peer -> String? in
            let key = normalize(peer.address)
            guard !key.isEmpty else { return nil }
            if let address { return key == normalize(address) ? key : nil }
            return !name.isEmpty && peer.name.caseInsensitiveCompare(name) == .orderedSame ? key : nil
        })
        return matches.count == 1 ? matches.first : nil
    }
}

struct HandsFreeCall {
    let active: Int32
    let setup: Int32
    let held: Int32
    var eligible: Bool { active == 1 && setup == 0 && held == 0 }
}

@MainActor
protocol HandsFreeLink: AnyObject {
    var connected: Bool { get }
    var voiceOpen: Bool { get }
    var call: HandsFreeCall { get }
    func connect(name: String, address: String?) async throws
    func useMac()
    func usePhone()
    func close()
}

@MainActor
final class MacHandsFreeLink: NSObject, HandsFreeLink, @preconcurrency CBCentralManagerDelegate, IOBluetoothHandsFreeDeviceDelegate {
    private var radio: CBCentralManager?
    private var session: IOBluetoothHandsFreeDevice?
    private var ready = false
    private var discovery: IOReturn?
    var connected: Bool { session?.isConnected == true }
    var voiceOpen: Bool { session?.isSCOConnected() == true }
    var call: HandsFreeCall {
        HandsFreeCall(active: session?.indicator(IOBluetoothHandsFreeIndicatorCall) ?? -1,
                      setup: session?.indicator(IOBluetoothHandsFreeIndicatorCallSetup) ?? -1,
                      held: session?.indicator(IOBluetoothHandsFreeIndicatorCallHeld) ?? -1)
    }

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        ready = central.state == .poweredOn
    }

    @objc nonisolated func sdpQueryComplete(_ phone: IOBluetoothDevice, status: IOReturn) {
        Task { @MainActor in self.discovery = status }
    }

    private func wait(seconds: Int, until condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(seconds)
        while !condition() {
            try Task.checkCancellation()
            guard ContinuousClock.now < deadline else { throw HandsFreeAudio.Failure.connection }
            try await Task.sleep(for: .milliseconds(100))
        }
        try Task.checkCancellation()
    }

    func connect(name: String, address: String?) async throws {
        guard CBManager.authorization == .allowedAlways else { throw HandsFreeAudio.Failure.permission }
        let devices = (IOBluetoothDevice.pairedDevices() as? [IOBluetoothDevice] ?? []).filter { $0.isPaired() }
        let peers = devices.map { HandsFreePeer(name: $0.name ?? "", address: $0.addressString ?? "") }
        guard let target = HandsFreePeer.resolve(peers, name: name, address: address),
              let phone = devices.first(where: { HandsFreePeer.normalize($0.addressString ?? "") == target })
        else { throw HandsFreeAudio.Failure.pairing }

        // Opening RFCOMM before the powered-on callback silently failed on macOS 27.
        radio = CBCentralManager(delegate: self, queue: .main, options: [CBCentralManagerOptionShowPowerAlertKey: false])
        try await wait(seconds: 5) { ready }
        let gateway = IOBluetoothSDPUUID(uuid16: 0x111F)!
        if !phone.isConnected() || phone.getServiceRecord(for: gateway) == nil {
            guard phone.performSDPQuery(self, uuids: [gateway]) == kIOReturnSuccess else {
                throw HandsFreeAudio.Failure.connection
            }
            try await wait(seconds: 25) {
                discovery != nil || (phone.isConnected() && phone.getServiceRecord(for: gateway) != nil)
            }
            if let discovery, discovery != kIOReturnSuccess { throw HandsFreeAudio.Failure.connection }
        }
        guard phone.getServiceRecord(for: gateway) != nil,
              let link = IOBluetoothHandsFreeDevice(device: phone, delegate: self),
              !link.isConnected, !link.isSCOConnected() else { throw HandsFreeAudio.Failure.connection }
        session = link
        link.connect()
        try await wait(seconds: 20) { connected }
    }

    func useMac() { session?.transferAudioToComputer() }
    func usePhone() { session?.transferAudioToPhone() }
    func close() {
        session?.disconnect()
        session?.delegate = nil
        session = nil
        radio = nil
    }

    static func builtInAudio() -> Bool {
        [kAudioHardwarePropertyDefaultInputDevice, kAudioHardwarePropertyDefaultOutputDevice].allSatisfy { selector in
            var property = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal,
                                                       mElement: kAudioObjectPropertyElementMain)
            var device: AudioDeviceID = 0
            var size = UInt32(MemoryLayout<AudioDeviceID>.size)
            guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &property, 0, nil, &size, &device) == noErr else { return false }
            property.mSelector = kAudioDevicePropertyTransportType
            var transport: UInt32 = 0
            return AudioObjectGetPropertyData(device, &property, 0, nil, &size, &transport) == noErr &&
                transport == kAudioDeviceTransportTypeBuiltIn
        }
    }
}

@MainActor @Observable
final class HandsFreeAudio {
    enum Failure: Error { case pairing, permission, connection, call, route, voice }
    enum State: Equatable { case idle, connecting, transferring, open, failed(Failure) }
    static let shared = HandsFreeAudio()
    private(set) var state: State = .idle
    private(set) var owner: String?
    private var task: Task<Void, Never>?
    private var link: (any HandsFreeLink)?
    private var requested = false
    private var returning: (any HandsFreeLink)?
    var isReturning: Bool { returning != nil }

    func start(id: String, name: String, address: String?, link: any HandsFreeLink,
               authorize: @escaping @MainActor () async -> Bool,
               valid: @escaping @MainActor () -> Bool,
               builtIn: @escaping @MainActor () -> Bool = MacHandsFreeLink.builtInAudio) {
        guard owner == nil, !isReturning else { return }
        owner = id
        state = .connecting
        self.link = link
        task = Task { @MainActor in
            do {
                try Task.checkCancellation()
                guard valid() else { throw Failure.connection }
                guard builtIn() else { throw Failure.route }
                guard await authorize() else { throw Failure.permission }
                try Task.checkCancellation()
                guard valid() else { throw Failure.connection }
                try await link.connect(name: name, address: address)
                try Task.checkCancellation()
                guard valid(), link.connected else { throw Failure.connection }
                guard link.call.eligible, !link.voiceOpen else { throw Failure.call }
                guard builtIn() else { throw Failure.route }
                state = .transferring
                requested = true
                link.useMac()
                let deadline = ContinuousClock.now + .seconds(10)
                while true {
                    try Task.checkCancellation()
                    guard valid(), link.connected else { throw Failure.connection }
                    guard link.call.eligible else { stop(); return }
                    if link.voiceOpen {
                        state = .open
                    } else if state == .open || ContinuousClock.now >= deadline {
                        throw Failure.voice
                    }
                    try await Task.sleep(for: .milliseconds(250))
                }
            } catch {
                guard !Task.isCancelled else { return }
                stop()
                state = .failed(error as? Failure ?? .connection)
            }
        }
    }

    func stop() {
        task?.cancel()
        task = nil
        if requested, let link, link.connected {
            link.usePhone()
            if link.voiceOpen {
                // The return command is asynchronous. Keep RFCOMM alive until
                // SCO closes, but do not hold a failed session indefinitely.
                returning = link
                Task { @MainActor in
                    let deadline = ContinuousClock.now + .seconds(3)
                    while link.connected && link.voiceOpen && ContinuousClock.now < deadline {
                        try? await Task.sleep(for: .milliseconds(100))
                    }
                    let unconfirmed = link.voiceOpen
                    link.close()
                    returning = nil
                    if unconfirmed { state = .failed(.voice) }
                }
            } else {
                link.close()
            }
        } else {
            link?.close()
        }
        requested = false
        link = nil
        owner = nil
        state = .idle
    }
}
