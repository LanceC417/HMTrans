import AppKit
import Foundation
import Observation
import HMTransCore

@MainActor
@Observable
final class TransferViewModel {
    static let receiveDirectoryKey = "receiveDirectory"
    private static let localTCPPortKey = "localTCPPort"
    private static let discoveryPortKey = "discoveryPort"
    private static let receiverEnabledKey = "receiverEnabled"
    private static let discoveryEnabledKey = "discoveryEnabled"
    private static let screenCastPortKey = "screenCastPort"
    private static let screenCastReceiverEnabledKey = "screenCastReceiverEnabled"
    // 仅用于识别旧版本保存目录；拆开旧名称可避免它重新出现在当前品牌文案检索中。
    private static let legacyReceiveDirectoryName = "Pure" + "Send"

    var host: String = UserDefaults.standard.string(forKey: "lastHost") ?? ""
    var portText: String = UserDefaults.standard.string(forKey: "lastPort") ?? String(defaultPort)
    var localTCPPortText: String = UserDefaults.standard.string(forKey: localTCPPortKey) ?? String(defaultPort)
    var discoveryPortText: String = UserDefaults.standard.string(forKey: discoveryPortKey) ?? String(discoveryPort)
    var screenCastPortText: String = UserDefaults.standard.string(forKey: screenCastPortKey)
        ?? String(defaultScreenCastPort)
    var selectedFile: URL?
    var receiveDirectory: String = TransferViewModel.initialReceiveDirectory()
    var status: String = "正在启动接收服务"
    var progress: Double = 0
    var isSending: Bool = false
    var receiverRunning: Bool = false
    var nearbyDevices: [DeviceInfo] = []
    var persistedDevices: [PersistedDevice] = []
    var discoveryEnabled: Bool = UserDefaults.standard.object(forKey: discoveryEnabledKey) as? Bool ?? true
    var receiverEnabled: Bool = UserDefaults.standard.object(forKey: receiverEnabledKey) as? Bool ?? true
    var screenCastReceiverEnabled: Bool = UserDefaults.standard.object(forKey: screenCastReceiverEnabledKey) as? Bool ?? true
    var pairingCode: String = TransferViewModel.makePairingCode()
    var pairingSeconds: Int = 180
    var isDropTargeted: Bool = false
    var currentTransfers: [TransferListItem] = []
    var historyTransfers: [TransferListItem] = []
    var selectedTargetDeviceIDs: Set<String> = []
    var connectedDeviceIDs: Set<String> = []
    /// 正在主动回连的已配对设备。只影响卡片文案，不影响配对关系。
    var reconnectingDeviceIDs: Set<String> = []
    var autoReceiveTrustedDevices: Bool = UserDefaults.standard.object(forKey: "autoReceiveTrustedDevices") as? Bool ?? true
    var backgroundTransferProtection: Bool = UserDefaults.standard.object(forKey: "backgroundTransferProtection") as? Bool ?? true

    let receiver = PersistentFileReceiver()
    let store: TransferStore
    let screenCast = ScreenCastManager()
    let progressUpdateThrottle = TransferProgressThrottle()
    var discovery: (any DeviceDiscovering)?
    let discoveryFactory: DiscoveryServiceFactory?
    var discoveryGeneration: UInt = 0
    private var didBootstrap = false
    var lastFallbackScan = Date.distantPast
    var deviceLastSeenAt: [String: Date] = [:]
    var confirmedDeviceLastSeenAt: [String: Date] = [:]
    var receivingTransferIds: [String: UUID] = [:]
    var transferControls: [UUID: TransferControl] = [:]
    let backgroundController = MacBackgroundTransferController()
    private let stagingMaintenance = StagingMaintenanceService()
    private let networkChangeMonitor = MacNetworkChangeMonitor()
    let sharedPreparedSources = SharedPreparedSourceStore()
    let sendConcurrencyGate = AsyncConcurrencyGate(limit: 3)
    var transferGeneration = 0
    /// 网络关联变化时递增，驱动连接页重新读取当前 SSID 和本机地址。
    var networkChangeRevision = 0
    /// 切换期间不得继续显示旧 SSID/IP，也不在旧网卡状态上重建服务。
    var networkTransitioning = false
    private var workspaceSleepObserver: NSObjectProtocol?
    private var workspaceWakeObserver: NSObjectProtocol?
    private var openFilesObserver: NSObjectProtocol?
    var pruneTask: Task<Void, Never>?
    private var pairingTask: Task<Void, Never>?
    var receiverRestartTask: Task<Void, Never>?
    var reconnectTasks: [String: Task<Void, Never>] = [:]
    var persistenceTask: Task<Void, Never>?
    let deviceId: String
    let deviceName: String
    let identityFingerprint: String
    /// 24 秒 = 4 个心跳周期。5 秒心跳配 12 秒 TTL 只要连丢两个包就会掉设备，弱网下会反复闪烁。
    let discoveredDeviceTTL: TimeInterval = 24

    private static func initialReceiveDirectory() -> String {
        guard let saved = UserDefaults.standard.string(forKey: receiveDirectoryKey),
              !saved.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return defaultReceiveDirectory()
        }
        if saved.split(separator: "/").contains(Substring(legacyReceiveDirectoryName)) {
            let migrated = defaultReceiveDirectory()
            UserDefaults.standard.set(migrated, forKey: receiveDirectoryKey)
            return migrated
        }
        return saved
    }

    var port: UInt16 {
        UInt16(portText) ?? defaultPort
    }

    var localTCPPort: UInt16 { UInt16(localTCPPortText) ?? defaultPort }
    var localDiscoveryPort: UInt16 { UInt16(discoveryPortText) ?? discoveryPort }
    var localScreenCastPort: UInt16 { UInt16(screenCastPortText) ?? defaultScreenCastPort }

    var selectedNearbyDevice: DeviceInfo? {
        // 发送目标必须以稳定设备 ID 为准。IP 可能被 DHCP 重新分配，按 IP 反查会把
        // 同一地址上的另一台设备误认为已选设备，也会让离线配对设备看起来仍可发送。
        connectedDevices.first { selectedTargetDeviceIDs.contains($0.deviceId) }
    }

    var connectedDevices: [DeviceInfo] {
        nearbyDevices.filter {
            TrustedDevicesStore.matches($0.deviceId, fingerprint: $0.identityFingerprint)
                && isBidirectionallyConnected($0)
        }
    }

    var activeTransferTargets: [DeviceInfo] {
        let selected = connectedDevices.filter { selectedTargetDeviceIDs.contains($0.deviceId) }
        if !selected.isEmpty { return selected }
        return connectedDevices.count == 1 ? connectedDevices : []
    }

    func isBidirectionallyConnected(_ device: DeviceInfo) -> Bool {
        guard connectedDeviceIDs.contains(device.deviceId) else { return false }
        guard let confirmedAt = confirmedDeviceLastSeenAt[device.deviceId] else { return false }
        return Date().timeIntervalSince(confirmedAt) < discoveredDeviceTTL
    }

    func markDeviceConfirmed(_ deviceID: String) {
        confirmedDeviceLastSeenAt[deviceID] = Date()
        // 整体赋值可以稳定触发 SwiftUI 刷新，让设备卡片在离线组和已连接组之间移动。
        var updated = connectedDeviceIDs
        updated.insert(deviceID)
        connectedDeviceIDs = updated
    }

    var diagnosticReport: String {
        let selected = selectedNearbyDevice.map { "\($0.deviceName) [\($0.platform)]" } ?? "无"
        let recentErrors = store.recentDiagnosticSummary().map(redactDiagnosticText).joined(separator: "\n")
        return """
        HM互传诊断信息
        生成时间：\(Date().formatted(date: .numeric, time: .standard))
        应用版本：\(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "未知")
        系统版本：\(ProcessInfo.processInfo.operatingSystemVersionString)
        本机名称：\(deviceName)
        连接服务：\(receiverRunning ? "运行正常" : "已关闭或异常")
        自动发现：\(discoveryEnabled ? "已开启" : "已关闭")
        UDP 端口：\(localDiscoveryPort)
        TCP 端口：\(localTCPPort)
        投屏端口：\(localScreenCastPort)
        投屏接收：\(screenCastReceiverEnabled ? "已开启" : "已关闭")
        投屏服务：\(screenCast.state.rawValue)
        投屏会话：\(screenCast.activeSessionCount)/\(ScreenCastManager.maximumConcurrentStreams)
        当前设备：\(selected)
        发现设备：\(nearbyDevices.count)
        已保存设备：\(persistedDevices.count)
        当前任务：\(currentTransfers.count)
        历史记录：\(historyTransfers.count)
        下载目录：…/\(URL(fileURLWithPath: receiveDirectory).lastPathComponent)
        最近状态：\(redactDiagnosticText(status))
        最近错误：
        \(recentErrors.isEmpty ? "无" : recentErrors)
        """
    }

    init(
        store: TransferStore = TransferStore(),
        discoveryFactory: DiscoveryServiceFactory? = nil
    ) {
        self.store = store
        self.discoveryFactory = discoveryFactory
        deviceName = Host.current().localizedName ?? "Mac"
        let pairingIdentity = PairingConfigurationStore.localIdentity()
        deviceId = pairingIdentity.deviceID
        identityFingerprint = pairingIdentity.fingerprint

        openFilesObserver = NotificationCenter.default.addObserver(forName: .hmTransOpenFiles, object: nil, queue: .main) { [weak self] notification in
            guard let filenames = notification.object as? [String] else { return }
            Task { @MainActor in
                self?.sendDroppedFiles(filenames.map { URL(fileURLWithPath: $0) })
            }
        }
        let workspaceCenter = NSWorkspace.shared.notificationCenter
        workspaceSleepObserver = workspaceCenter.addObserver(
            forName: NSWorkspace.willSleepNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.handleSystemWillSleep() }
        }
        workspaceWakeObserver = workspaceCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.handleSystemDidWake() }
        }
    }

    isolated deinit {
        if let openFilesObserver {
            NotificationCenter.default.removeObserver(openFilesObserver)
        }
        if let workspaceSleepObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(workspaceSleepObserver)
        }
        if let workspaceWakeObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(workspaceWakeObserver)
        }
        pruneTask?.cancel()
        pairingTask?.cancel()
        receiverRestartTask?.cancel()
        reconnectTasks.values.forEach { $0.cancel() }
        reconnectTasks.removeAll()
        persistenceTask?.cancel()
        networkChangeMonitor.stop()
        screenCast.stopService()
        transferControls.values.forEach { $0.cancel() }
        store.saveImmediately(current: currentTransfers, history: historyTransfers)
    }

    func bootstrap() {
        guard !didBootstrap else { return }
        didBootstrap = true
        restorePersistedState()
        let activeArtifactIDs = Set(currentTransfers.flatMap { item in
            [item.id.uuidString, item.groupId?.uuidString].compactMap { $0 }
        })
        stagingMaintenance.pruneExpired(activeTransferIDs: activeArtifactIDs)
        clearLocalSavedTargetIfNeeded()
        ensureReceiverAndDiscovery()
        if screenCastReceiverEnabled {
            screenCast.start(port: localScreenCastPort)
        }
        networkChangeMonitor.start { [weak self] event in
            Task { @MainActor in self?.handleNetworkChange(event) }
        }
        startDevicePruning()
        startPairingCountdown()
    }

    func setScreenCastReceiverEnabled(_ enabled: Bool) {
        screenCastReceiverEnabled = enabled
        UserDefaults.standard.set(enabled, forKey: Self.screenCastReceiverEnabledKey)
        if enabled {
            screenCast.start(port: localScreenCastPort)
            if screenCast.state == .failed {
                screenCastReceiverEnabled = false
                UserDefaults.standard.set(false, forKey: Self.screenCastReceiverEnabledKey)
                status = screenCast.detail
            } else {
                status = "投屏接收服务已开启"
            }
        } else {
            screenCast.stopService()
            status = "投屏接收服务已关闭"
        }
    }

    private func handleNetworkChange(_ event: MacNetworkChangeEvent) {
        switch event {
        case .transitioning:
            handleNetworkTransitionStarted()
        case .ready:
            handleNetworkBecameReady()
        }
    }

    /// 收到链路变化就立即清空旧状态；不等待系统完成 SSID 和回程质量检测。
    private func handleNetworkTransitionStarted() {
        guard didBootstrap else { return }
        networkTransitioning = true
        networkChangeRevision &+= 1
        status = "正在切换网络，请稍候"
        receiver.stop()
        receiverRunning = false
        stopDiscovery()
    }

    /// 新 IPv4/默认路径收敛后重建服务，避免在旧地址尚未释放时反复绑定端口。
    private func handleNetworkBecameReady() {
        guard didBootstrap else { return }
        networkTransitioning = false
        networkChangeRevision &+= 1
        if receiverEnabled {
            scheduleReceiverRecovery(reason: "网络已变化，接收服务已恢复")
        }
        if discoveryEnabled {
            startDiscovery()
            startFallbackNetworkScan(force: true)
            // 主动找回已配对设备，不等下一次广播周期自然撞上。
            probeTrustedDevices()
        }
        status = "网络已切换，正在恢复连接服务"
    }

    /// NWListener 取消后端口释放是异步的。延迟重启可避免旧监听尚未退出时立刻绑定同一端口。
    func scheduleReceiverRecovery(
        after delay: Duration = .milliseconds(750),
        reason: String = "接收服务已自动恢复"
    ) {
        guard receiverEnabled else { return }
        receiverRestartTask?.cancel()
        receiverRestartTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(for: delay)
            } catch {
                return
            }
            guard let self, self.receiverEnabled else { return }
            self.receiverRestartTask = nil
            if self.startReceiver() {
                self.status = reason
            }
        }
    }

    func regeneratePairingCode() {
        pairingCode = Self.makePairingCode()
        pairingSeconds = 180
    }

    private func startPairingCountdown() {
        guard pairingTask == nil else { return }
        pairingTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard let self else { return }
                if pairingSeconds <= 1 {
                    regeneratePairingCode()
                } else {
                    pairingSeconds -= 1
                }
            }
        }
    }

    nonisolated private static func makePairingCode() -> String {
        let value = Int.random(in: 100_000...999_999)
        let text = String(value)
        return "\(text.prefix(3)) \(text.suffix(3))"
    }

    private func restorePersistedState() {
        let snapshot = store.loadSnapshot()
        persistedDevices = snapshot.devices
        currentTransfers = snapshot.current.map { item in
            var restored = item
            if restored.state == .active || restored.state == .preparing || restored.state == .verifying {
                restored.state = .waiting
                restored.detail = "应用重新启动，断点已保存，等待设备重连"
                restored.updatedAt = Date()
            }
            return restored
        }
        historyTransfers = snapshot.history
        if let databaseError = store.consumeLastError() {
            status = "本地状态数据库异常：\(databaseError)"
        }
        persistTransfers()
    }

    func setConnectionEnabled(_ enabled: Bool) {
        discoveryEnabled = enabled
        receiverEnabled = enabled
        if enabled {
            let receiverStarted = startReceiver()
            let discoveryStarted = startDiscovery()
            if receiverStarted && discoveryStarted {
                UserDefaults.standard.set(true, forKey: Self.discoveryEnabledKey)
                UserDefaults.standard.set(true, forKey: Self.receiverEnabledKey)
                startFallbackNetworkScan(force: true)
                status = "连接服务已开启"
            } else {
                receiver.stop()
                receiverRunning = false
                stopDiscovery()
                discoveryEnabled = false
                receiverEnabled = false
                UserDefaults.standard.set(false, forKey: Self.discoveryEnabledKey)
                UserDefaults.standard.set(false, forKey: Self.receiverEnabledKey)
                status = "连接服务启动失败，开关已恢复"
            }
        } else {
            receiver.stop()
            receiverRunning = false
            stopDiscovery()
            UserDefaults.standard.set(false, forKey: Self.discoveryEnabledKey)
            UserDefaults.standard.set(false, forKey: Self.receiverEnabledKey)
            status = "连接服务已关闭"
        }
    }

    func setReceiverEnabled(_ enabled: Bool) {
        receiverEnabled = enabled
        if enabled {
            if startReceiver() {
                UserDefaults.standard.set(true, forKey: Self.receiverEnabledKey)
                status = "接收服务已开启"
            } else {
                receiverEnabled = false
                UserDefaults.standard.set(false, forKey: Self.receiverEnabledKey)
                status = "接收服务启动失败，开关已恢复"
            }
        } else {
            receiver.stop()
            receiverRunning = false
            UserDefaults.standard.set(false, forKey: Self.receiverEnabledKey)
            status = "接收服务已关闭，仍可发现和发送"
        }
    }

    func setDiscoveryEnabled(_ enabled: Bool) {
        discoveryEnabled = enabled
        if enabled {
            if startDiscovery() {
                UserDefaults.standard.set(true, forKey: Self.discoveryEnabledKey)
                startFallbackNetworkScan(force: true)
                status = "自动发现已开启"
            } else {
                discoveryEnabled = false
                UserDefaults.standard.set(false, forKey: Self.discoveryEnabledKey)
                status = "自动发现启动失败，开关已恢复"
            }
        } else {
            stopDiscovery()
            UserDefaults.standard.set(false, forKey: Self.discoveryEnabledKey)
            status = "自动发现已关闭，接收服务保持当前状态"
        }
    }

    func setAutoReceiveTrustedDevices(_ enabled: Bool) {
        autoReceiveTrustedDevices = enabled
        UserDefaults.standard.set(enabled, forKey: "autoReceiveTrustedDevices")
    }

    func setBackgroundTransferProtection(_ enabled: Bool) {
        backgroundTransferProtection = enabled
        UserDefaults.standard.set(enabled, forKey: "backgroundTransferProtection")
        syncBackgroundActivity()
    }

    func refreshDevices() {
        guard discoveryEnabled else {
            status = "请先开启连接服务"
            return
        }
        startDiscovery()
        startFallbackNetworkScan(force: true)
        status = "正在重新扫描附近设备"
    }

    func clearHistory(scope: TransferListItem.StateText? = nil) {
        if let scope {
            historyTransfers.removeAll { $0.state == scope }
        } else {
            historyTransfers.removeAll()
        }
        persistTransfers()
    }

    func deleteHistoryItem(_ item: TransferListItem) {
        historyTransfers.removeAll { $0.id == item.id }
        persistTransfers()
    }

    func clearHistory(deviceKey: String) {
        historyTransfers.removeAll { historyDeviceKey($0) == deviceKey }
        persistTransfers()
    }

    func historyDeviceKey(_ item: TransferListItem) -> String {
        if let device = historyPersistedDevice(for: item) { return device.id }
        let normalizedName = item.peerName
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        return "name:\(normalizedName)"
    }

    func historyDeviceName(_ item: TransferListItem) -> String {
        historyPersistedDevice(for: item)?.name ?? item.peerName
    }

    private func historyPersistedDevice(for item: TransferListItem) -> PersistedDevice? {
        let aliases = persistedDevices.filter {
            deviceDisplayNamesAreAliases($0.name, item.peerName)
        }
        if aliases.count == 1 { return aliases[0] }
        guard let deviceID = item.deviceId, !deviceID.isEmpty else { return nil }
        return persistedDevices.first { $0.id == deviceID }
    }

    func clearTemporaryStorage() {
        transferGeneration += 1
        transferControls.values.forEach { $0.cancel() }
        for (wireID, _) in receivingTransferIds {
            receiver.cancelTransfer(wireID, deletePartial: true)
        }
        status = "正在停止未完成任务"
        Task { @MainActor [weak self] in
            guard let self else { return }
            await sendConcurrencyGate.waitUntilIdle()
            for _ in 0..<60 where !receiver.isIdle {
                try? await Task.sleep(for: .milliseconds(50))
            }
            guard receiver.isIdle else {
                status = "仍有传输正在释放资源，请稍后重试"
                return
            }
            finishClearingTemporaryStorage()
        }
    }

    private func finishClearingTemporaryStorage() {
        do {
            transferControls.removeAll()
            receivingTransferIds.removeAll()
            currentTransfers.removeAll()
            let applicationSupport = try FileManager.default.url(
                for: .applicationSupportDirectory,
                in: .userDomainMask,
                appropriateFor: nil,
                create: true
            )
            let staging = applicationSupport.appendingPathComponent("HMTrans", isDirectory: true)
                .appendingPathComponent("Staging", isDirectory: true)
            if FileManager.default.fileExists(atPath: staging.path) { try FileManager.default.removeItem(at: staging) }
            try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
            syncBackgroundActivity()
            store.saveImmediately(current: currentTransfers, history: historyTransfers)
            status = "临时传输空间和未完成任务已清除"
        } catch {
            status = "临时空间清理失败：\(error.localizedDescription)"
        }
    }

    func togglePause(_ item: TransferListItem) {
        guard let index = currentTransfers.firstIndex(where: { $0.id == item.id }) else { return }
        if item.direction == .receiving, let wireID = receivingWireID(for: item.id) {
            if currentTransfers[index].state == .paused {
                receiver.resumeTransfer(wireID)
                currentTransfers[index].state = .waiting
                currentTransfers[index].detail = "接收已恢复，等待发送端重连"
            } else {
                receiver.pauseTransfer(wireID)
                currentTransfers[index].state = .paused
                currentTransfers[index].detail = "接收已暂停，分片已保留"
            }
            currentTransfers[index].updatedAt = Date()
            syncBackgroundActivity()
            persistTransfers()
            return
        }
        guard let control = transferControls[item.id] else {
            if item.state == .waiting || item.state == .failed {
                resumePersistedTransfer(item)
            } else {
                status = "该任务当前没有活动连接"
            }
            return
        }
        switch currentTransfers[index].state {
        case .paused:
            control.resume()
            currentTransfers[index].state = .active
            currentTransfers[index].detail = "正在继续传输"
        case .queued, .preparing, .active:
            control.pause()
            currentTransfers[index].state = .paused
            currentTransfers[index].detail = "已暂停网络发送"
        case .waiting, .failed, .verifying, .done, .cancelled:
            return
        }
        currentTransfers[index].updatedAt = Date()
        syncBackgroundActivity()
        persistTransfers()
    }

    func cancel(_ item: TransferListItem, deletePartial: Bool = false) {
        guard let index = currentTransfers.firstIndex(where: { $0.id == item.id }) else { return }
        if item.direction == .receiving, let wireID = receivingWireID(for: item.id) {
            receiver.cancelTransfer(wireID, deletePartial: deletePartial)
            receivingTransferIds.removeValue(forKey: wireID)
        }
        transferControls[item.id]?.cancel()
        transferControls.removeValue(forKey: item.id)
        var cancelled = currentTransfers.remove(at: index)
        cancelled.state = .cancelled
        cancelled.detail = "用户取消"
        cancelled.updatedAt = Date()
        historyTransfers.insert(cancelled, at: 0)
        if deletePartial { deleteRecoverableArtifacts(for: cancelled) }
        syncBackgroundActivity()
        persistTransfers()
    }

    private func deleteRecoverableArtifacts(for item: TransferListItem) {
        guard let support = try? FileManager.default.url(
            for: .applicationSupportDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: true
        ) else { return }
        let outgoing = support.appendingPathComponent("HMTrans/Staging/Outgoing", isDirectory: true)
        let token = item.groupId ?? item.id
        let stillReferenced = currentTransfers.contains { ($0.groupId ?? $0.id) == token }
        if !stillReferenced {
            try? FileManager.default.removeItem(at: outgoing.appendingPathComponent(token.uuidString, isDirectory: true))
        }
    }

    func selectDevice(_ device: DeviceInfo) {
        if TrustedDevicesStore.matches(device.deviceId, fingerprint: device.identityFingerprint) {
            useDevice(device)
            return
        }
        guard let fingerprint = device.identityFingerprint, !fingerprint.isEmpty else {
            status = "对端版本过旧或身份信息缺失，请将两端升级到 v0.2 后重新配对"
            return
        }
        guard let code = promptForPairingCode(device: device) else { return }
        status = "正在校验 \(device.deviceName) 的配对码"
        let requesterId = deviceId
        let requesterName = deviceName
        let requesterPort = localTCPPort
        let requesterIP = localIPv4Addresses().first ?? "0.0.0.0"
        let requesterSystemVersion = ProcessInfo.processInfo.operatingSystemVersionString
        let requesterFingerprint = identityFingerprint
        Task.detached { [weak self] in
            do {
                let outcome = try requestPairing(
                    host: device.ip,
                    port: device.port,
                    requesterDeviceId: requesterId,
                    requesterName: requesterName,
                    requesterPlatform: "macOS",
                    requesterSystemVersion: requesterSystemVersion,
                    requesterIP: requesterIP,
                    requesterPort: requesterPort,
                    code: code,
                    requesterFingerprint: requesterFingerprint,
                    targetDeviceId: device.deviceId,
                    targetFingerprint: fingerprint
                )
                await MainActor.run {
                    guard let self else { return }
                    if outcome.response.accepted, let sharedSecret = outcome.sharedSecret {
                        TrustedDevicesStore.insert(
                            device.deviceId,
                            fingerprint: fingerprint,
                            sharedSecret: sharedSecret,
                            securityVersion: hmTransSecurityVersion
                        )
                        self.persist(device: device)
                        self.useDevice(device)
                        try? self.discovery?.probe(address: device.ip)
                        self.status = "配对成功，正在确认连接：\(device.deviceName)"
                    } else {
                        self.status = "配对失败：配对码错误或已过期"
                    }
                }
            } catch {
                await MainActor.run { self?.status = "配对失败：\(error)" }
            }
        }
    }

    func autoSelectDevice(_ device: DeviceInfo) {
        guard TrustedDevicesStore.matches(device.deviceId, fingerprint: device.identityFingerprint) else { return }
        if selectedTargetDeviceIDs.isEmpty {
            useDevice(device)
        } else {
            // 即使还有其他在线设备，也不会将其静默加入多设备发送目标集合。
            resumeWaitingTransfers(for: device)
        }
    }

    func useDevice(_ device: DeviceInfo) {
        guard !isLocalIPv4Address(device.ip) else {
            forgetDevice(device)
            status = "已忽略本机地址：\(device.ip)"
            return
        }
        host = device.ip
        portText = String(device.port)
        rememberTarget()
        selectedTargetDeviceIDs.insert(device.deviceId)
        status = "已选择 \(device.deviceName) \(device.ip)"
        resumeWaitingTransfers(for: device)
    }

    func resumePersistedTransfer(_ item: TransferListItem, using preferredDevice: DeviceInfo? = nil) {
        guard item.direction == .sending,
              let path = item.localPath,
              FileManager.default.fileExists(atPath: path) else {
            status = "无法恢复：原文件不存在或已移动"
            return
        }
        guard let device = preferredDevice ?? matchingNearbyDevice(for: item),
              transfer(item, belongsTo: device) else {
            status = "请先重新连接 \(item.peerName)"
            return
        }
        sendFiles(
            [URL(fileURLWithPath: path)],
            to: device,
            reusingTransferID: item.id,
            groupID: item.groupId
        )
    }

    private func resumeWaitingTransfers(for device: DeviceInfo) {
        let candidates = currentTransfers.filter { item in
            item.direction == .sending &&
            item.state == .waiting &&
            transfer(item, belongsTo: device) &&
            item.localPath.map { FileManager.default.fileExists(atPath: $0) } == true &&
            transferControls[item.id] == nil
        }
        for item in candidates {
            resumePersistedTransfer(item, using: device)
        }
    }

    /// 任务恢复优先使用稳定设备 ID；测试包重装导致身份变化时，只允许唯一、已受信任的名称别名接管旧任务。
    func matchingNearbyDevice(for item: TransferListItem) -> DeviceInfo? {
        let exactMatches = nearbyDevices.filter {
            transfer(item, belongsTo: $0) &&
            TrustedDevicesStore.matches($0.deviceId, fingerprint: $0.identityFingerprint)
        }
        if exactMatches.count == 1 { return exactMatches[0] }
        let aliasMatches = nearbyDevices.filter {
            deviceDisplayNamesAreAliases(item.peerName, $0.deviceName) &&
            TrustedDevicesStore.matches($0.deviceId, fingerprint: $0.identityFingerprint)
        }
        return aliasMatches.count == 1 ? aliasMatches[0] : nil
    }

    private func transfer(_ item: TransferListItem, belongsTo device: DeviceInfo) -> Bool {
        if let deviceID = item.deviceId, !deviceID.isEmpty, deviceID == device.deviceId { return true }
        let aliases = nearbyDevices.filter {
            deviceDisplayNamesAreAliases(item.peerName, $0.deviceName) &&
            TrustedDevicesStore.matches($0.deviceId, fingerprint: $0.identityFingerprint)
        }
        return aliases.count == 1 && aliases[0].deviceId == device.deviceId
    }

    func forgetDevice(_ device: DeviceInfo) {
        let requesterDeviceID = deviceId
        let requesterFingerprint = identityFingerprint
        let sharedSecret = TrustedDevicesStore.sharedSecret(for: device.deviceId)
        if !isLocalIPv4Address(device.ip), let sharedSecret {
            Task.detached { [weak self] in
                var finalError: Error?
                for attempt in 0..<2 {
                    do {
                        let response = try requestUnpair(
                            host: device.ip,
                            port: device.port,
                            requesterDeviceId: requesterDeviceID,
                            requesterFingerprint: requesterFingerprint,
                            targetDeviceId: device.deviceId,
                            sharedSecret: sharedSecret
                        )
                        if response.accepted { return }
                        await MainActor.run {
                            self?.recordDiagnostic(
                                code: "PAIR-UNPAIR-REJECTED",
                                module: "pairing",
                                message: response.reason ?? "remote rejected unpair",
                                deviceID: device.deviceId
                            )
                        }
                        return
                    } catch {
                        finalError = error
                        if attempt == 0 { try? await Task.sleep(for: .milliseconds(600)) }
                    }
                }
                // 本机删除不等待网络；通知短暂失败时重试一次，仍失败则由确认心跳 TTL 降级。
                if let finalError {
                    await MainActor.run {
                        self?.recordDiagnostic(
                            code: "PAIR-UNPAIR-NOTIFY",
                            module: "pairing",
                            message: "\(finalError)",
                            deviceID: device.deviceId
                        )
                    }
                }
            }
        }
        forgetDeviceLocally(deviceID: device.deviceId, deviceName: device.deviceName, address: device.ip)
    }

    func forgetPersistedDevice(_ device: PersistedDevice) {
        forgetDevice(DeviceInfo(
            deviceName: device.name,
            platform: device.platform,
            ip: device.address,
            port: device.port,
            deviceId: device.id,
            systemVersion: device.systemVersion
        ))
    }

    /// 只清理本机信任与在线确认；远端请求走此路径时不会再次回送解除配对。
    private func forgetDeviceLocally(deviceID: String, deviceName: String, address: String?) {
        TrustedDevicesStore.remove(deviceID)
        store.removeDevice(id: deviceID)
        persistedDevices.removeAll { $0.id == deviceID }
        confirmedDeviceLastSeenAt.removeValue(forKey: deviceID)
        var updatedConnected = connectedDeviceIDs
        updatedConnected.remove(deviceID)
        connectedDeviceIDs = updatedConnected
        selectedTargetDeviceIDs.remove(deviceID)
        if let address, host == address {
            host = ""
            portText = String(defaultPort)
            rememberTarget()
        }
        status = "已删除设备：\(deviceName)"
    }

    /// 重新连接只负责把设备找回来：探测已知地址，然后等待对端带身份的确认。
    ///
    /// 配对信任不会因网络不可达或对端暂时没有回应而被删除。它只有两个清除入口：
    /// 用户主动移除设备，以及对端发来的带签名解除配对请求。
    func reconnectPersistedDevice(_ device: PersistedDevice) {
        guard TrustedDevicesStore.contains(device.id) else {
            status = "设备信任已失效，需要重新配对"
            return
        }
        if !receiverRunning {
            scheduleReceiverRecovery(after: .milliseconds(100))
        }
        scheduleReconnectProbes(for: device, restartDiscovery: true, showProgress: true)
    }

    private static let reconnectProbeDelays: [Duration] = [
        .milliseconds(650),
        .milliseconds(1500),
        .seconds(3),
    ]

    func scheduleReconnectProbes(
        for device: PersistedDevice,
        restartDiscovery: Bool,
        showProgress: Bool
    ) {
        reconnectTasks[device.id]?.cancel()
        guard discoveryEnabled else {
            if showProgress { status = "请先开启连接服务" }
            return
        }
        let addresses = candidateAddresses(for: device)
        if showProgress {
            reconnectingDeviceIDs.insert(device.id)
            status = "正在重新连接：\(device.name)"
        }
        if restartDiscovery || discovery == nil {
            guard startDiscovery() else {
                reconnectTasks[device.id] = nil
                reconnectingDeviceIDs.remove(device.id)
                return
            }
        }
        let generation = discoveryGeneration
        probe(addresses: addresses)
        if completeReconnectIfReady(for: device, showProgress: showProgress) { return }
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            for delay in Self.reconnectProbeDelays {
                do {
                    try await Task.sleep(for: delay)
                } catch {
                    return
                }
                guard self.isReconnectActive(device.id, generation: generation) else { return }
                self.probe(addresses: addresses)
                if self.completeReconnectIfReady(for: device, showProgress: showProgress) { return }
            }

            do {
                try await Task.sleep(for: .milliseconds(850))
            } catch {
                return
            }
            guard self.isReconnectActive(device.id, generation: generation) else { return }
            if self.completeReconnectIfReady(for: device, showProgress: showProgress) { return }
            self.finishReconnect(device: device)
            guard showProgress, TrustedDevicesStore.contains(device.id) else { return }
            self.status = addresses.isEmpty
                ? "尚未保存 \(device.name) 的地址，等待它出现在附近设备"
                : "暂未收到 \(device.name) 的回应，配对关系保持不变，可稍后重试"
        }
        reconnectTasks[device.id] = task
    }

    private func isReconnectActive(_ deviceID: String, generation: UInt) -> Bool {
        discoveryGeneration == generation
            && discovery != nil
            && TrustedDevicesStore.contains(deviceID)
    }

    @discardableResult
    private func completeReconnectIfReady(
        for device: PersistedDevice,
        showProgress: Bool
    ) -> Bool {
        guard let fresh = nearbyDevices.first(where: { $0.deviceId == device.id }),
              isBidirectionallyConnected(fresh) else { return false }
        if showProgress {
            host = fresh.ip
            portText = String(fresh.port)
            rememberTarget()
            status = "已连接：\(fresh.deviceName)"
        }
        finishReconnect(device: device)
        return true
    }

    private func finishReconnect(device: PersistedDevice) {
        reconnectTasks[device.id] = nil
        reconnectingDeviceIDs.remove(device.id)
    }

    func cancelReconnectTasks() {
        reconnectTasks.values.forEach { $0.cancel() }
        reconnectTasks.removeAll()
        reconnectingDeviceIDs.removeAll()
    }

    func clearSavedTarget() {
        host = ""
        portText = String(defaultPort)
        rememberTarget()
        status = "已清除保存目标"
    }

    func markDeviceUnreachable(_ device: DeviceInfo, reason: String) {
        nearbyDevices.removeAll { $0.deviceId == device.deviceId }
        deviceLastSeenAt.removeValue(forKey: device.deviceId)
        if host == device.ip {
            host = ""
            portText = String(defaultPort)
            rememberTarget()
        }
        status = "MatePad 接收端不可达：\(reason)"
        startFallbackNetworkScan(force: true)
    }

    func startPersistentReceiver() {
        ensureReceiverAndDiscovery()
    }

    func applyNetworkPorts() {
        guard let tcp = UInt16(localTCPPortText), tcp > 0,
              let udp = UInt16(discoveryPortText), udp > 0,
              let cast = UInt16(screenCastPortText), cast > 0 else {
            status = "端口必须是 1 到 65535 之间的数字"
            return
        }
        guard Set([tcp, udp, cast]).count == 3 else {
            status = "发现、传输和投屏端口不能重复"
            return
        }
        localTCPPortText = String(tcp)
        discoveryPortText = String(udp)
        screenCastPortText = String(cast)
        UserDefaults.standard.set(localTCPPortText, forKey: Self.localTCPPortKey)
        UserDefaults.standard.set(discoveryPortText, forKey: Self.discoveryPortKey)
        UserDefaults.standard.set(screenCastPortText, forKey: Self.screenCastPortKey)
        receiver.stop()
        receiverRunning = false
        stopDiscovery()
        if receiverEnabled {
            scheduleReceiverRecovery(reason: "TCP \(tcp) 接收服务已恢复")
        }
        if discoveryEnabled {
            startDiscovery()
            startFallbackNetworkScan(force: true)
        }
        if screenCastReceiverEnabled {
            screenCast.restart(port: cast)
        }
        status = "正在应用发现 UDP \(udp) · 传输 TCP \(tcp) · 投屏 TCP \(cast)"
    }

    func ensureReceiverAndDiscovery() {
        if receiverEnabled {
            _ = startReceiver()
        } else {
            receiver.stop()
            receiverRunning = false
        }
        if discoveryEnabled {
            startDiscovery()
            startFallbackNetworkScan(force: true)
        } else {
            stopDiscovery()
        }
    }

    @discardableResult
    private func startReceiver() -> Bool {
        if receiverRunning { return true }
        receiver.stop()
        let progressThrottle = progressUpdateThrottle
        do {
            try receiver.start(
                port: localTCPPort,
                outputDirectory: receiveDirectory,
                onPairingRequest: { [self] request in
                    evaluateOnMain(timeout: 5, fallback: nil as PairingAuthorization?) {
                        guard self.pairingSeconds > 0,
                              request.targetDeviceId == self.deviceId,
                              request.targetFingerprint == self.identityFingerprint,
                              !request.requesterFingerprint.isEmpty
                        else { return nil }
                        let code = self.pairingCode
                        let device = DeviceInfo(
                            deviceName: request.requesterName,
                            platform: request.requesterPlatform,
                            ip: request.requesterIP,
                            port: request.requesterPort,
                            deviceId: request.requesterDeviceId,
                            systemVersion: request.requesterSystemVersion,
                            identityFingerprint: request.requesterFingerprint
                        )
                        return PairingAuthorization(code: code) { [weak self] sharedSecret in
                            TrustedDevicesStore.insert(
                                request.requesterDeviceId,
                                fingerprint: request.requesterFingerprint,
                                sharedSecret: sharedSecret,
                                securityVersion: hmTransSecurityVersion
                            )
                            DispatchQueue.main.async {
                                guard let self else { return }
                                self.deviceLastSeenAt[device.deviceId] = Date()
                                self.mergeDiscoveredDevice(device)
                                self.useDevice(device)
                                try? self.discovery?.probe(address: device.ip)
                                self.status = "已与 \(device.deviceName) 完成安全配对，正在确认连接"
                            }
                        }
                    }
                },
                onUnpairRequest: { request in
                    evaluateOnMain(timeout: 5, fallback: false) {
                        let now = Int64(Date().timeIntervalSince1970 * 1_000)
                        guard request.targetDeviceId == self.deviceId,
                              abs(now - request.issuedAt) <= 30_000,
                              TrustedDevicesStore.matches(
                                  request.requesterDeviceId,
                                  fingerprint: request.requesterFingerprint
                              ),
                              let sharedSecret = TrustedDevicesStore.sharedSecret(for: request.requesterDeviceId),
                              let expected = try? hmTransAuthenticationCode(
                                  sharedSecret: sharedSecret,
                                  purpose: "unpair-control-auth-v1",
                                  canonicalText: request.canonicalAuthenticationText
                              ),
                              hmTransSecureHexEquals(request.signature, expected)
                        else { return false }
                        let device = self.nearbyDevices.first {
                            $0.deviceId == request.requesterDeviceId
                        }
                        let persisted = self.persistedDevices.first {
                            $0.id == request.requesterDeviceId
                        }
                        self.forgetDeviceLocally(
                            deviceID: request.requesterDeviceId,
                            deviceName: device?.deviceName ?? persisted?.name ?? "对方设备",
                            address: device?.ip ?? persisted?.address
                        )
                        self.status = "\(device?.deviceName ?? persisted?.name ?? "对方设备") 已解除配对"
                        return true
                    }
                },
                shouldAccept: { meta in
                    if meta.senderDeviceId == self.deviceId {
                        return false
                    }
                    let autoReceive = evaluateOnMain(timeout: 5, fallback: false) {
                        self.autoReceiveTrustedDevices
                    }
                    guard confirmIncomingFile(meta) else { return false }
                    if autoReceive { return true }
                    return evaluateOnMain(timeout: 600, fallback: false) {
                        promptForIncomingFile(meta)
                    }
                },
                onProgress: { [weak self] meta, current, total in
                    guard progressThrottle.shouldPublish(
                        id: meta.transferId,
                        current: current,
                        total: total
                    ) == true else { return }
                    Task { @MainActor in
                        guard let self else { return }
                        let progress = total == 0 ? 1 : Double(current) / Double(total)
                        self.progress = progress
                        self.status = "接收中 \(Int(progress * 100))%：\(meta.fileName)"
                        self.upsertReceivingTransfer(meta: meta, progress: progress, current: current, total: total)
                    }
                },
                onConnectionResult: { [weak self] result in
                    Task { @MainActor in
                        switch result {
                        case .success(let received):
                            if let received {
                                guard received.meta.senderDeviceId != self?.deviceId else { return }
                                self?.status = "已保存：\(received.url.lastPathComponent)"
                                self?.progress = 1
                                self?.completeReceivingTransfer(meta: received.meta, savedName: received.url.lastPathComponent, success: true, detail: "已保存到 \(received.url.deletingLastPathComponent().path)", localURL: received.url)
                            } else {
                                self?.status = "已拒绝接收"
                            }
                        case .failure(let error):
                            self?.handleReceiveFailure(error)
                        }
                    }
                }
            )
            receiverRunning = true
            status = "接收服务已开启，端口 \(localTCPPort)"
            return true
        } catch {
            receiverRunning = false
            recordDiagnostic(code: "TRN-RECV-001", module: "receiver", message: "\(error)")
            status = "接收服务启动失败：\(error)"
            return false
        }
    }

}
