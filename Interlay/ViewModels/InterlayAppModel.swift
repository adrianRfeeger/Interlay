//
//  InterlayAppModel.swift
//  Interlay
//
//  Root @Observable view model providing unified application state to SwiftUI surfaces.
//

import SwiftUI
import Observation
import Combine
import AppKit
import UserNotifications

public struct PairRequestViewModel: Identifiable, Sendable {
    public let id: String
    public let deviceName: String
    public let deviceType: DeviceType
    public let fingerprint: String?
    public let verificationCode: String?

    public init(id: String, deviceName: String, deviceType: DeviceType = .phone, fingerprint: String? = nil, verificationCode: String? = nil) {
        self.id = id
        self.deviceName = deviceName
        self.deviceType = deviceType
        self.fingerprint = fingerprint
        self.verificationCode = verificationCode
    }
}

@Observable
@MainActor
public final class InterlayAppModel {
    public static let shared = InterlayAppModel()

    public var connectedDevices: [DeviceViewModel] = []
    public var availableDevices: [DeviceViewModel] = []
    public var offlineDevices: [DeviceViewModel] = []
    public var incomingPairRequest: PairRequestViewModel?
    public var selectedDeviceId: String?
    @ObservationIgnored lazy var webAccess = WebAccess(model: self)
    var preferencesPage = SettingsTab.general
    var settingsTab: SettingsTab?
    @ObservationIgnored lazy var settingsModel: SettingsViewModel = {
        #if DEBUG
        if isMockMode { return .mock() }
        #endif
        return .shared
    }()
    public var isShowingConnectByIP = false
    public var isRunning: Bool = false
    public var notificationAuthStatus: UNAuthorizationStatus = .authorized

    public var isNotificationPermissionDenied: Bool {
        notificationAuthStatus == .denied
    }

    @ObservationIgnored private var cancellables = Set<AnyCancellable>()
    @ObservationIgnored private var deviceCache: [String: DeviceViewModel] = [:]
    @ObservationIgnored private var isMockMode: Bool = false

    /// Paired devices first (connected, then offline), as shown in the sidebar.
    public var pairedDevices: [DeviceViewModel] {
        connectedDevices + offlineDevices
    }

    public var allDevices: [DeviceViewModel] {
        connectedDevices + availableDevices + offlineDevices
    }

    public var selectedDevice: DeviceViewModel? {
        guard let id = selectedDeviceId else { return nil }
        return allDevices.first { $0.id == id }
    }

    /// The device the menu bar acts on: the selected one if connected, else the first connected.
    public var primaryDevice: DeviceViewModel? {
        if let selected = selectedDevice, selected.isConnected { return selected }
        return connectedDevices.first
    }

    public var statusMenuBarImageName: String {
        connectedDevices.isEmpty ? "MenuBarDisconnected" : "MenuBarConnected"
    }

    public var statusMenuBarSystemImageName: String {
        connectedDevices.isEmpty ? "iphone.slash" : "iphone.radiowaves.left.and.right"
    }

    public init(isMock: Bool = false) {
        self.isMockMode = isMock
        if !isMock {
            setupLiveSubscriptions()
            rebuildDeviceLists()
            checkNotificationStatus()
        }
    }

    private func setupLiveSubscriptions() {
        let service = InterlayService.shared

        service.$isRunning
            .receive(on: DispatchQueue.main)
            .sink { [weak self] running in self?.isRunning = running }
            .store(in: &cancellables)

        service.$incomingPairRequest
            .receive(on: DispatchQueue.main)
            .sink { [weak self] request in
                self?.incomingPairRequest = request.map {
                    PairRequestViewModel(
                        id: $0.info.deviceId,
                        deviceName: $0.info.deviceName,
                        deviceType: $0.info.deviceType,
                        fingerprint: $0.connection.peerCertificateFingerprint,
                        verificationCode: $0.connection.pairingVerificationCode
                    )
                }
            }
            .store(in: &cancellables)

        let deviceListChanges: [AnyPublisher<Void, Never>] = [
            service.$connectedDevices.map { _ in () }.eraseToAnyPublisher(),
            service.$discoveredDevices.map { _ in () }.eraseToAnyPublisher(),
            TrustStore.shared.$pairedDevices.map { _ in () }.eraseToAnyPublisher()
        ]
        Publishers.MergeMany(deviceListChanges)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] in self?.rebuildDeviceLists() }
            .store(in: &cancellables)

        let pluginChanges: [AnyPublisher<Void, Never>] = [
            service.batteryPlugin.objectWillChange.map { _ in () }.eraseToAnyPublisher(),
            service.connectivityReportPlugin.objectWillChange.map { _ in () }.eraseToAnyPublisher(),
            service.sharePlugin.objectWillChange.map { _ in () }.eraseToAnyPublisher(),
            service.smsPlugin.objectWillChange.map { _ in () }.eraseToAnyPublisher(),
            service.runCommandPlugin.objectWillChange.map { _ in () }.eraseToAnyPublisher(),
            service.mediaControlPlugin.objectWillChange.map { _ in () }.eraseToAnyPublisher(),
            service.remoteVolumePlugin.objectWillChange.map { _ in () }.eraseToAnyPublisher(),
            service.notificationPlugin.objectWillChange.map { _ in () }.eraseToAnyPublisher(),
            service.telephonyPlugin.history.objectWillChange.map { _ in () }.eraseToAnyPublisher(),
            service.contactsPlugin.objectWillChange.map { _ in () }.eraseToAnyPublisher()
        ]
        // objectWillChange fires before the value lands; hop a runloop turn and
        // coalesce bursts (a single SMS sync can publish hundreds of times).
        Publishers.MergeMany(pluginChanges)
            .debounce(for: .milliseconds(30), scheduler: DispatchQueue.main)
            .sink { [weak self] in self?.updateDevicePluginStates() }
            .store(in: &cancellables)
    }

    /// Returns the cached view model for `id`, creating it once.
    private func device(id: String, name: String, type: DeviceType, status: DeviceStatus) -> DeviceViewModel {
        let vm = deviceCache[id] ?? DeviceViewModel(id: id, name: name, deviceType: type, status: status)
        deviceCache[id] = vm
        if vm.name != name { vm.name = name }
        if vm.deviceType != type { vm.deviceType = type }
        if vm.status != status {
            vm.callSyncMessage = nil
            vm.nextCallSync = .distantPast
            vm.status = status
            vm.isAwaitingPairing = false
        }
        return vm
    }

    public func rebuildDeviceLists() {
        guard !isMockMode else { return }
        let service = InterlayService.shared
        let trustStore = TrustStore.shared

        var connected: [DeviceViewModel] = []
        var available: [DeviceViewModel] = []
        var offline: [DeviceViewModel] = []
        var connectedIds = Set<String>()

        // A connection only counts once its certificate has been verified.
        for (deviceId, conn) in service.connectedDevices where !conn.isDisconnected && conn.pairState == .paired {
            connectedIds.insert(deviceId)
            let paired = trustStore.pairedDevice(for: deviceId)
            let vm = device(
                id: deviceId,
                name: conn.peerDeviceInfo?.deviceName ?? paired?.deviceName ?? "Device",
                type: conn.peerDeviceInfo?.deviceType ?? paired?.deviceType ?? .phone,
                status: .connected
            )
            vm.supportsDial = conn.peerDeviceInfo?.incomingCapabilities.contains(TelephonyPlugin.dialType) == true
            vm.directCallHistory = conn.peerDeviceInfo?.incomingCapabilities.contains(TelephonyPlugin.historyRequest) == true
            wireConnectedActions(to: vm, connection: conn)
            if vm.photos.isEmpty, let cached = PhotosScanner.shared.loadCachedPhotos(for: deviceId) {
                vm.photos = cached
            }
            if vm.photos.isEmpty {
                refreshPhotos(for: vm)
            }
            connected.append(vm)
        }

        // Connected but not verified: never paired, or presenting a different
        // certificate than the pinned one (e.g. KDE Connect was reinstalled).
        // Either way the fix is to pair, so these show as nearby, not offline.
        let unverifiedIds = Set(service.connectedDevices.compactMap { id, conn in
            !conn.isDisconnected && conn.pairState != .paired ? id : nil
        })

        for (pairedId, paired) in trustStore.pairedDevices where !connectedIds.contains(pairedId) && !unverifiedIds.contains(pairedId) {
            let vm = device(id: pairedId, name: paired.deviceName, type: paired.deviceType, status: .offline)
            vm.lastSeen = paired.lastSeenDate
            vm.onUnpair = { [weak self] in self?.unpair(deviceId: pairedId) }
            if vm.photos.isEmpty, let cached = PhotosScanner.shared.loadCachedPhotos(for: pairedId) {
                vm.photos = cached
            }
            offline.append(vm)
        }

        for vm in connected + offline where vm.deviceType == .phone || vm.deviceType == .tablet {
            vm.onSyncCalls = { [weak self, weak vm] automatic in
                guard let vm else { return }
                self?.syncCalls(for: vm, automatic: automatic)
            }
        }
        for pairedId in trustStore.pairedDevices.keys {
            service.telephonyPlugin.history.load(pairedId)
            service.contactsPlugin.ensureLoaded(for: pairedId)
        }

        // Nearby, unpaired: anything heard through discovery, plus devices that
        // connected straight in without broadcasting first (common over
        // Tailscale or when the phone was given this Mac's address).
        var nearby: [String: DeviceInfo] = [:]
        for disc in service.discoveredDevices { nearby[disc.deviceId] = disc }
        for (deviceId, conn) in service.connectedDevices where !conn.isDisconnected && conn.pairState != .paired {
            if let info = conn.peerDeviceInfo { nearby[deviceId] = info }
        }
        let knownIds = connectedIds.union(Set(trustStore.pairedDevices.keys).subtracting(unverifiedIds))
        for info in nearby.values where !knownIds.contains(info.deviceId) {
            let vm = device(id: info.deviceId, name: info.deviceName, type: info.deviceType, status: .available)
            vm.calls = []
            vm.onSyncCalls = nil
            let nearbyId = info.deviceId
            vm.onPair = { [weak self] in
                vm.isAwaitingPairing = true
                self?.pair(with: nearbyId)
                if let conn = InterlayService.shared.connectedDevices[nearbyId] {
                    vm.pairingVerificationCode = conn.pairingVerificationCode
                }
            }
            if let conn = service.connectedDevices[info.deviceId] {
                vm.pairingVerificationCode = conn.pairingVerificationCode
            }
            available.append(vm)
        }

        let byName: (DeviceViewModel, DeviceViewModel) -> Bool = {
            $0.name.localizedStandardCompare($1.name) == .orderedAscending
        }
        for previous in pairedDevices where trustStore.pairedDevice(for: previous.id) == nil {
            previous.handset.forget()
        }
        connectedDevices = connected.sorted(by: byName)
        EdgeSession.shared.refresh(connectedDevices)
        availableDevices = available.sorted(by: byName)
        offlineDevices = offline.sorted(by: byName)

        updateDevicePluginStates()
        ShareInbox.shared.publishConnectedDevices(connectedDevices)
        PhoneFilesController.shared.update(
            paired: trustStore.pairedDevices.mapValues(\.deviceName),
            connected: connectedIds
        )

        if selectedDeviceId == nil || !allDevices.contains(where: { $0.id == selectedDeviceId }) {
            selectedDeviceId = connectedDevices.first?.id ?? offlineDevices.first?.id ?? availableDevices.first?.id
        }
    }

    private func syncCalls(for device: DeviceViewModel, automatic: Bool) {
        let service = InterlayService.shared
        guard device.status != .available, !device.isSyncingCalls, !automatic || device.nextCallSync <= .now,
              let pairing = service.trustStore.pairedDevice(for: device.id) else { return }
        func stillPaired() -> Bool {
            let current = service.trustStore.pairedDevice(for: device.id)
            return device.status != .available && current?.pairedDate == pairing.pairedDate &&
                current?.certificateFingerprint == pairing.certificateFingerprint
        }
        let connection = service.connection(for: device.id)
        let direct = device.directCallHistory
        if direct && connection == nil {
            device.callSyncMessage = TelephonyPlugin.SyncFailure.offline.localizedDescription
            return
        }
        if automatic && !direct { return }
        device.nextCallSync = .now.addingTimeInterval(30)
        device.isSyncingCalls = true
        device.callSyncMessage = nil
        Task {
            defer { device.isSyncingCalls = false }
            do {
                if direct, let connection {
                    let calls = try await service.telephonyPlugin.fetchHistory(connection, deviceId: device.id)
                    guard stillPaired(), service.connection(for: device.id) === connection else { return }
                    service.telephonyPlugin.history.mergePhoneHistory(calls, for: device.id)
                    device.callSyncMessage = "Synced recent calls through Interlay."
                    return
                }
                guard await BluetoothService.shared.requestAccessForFeature() else { throw PhoneHistoryError.permission }
                guard stillPaired() else { return }
                let address = connection?.pairState == .paired ? connection?.bluetoothAddress : nil
                let source = try BluetoothCallHistory(name: pairing.deviceName, address: address,
                                                      timeZone: device.handset.clock?.zone ?? .current)
                let calls = try await source.fetch()
                guard stillPaired() else { return }
                service.telephonyPlugin.history.mergePhoneHistory(calls, for: device.id)
                device.callSyncMessage = calls.isEmpty ? "The phone shared an empty call history." : "Synced from the phone over Bluetooth."
            } catch {
                if stillPaired() { device.callSyncMessage = error.localizedDescription }
            }
        }
    }

    private func wireConnectedActions(to vm: DeviceViewModel, connection: DeviceConnection) {
        let deviceId = vm.id
        let service = InterlayService.shared

        vm.onPing = { service.sendPing(to: deviceId) }
        vm.onShareClipboardText = { text in
            service.clipboardPlugin.broadcastClipboard(content: text, to: deviceId)
        }
        vm.onSendClipboard = {
            if let text = NSPasteboard.general.string(forType: .string) {
                service.clipboardPlugin.broadcastClipboard(content: text)
            }
        }
        vm.onSendFiles = { urls in service.sendFiles(urls, to: deviceId) }
        vm.onFindPhone = { service.ringPhone(deviceId) }
        vm.onLockDevice = { service.lockPhone(deviceId) }
        vm.supportsEdgeKeyboard = connection.peerDeviceInfo?.incomingCapabilities.contains(MousepadPlugin.edgeKeyboard) == true
        vm.supportsEdgeReady = connection.peerDeviceInfo?.outgoingCapabilities.contains(MousepadPlugin.edgeReady) == true
        vm.supportsEdgeReturn = connection.peerDeviceInfo?.outgoingCapabilities.contains(MousepadPlugin.edgeReturn) == true
        if connection.peerDeviceInfo?.incomingCapabilities.contains(MousepadPlugin.requestType) == true {
            vm.onRemoteInput = { [weak connection] body in
                guard let connection, connection.pairState == .paired, !connection.isDisconnected,
                      service.connection(for: deviceId) === connection else { return false }
                connection.send(packet: MousepadPlugin.request(body: body))
                return true
            }
        } else {
            vm.onRemoteInput = nil
        }
        let canLock = connection.peerDeviceInfo?.incomingCapabilities.contains("kdeconnect.lock.request") ?? false
        if vm.canLock != canLock { vm.canLock = canLock }
        // Tailscale addresses are in 100.64.0.0/10.
        let octets = connection.host.split(separator: ".").compactMap { Int($0) }
        let viaTailscale = octets.count == 4 && octets[0] == 100 && (64...127).contains(octets[1])
        if vm.isViaTailscale != viaTailscale { vm.isViaTailscale = viaTailscale }

        // LAN & Bluetooth addresses
        if vm.isViaUSB != (connection.route == .usb) { vm.isViaUSB = connection.route == .usb }
        let lan = connection.route == .network ? connection.host : nil
        if vm.lanAddress != lan { vm.lanAddress = lan }

        let btAddr = connection.bluetoothAddress ?? BluetoothService.shared.bluetoothAddress(forDeviceName: vm.name)
        if vm.bluetoothAddress != btAddr { vm.bluetoothAddress = btAddr }
        if vm.isViaBluetooth != connection.isViaBluetooth { vm.isViaBluetooth = connection.isViaBluetooth }
        vm.onUnpair = { service.unpair(deviceId: deviceId) }
        vm.onExecuteCommand = { cmdId in
            service.runCommandPlugin.startCommand(key: cmdId, connection: service.connectedDevices[deviceId])
        }
        vm.onSaveCommand = { command in
            let plugin = service.runCommandPlugin
            if plugin.commands.contains(where: { $0.id == command.id }) {
                plugin.updateCommand(command, connection: service.connectedDevices[deviceId])
            } else {
                plugin.addCommand(command, connection: service.connectedDevices[deviceId])
            }
        }
        vm.onDeleteCommand = { cmdId in
            service.runCommandPlugin.removeCommand(id: cmdId, connection: service.connectedDevices[deviceId])
        }
        vm.onSendSMS = { addresses, text, threadId, subId in
            guard let conn = service.connectedDevices[deviceId] else { return }
            service.smsPlugin.sendSMS(text: text, to: addresses, threadId: threadId, subId: subId, connection: conn)
        }
        vm.onRefreshMessages = {
            guard let conn = service.connectedDevices[deviceId] else { return }
            service.smsPlugin.requestAllConversations(connection: conn)
        }
        vm.onRefreshContacts = {
            guard let conn = service.connectedDevices[deviceId] else { return }
            service.contactsPlugin.requestSync(for: conn)
        }
        vm.onRefreshPhotos = { [weak self, weak vm] in
            guard let self, let vm else { return }
            self.refreshPhotos(for: vm, forceRescan: true)
        }
        vm.onOpenThread = { threadId in
            guard let conn = service.connectedDevices[deviceId] else { return }
            service.smsPlugin.requestConversation(threadId: threadId, connection: conn)
        }
        vm.onLoadEarlierMessages = { threadId in
            guard let conn = service.connectedDevices[deviceId] else { return }
            DispatchQueue.global(qos: .userInitiated).async {
                service.smsPlugin.requestEarlierMessages(threadId: threadId, connection: conn)
            }
        }
        vm.onSetVolume = { val in service.setPhoneVolume(Int(val * 100), deviceId: deviceId) }
        vm.onRefreshMedia = { service.refreshRemoteState(deviceId: deviceId) }
        vm.onSeek = { position in
            guard let connection = service.connectedDevices[deviceId] else { return }
            service.mediaControlPlugin.setPosition(position, connection: connection)
        }
        vm.onMediaAction = { action in service.mediaAction(action, deviceId: deviceId) }
        vm.onReplyToNotification = { notification, text in
            service.notificationPlugin.reply(to: notification, text: text)
        }
        vm.onDismissNotification = { notification in
            service.notificationPlugin.dismiss(notification)
        }
    }

    private func updateDevicePluginStates() {
        guard !isMockMode else { return }
        let service = InterlayService.shared

        for dev in pairedDevices {
            update(dev, \.calls, service.telephonyPlugin.history.entries[dev.id] ?? [])
        }
        for dev in connectedDevices {
            let id = dev.id
            // Assign only on change: this runs after every plugin update (a busy
            // SMS sync publishes hundreds of times) and each write re-renders.
            if let battery = service.batteryPlugin.deviceBatteries[id] {
                update(dev, \.batteryPercent, battery.currentCharge)
                update(dev, \.isCharging, battery.isCharging)
            }
            if let signal = service.connectivityReportPlugin.signalStrength[id] {
                update(dev, \.networkType, signal.networkType)
                update(dev, \.cellularSignalStrength, signal.strength)
            }
            let sims = (service.connectivityReportPlugin.subscriptions[id] ?? [:])
                .sorted { $0.key < $1.key }
                .enumerated()
                .map { PhoneSIM(id: $1.key, number: $0 + 1, networkType: $1.value.shortLabel) }
            update(dev, \.sims, sims)
            update(dev, \.transfers, service.sharePlugin.transfers.filter { $0.deviceId == id })
            let threads = service.smsPlugin.conversations[id]?.values.sorted { $0.lastDate > $1.lastDate } ?? []
            update(dev, \.smsThreads, threads)
            update(dev, \.contacts, service.contactsPlugin.books[id] ?? ContactBook())
            update(dev, \.commands, service.runCommandPlugin.commands)
            update(dev, \.notifications, service.notificationPlugin.notifications[id] ?? [])

            let nowPlaying = service.mediaControlPlugin.nowPlaying[id]
            update(dev, \.nowPlayingTitle, nowPlaying?.title)
            update(dev, \.nowPlayingArtist, nowPlaying?.artist)
            update(dev, \.nowPlayingAlbum, nowPlaying?.album)
            update(dev, \.nowPlayingIsPlaying, nowPlaying?.isPlaying ?? false)
            update(dev, \.timeline, nowPlaying?.timeline ?? PlaybackTimeline())
            dev.setAlbumArt(service.mediaControlPlugin.albumArt[id])

            // Same order as InterlayService.setPhoneVolume: the media player's
            // volume on a phone, a sink's on a desktop.
            let hasPlayer = !(service.mediaControlPlugin.players[id] ?? []).isEmpty
            let sinks = service.remoteVolumePlugin.sinks[id]
            if hasPlayer, let nowPlaying {
                update(dev, \.volume, Float(nowPlaying.volume) / 100)
                update(dev, \.isMuted, false)
            } else if let sink = sinks?.first(where: { $0.enabled }) ?? sinks?.first {
                update(dev, \.volume, Float(sink.fraction))
                update(dev, \.isMuted, sink.muted)
            }
            update(dev, \.canSetVolume, hasPlayer || !(sinks ?? []).isEmpty)
        }

        for dev in availableDevices {
            if let conn = service.connectedDevices[dev.id] {
                update(dev, \.pairingVerificationCode, conn.pairingVerificationCode)
            }
        }

        for dev in offlineDevices {
            let id = dev.id
            if let book = service.contactsPlugin.books[id] {
                update(dev, \.contacts, book)
            }
            update(dev, \.commands, service.runCommandPlugin.commands)
        }
    }

    private func update<Value: Equatable>(_ device: DeviceViewModel, _ keyPath: ReferenceWritableKeyPath<DeviceViewModel, Value>, _ value: Value) {
        if device[keyPath: keyPath] != value { device[keyPath: keyPath] = value }
    }

    // MARK: - Actions

    public func acceptIncomingPairRequest(_ request: PairRequestViewModel) {
        // The service clears its request when it accepts and the change reaches
        // us; clearing here too would hide a newer request it refused to accept.
        InterlayService.shared.acceptIncomingPairRequest(deviceId: request.id, fingerprint: request.fingerprint)
    }

    public func rejectIncomingPairRequest() {
        InterlayService.shared.rejectIncomingPairRequest()
        incomingPairRequest = nil
    }

    public func pair(with deviceId: String) {
        let service = InterlayService.shared
        if let info = service.connectedDevices[deviceId]?.peerDeviceInfo
            ?? service.discoveredDevices.first(where: { $0.deviceId == deviceId }) {
            service.requestPair(with: info)
        }
    }

    public func unpair(deviceId: String) {
        InterlayService.shared.unpair(deviceId: deviceId)
    }

    public func refreshPhotos(for device: DeviceViewModel, forceRescan: Bool = false) {
        if device.photos.isEmpty, let cached = PhotosScanner.shared.loadCachedPhotos(for: device.id) {
            device.photos = cached
        }

        // Avoid hammering NFS if we already have indexed photos unless explicitly requested
        if !device.photos.isEmpty && !forceRescan {
            return
        }

        // Even looking up the mount can wait on NFS while a handset sleeps.
        guard !device.isLoadingPhotos else { return }
        let drives = PhoneFilesController.shared
        guard let mount = drives.mountedURL(for: device.id) else {
            device.photoError = drives.mountError[device.id] ?? "Open Files and mount this device’s drive, then refresh Photos."
            return
        }
        device.isLoadingPhotos = true
        device.photoError = nil
        Task {
            defer { device.isLoadingPhotos = false }
            do {
                let folders = try await drives.storageFolders(for: device.id, refreshPhotos: forceRescan)
                let scanned = try await PhotosScanner.shared.scan(mountURL: mount, storageFolders: folders)
                guard drives.mountedURL(for: device.id) == mount, device.status == .connected else {
                    throw CocoaError(.fileReadUnknown)
                }
                PhotosScanner.shared.saveCachedPhotos(scanned, for: device.id)
                device.photos = scanned
            } catch {
                device.photoError = "Couldn’t read this device’s drive. Check file sharing on Android and refresh Photos. " + error.localizedDescription
            }
        }
    }

    public func refreshDiscovery(thorough: Bool = true) {
        guard !isMockMode else { return }
        InterlayService.shared.refreshDiscovery(thorough: thorough)
        checkNotificationStatus()
    }

    /// Adds a device by IPv4 address or host name; false if the name doesn't resolve.
    public func addManualPeer(address: String) async -> Bool {
        guard !isMockMode else { return true }
        return await InterlayService.shared.addManualPeer(address: address)
    }

    public func checkNotificationStatus() {
        guard !isMockMode else { return }
        UNUserNotificationCenter.current().getNotificationSettings { [weak self] settings in
            DispatchQueue.main.async {
                self?.notificationAuthStatus = settings.authorizationStatus
            }
        }
    }

    public func openNotificationSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension") {
            NSWorkspace.shared.open(url)
        }
    }
}

#if DEBUG
// MARK: - Mocks for Previews

extension InterlayAppModel {
    public static func mock() -> InterlayAppModel {
        let model = InterlayAppModel(isMock: true)
        model.isRunning = true
        model.connectedDevices = [.mockConnectedPhone(), .mockConnectedTablet()]
        model.availableDevices = [.mockAvailablePhone()]
        model.offlineDevices = [.mockOfflinePhone()]
        model.selectedDeviceId = "mock_phone"
        return model
    }

    public static func mockEmpty() -> InterlayAppModel {
        let model = InterlayAppModel(isMock: true)
        model.isRunning = true
        return model
    }

    public static func mockPairRequest() -> InterlayAppModel {
        let model = InterlayAppModel.mock()
        model.incomingPairRequest = PairRequestViewModel(
            id: "pair_req_dev",
            deviceName: DemoDevices.nearby,
            deviceType: .phone,
            fingerprint: "91:1a:ec:34:b7:ab:51:bf:3e:07:23:07:86:c0:af:3b:43:e6:47:ef:43:3a:fd:d7:50:bb:18:d6:46:86:ff:91"
        )
        return model
    }
}
#endif
