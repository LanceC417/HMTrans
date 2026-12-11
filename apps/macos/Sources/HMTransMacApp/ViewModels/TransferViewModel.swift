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
    /// 正在发送（含自动续传尝试）的任务 ID。
    /// 多个恢复入口（链路恢复、定时重试、手动继续）可能同时触发同一任务；
    /// 没有这道闸门时它们会并发建立多条连接，接收端出现两份写入者，目录树校验必失败。
    var inFlightSendTransferIDs: Set<UUID> = []
    /// 每个等待重连任务的退避定时器与尝试次数：保证同一任务只有一个重试计时器，且指数退避。 */
    var scheduledResumeTasks: [UUID: Task<Void, Never>] = [:]
    var resumeAttempts: [UUID: Int] = [:]
    var tcpProbeInFlight: Set<String> = []
    var lastTcpProbeAt: [String: Date] = [:]
    /// 保活成功时间。连接状态以它为准，不再依赖 UDP 到达时间。
    var linkAliveAt: [String: Date] = [:]
    /// 连续保活失败次数。只有达到阈值才允许降级。
    var linkFailureStreak: [String: Int] = [:]
    var linkProbeInFlight: Set<String> = []
    /// 每台设备本轮探测的启动时间。Task.detached 在后台被延迟回调时 in-flight 会残留，
    /// 必须允许按时间回收，否则该设备会永久跳过探测。
    var linkProbeStartedAt: [String: Date] = [:]
    /// 最近一次保活循环的执行时间，用来识别 App Nap / 系统休眠造成的定时器长间隔。
    var lastLinkProbeRunAt: Date = .distantPast
    /// 每台设备最近一次发起探测的时间，只用于 LINK-* 诊断（不会被成功回调清掉）。
    var lastLinkProbeAttemptAt: [String: Date] = [:]
    @ObservationIgnored var linkWatches: [String: LinkWatchClient] = [:]
    @ObservationIgnored var linkWatchTokens: [String: UUID] = [:]
    @ObservationIgnored var linkWatchAddresses: [String: String] = [:]
    var linkWatchNegotiated: Set<String> = []
    var linkWatchIncomingAt: [String: Date] = [:]
    /// 单侧「UDP 回执仍在、TCP 已死」日志的节流时间，避免广播周期刷满文件日志。
    var lastLinkStaleAckLogAt: [String: Date] = [:]
    /// 上一次推给界面的在线集合。时间流逝不是 Observation 的依赖，TTL 到期要靠它显式刷新。
    var lastPublishedAliveDeviceIDs: Set<String> = []
    /// 保活期间持有的活动令牌：阻止 App Nap 把 5 秒定时器节流到分钟级。
    var linkKeepaliveActivity: NSObjectProtocol?
    var linkProbeTask: Task<Void, Never>?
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
    private var linkAppActiveObserver: NSObjectProtocol?
    private var linkWakeObserver: NSObjectProtocol?
    var pruneTask: Task<Void, Never>?
    private var pairingTask: Task<Void, Never>?
    // Pairing brute-force defense: per-requester attempt tracking
    var pairingAttempts: [String: (count: Int, firstAt: Date)] = [:]
    var pairingBlockedUntil: [String: Date] = [:]
    static let pairingMaxAttempts = 5
    static let pairingBlockDuration: TimeInterval = 300
    static let pairingAttemptWindow: TimeInterval = 300
    var receiverRestartTask: Task<Void, Never>?
    var reconnectTasks: [String: Task<Void, Never>] = [:]
    var persistenceTask: Task<Void, Never>?
    let deviceId: String
    let deviceName: String
    let identityFingerprint: String
    /// 24 秒 = 4 个心跳周期。5 秒心跳配 12 秒 TTL 只要连丢两个包就会掉设备，弱网下会反复闪烁。
    let discoveredDeviceTTL: TimeInterval = 24

    /// 连接保活参数。连接状态以前完全挂在 UDP 上：发现包一丢，TCP 兜底又只在收到发现包时才触发，
    /// 于是 24 秒 TTL 到期就翻转成未连接。保活器改成独立定时器主动走 TCP，
    /// 并要求连续多次失败才降级，单次丢包不再影响状态。
    static let linkProbeInterval: TimeInterval = 5
    static let linkProbeTimeout: TimeInterval = 1.5
    /// 连续失败达此次数才把设备降级为未连接。单次探测失败不允许翻转 UI。
    static let linkFailureThreshold = 3
    /// 距上次成功超过该时长即视为掉线，与失败计数互为兜底。
    static let linkAliveTTL: TimeInterval = 30
    /// 单轮探测链最坏要遍历 6 个候选地址，超过该时长仍在 in-flight 视为回调丢失。
    static let linkProbeStaleLimit: TimeInterval = 20
    /// 定时器间隔被拉长到这个值（4 个周期）说明刚被 App Nap / 休眠挂起，按恢复处理。
    static let linkProbeResumeGap: TimeInterval = 20
    /// 自动续传最大尝试次数。手机端后台被冻结时 TCP 会持续被拒，
    /// 无限重连只会刷日志、占 CPU，让界面看起来卡死；超过后交给用户手动继续。 */
    static let maximumResumeAttempts: Int = 8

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
        // 同一设备可能因多个网络地址进入发现列表；按稳定 ID 去重，避免一次发送生成多条相同任务。
        var seenIDs = Set<String>()
        let deduplicated = connectedDevices.filter { seenIDs.insert($0.deviceId).inserted }
        let selected = deduplicated.filter { selectedTargetDeviceIDs.contains($0.deviceId) }
        if !selected.isEmpty { return selected }
        return deduplicated.count == 1 ? deduplicated : []
    }

    func isBidirectionallyConnected(_ device: DeviceInfo) -> Bool {
        isLinkAlive(device.deviceId)
    }

    /// 连接状态唯一判据：TCP 保活是否在有效期内，且未达到连续失败阈值。
    ///
    /// 不再使用 confirmedDeviceLastSeenAt 的 TTL——那个时间戳只在收到 UDP 回执时刷新，
    /// 丢包就会直接翻转状态，与「对端是否真的可达」没有稳定关系。
    func isLinkAlive(_ deviceID: String) -> Bool {
        guard let aliveAt = linkAliveAt[deviceID] else { return false }
        let ttl: TimeInterval = usesLinkWatch(deviceID) ? 6 : Self.linkAliveTTL
        guard Date().timeIntervalSince(aliveAt) < ttl else { return false }
        return (linkFailureStreak[deviceID] ?? 0) < Self.linkFailureThreshold
    }

    /// 保活成功：立即恢复在线、清空失败计数，并让设备回到已连接分组。
    func markLinkAlive(_ device: DeviceInfo) {
        let deviceID = device.deviceId
        let wasAlive = isLinkAlive(deviceID)
        linkAliveAt[deviceID] = Date()
        linkFailureStreak.removeValue(forKey: deviceID)
        confirmedDeviceLastSeenAt[deviceID] = Date()
        // 设备列表不能因为 UDP 丢包而把在线设备删掉；保活在线期间持续刷新它。
        deviceLastSeenAt[deviceID] = Date()
        if !wasAlive {
            logFlow("LINK-ALIVE", "deviceId=\(deviceID)|ip=\(device.ip):\(device.port)")
            var updated = connectedDeviceIDs
            updated.insert(deviceID)
            connectedDeviceIDs = updated
            nearbyDevices = nearbyDevices
            status = "已连接：\(device.deviceName)"
            // 对端能回 link_ping 只证明它的客户端可达，不代表接收端口在监听
            // （手机切后台后监听可能已停）。自动续传必须先探测端口，避免每收到一次
            // ping 就立刻重连一次，造成 10 秒一轮的重连风暴和主线程卡顿。
            scheduleReceiverPortCheckedResume(for: device)
        }
    }

    /// 对端的 link_ping 打到本机监听端口：对端可达且 TCP 栈正常，据此刷新在线状态。
    /// 本机主动探测超时（高延迟 Wi-Fi、对端忙）时，这条入站证据能阻止状态反复翻转。
    func markPeerLinkAlive(_ deviceID: String) {
        guard !deviceID.isEmpty, !usesLinkWatch(deviceID) else { return }
        if let device = nearbyDevices.first(where: { $0.deviceId == deviceID }) {
            markLinkAlive(device)
            publishLinkStateIfNeeded()
            return
        }
        linkAliveAt[deviceID] = Date()
        linkFailureStreak.removeValue(forKey: deviceID)
        confirmedDeviceLastSeenAt[deviceID] = Date()
        logFlow("LINK-PEER-ALIVE", "deviceId=\(deviceID)|known=false|\(linkDiagnosticSummary())")
        publishLinkStateIfNeeded()
    }

    /// 保活失败：累计次数。达到阈值才真正降级，避免单次抖动翻转 UI。
    func markLinkFailed(_ device: DeviceInfo, reason: String) {
        let deviceID = device.deviceId
        let streak = (linkFailureStreak[deviceID] ?? 0) + 1
        linkFailureStreak[deviceID] = streak
        if streak < Self.linkFailureThreshold {
            logFlow("LINK-RETRY", "deviceId=\(deviceID)|streak=\(streak)|reason=\(reason)|\(linkDiagnosticSummary())")
            return
        }
        guard linkAliveAt[deviceID] != nil else { return }
        logWarn("LINK-DOWN", "deviceId=\(deviceID)|streak=\(streak)|reason=\(reason)|\(linkDiagnosticSummary())")
        linkAliveAt.removeValue(forKey: deviceID)
        confirmedDeviceLastSeenAt.removeValue(forKey: deviceID)
        var updated = connectedDeviceIDs
        updated.remove(deviceID)
        connectedDeviceIDs = updated
        nearbyDevices = nearbyDevices
        status = "\(device.deviceName) 已离线"
    }

    func markDeviceConfirmed(_ deviceID: String) {
        guard !usesLinkWatch(deviceID) else { return }
        confirmedDeviceLastSeenAt[deviceID] = Date()
        // UDP 回执只是旁证，不能单独给保活续命：链路已死时手机仍会持续广播，
        // Mac 若无条件续期就会单侧停在「已连接」，而手机因探测失败显示「已配对 · 点击重新连接」。
        // 只有最近一次真实 TCP 证据（主动探测成功或对端入站 link_ping）之后的
        // 两个探测周期内，才允许 UDP 回执延长存活时间。
        if let aliveAt = linkAliveAt[deviceID] {
            let age = Date().timeIntervalSince(aliveAt)
            if age < Self.linkProbeInterval * 2 {
                linkAliveAt[deviceID] = Date()
                linkFailureStreak.removeValue(forKey: deviceID)
            } else if shouldLogStaleLinkAck(deviceID) {
                logWarn("LINK-UDP-ACK-STALE", "deviceId=\(deviceID)|ageMs=\(Int(age * 1000))|\(linkDiagnosticSummary())")
            }
        }
        // 整体赋值可以稳定触发 SwiftUI 刷新，让设备卡片在离线组和已连接组之间移动。
        var updated = connectedDeviceIDs
        updated.insert(deviceID)
        connectedDeviceIDs = updated
        // confirmedDeviceLastSeenAt 是 Dictionary，单独改它不会触发 Observation；
        // 集合本身没变化时也必须强制让设备列表重新计算。
        nearbyDevices = nearbyDevices
    }

    /// UDP 回执可能被手机 VPN/系统策略吞掉；用应用层保活探测补确认，
    /// 避免出现“手机已连接、Mac 未连接”或两分钟后又双双掉线。
    /// 纯端口探测不再作为依据：端口可连不代表对端接收服务还在应答。
    func confirmByTCPFallback(_ device: DeviceInfo) {
        guard TrustedDevicesStore.matches(device.deviceId, fingerprint: device.identityFingerprint),
              !usesLinkWatch(device.deviceId), !isBidirectionallyConnected(device),
              !tcpProbeInFlight.contains(device.deviceId) else { return }
        let now = Date()
        if let last = lastTcpProbeAt[device.deviceId], now.timeIntervalSince(last) < 10 { return }
        lastTcpProbeAt[device.deviceId] = now
        tcpProbeInFlight.insert(device.deviceId)
        let deviceID = device.deviceId
        let deviceName = device.deviceName
        let host = device.ip
        let port = device.port
        let selfID = deviceId
        let probeTimeout = Self.linkProbeTimeout
        Task.detached { [weak self] in
            let reachable = linkPing(
                host: host,
                port: port,
                requesterDeviceId: selfID,
                targetDeviceId: deviceID,
                timeout: probeTimeout
            )
            await MainActor.run {
                guard let self else { return }
                self.tcpProbeInFlight.remove(deviceID)
                guard reachable, !self.usesLinkWatch(deviceID) else { return }
                self.markLinkAlive(device)
                if self.host == host { self.status = "已连接：\(deviceName)" }
                logFlow("MAC-LINK-FALLBACK-CONFIRMED", "deviceId=\(deviceID)|host=\(host):\(port)")
            }
        }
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
        // App Nap 会节流后台应用的定时器；回到前台必须立刻重启保活并强制补测一次。
        // 单独监听激活/唤醒，而不是改 handleSystemDidWake：那个入口只负责接收服务恢复。
        linkAppActiveObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.handleLinkKeepaliveResume(reason: "app_did_become_active") }
        }
        linkWakeObserver = workspaceCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.handleLinkKeepaliveResume(reason: "system_did_wake") }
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
        if let linkAppActiveObserver {
            NotificationCenter.default.removeObserver(linkAppActiveObserver)
        }
        if let linkWakeObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(linkWakeObserver)
        }
        if let linkKeepaliveActivity {
            ProcessInfo.processInfo.endActivity(linkKeepaliveActivity)
        }
        linkWatches.values.forEach { $0.cancel() }
        pruneTask?.cancel()
        linkProbeTask?.cancel()
        linkProbeTask = nil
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

    /// 收到链路事件时只暂停发现，不重启接收监听。
    ///
    /// NWPathMonitor 与 SystemConfiguration 在 Wi-Fi 驱动上报链路质量/BT 共存、
    /// 地址续租等事件时都会回调，这并不代表网络真的切换。接收监听绑定在通配地址上，
    /// 地址变化不会让它失效；一旦在这里停止接收器，所有进行中的接收连接都会被取消
    /// （真机实测：传输 11 秒 / 700 MB 时被本机取消，手机只看到 Broken pipe，
    /// 两端随后都停在「等待重连」）。
    private func handleNetworkTransitionStarted() {
        guard didBootstrap else { return }
        networkTransitioning = true
        networkChangeRevision &+= 1
        status = "网络状态变化，正在保持连接"
        logFlow("NET-TRANSITION", "action=keep-receiver|activeReceives=\(receivingTransferIds.count)")
        // 网络切换期间链路不可达，暂停自动重连；恢复后会由 LINK-ALIVE / 手动继续重新排期。
        cancelAllAutomaticResumes()
        stopDiscovery()
    }

    /// 新 IPv4/默认路径收敛后恢复发现；只有接收监听真的掉线时才重建。
    private func handleNetworkBecameReady() {
        guard didBootstrap else { return }
        networkTransitioning = false
        networkChangeRevision &+= 1
        if receiverEnabled && !receiverRunning {
            logFlow("NET-READY", "action=restart-receiver")
            scheduleReceiverRecovery(reason: "网络已变化，接收服务已恢复")
        } else {
            logFlow("NET-READY", "action=keep-services|receiverRunning=\(receiverRunning)")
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
        cancelAutomaticResume(id: item.id)
        inFlightSendTransferIDs.remove(item.id)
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
        appendHistory(cancelled)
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
        guard !inFlightSendTransferIDs.contains(item.id) else {
            logFlow("MAC-RESUME-SKIP-INFLIGHT", "transferId=\(item.id.uuidString)")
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

    func resumeWaitingTransfers(for device: DeviceInfo) {
        let candidates = currentTransfers.filter { item in
            item.direction == .sending &&
            item.state == .waiting &&
            transfer(item, belongsTo: device) &&
            item.localPath.map { FileManager.default.fileExists(atPath: $0) } == true &&
            transferControls[item.id] == nil &&
            !inFlightSendTransferIDs.contains(item.id)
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
        linkWatchTokens.removeValue(forKey: deviceID)
        linkWatches.removeValue(forKey: deviceID)?.cancel()
        linkWatchAddresses.removeValue(forKey: deviceID)
        linkWatchNegotiated.remove(deviceID)
        linkWatchIncomingAt.removeValue(forKey: deviceID)
        store.removeDevice(id: deviceID)
        persistedDevices.removeAll { $0.id == deviceID }
        confirmedDeviceLastSeenAt.removeValue(forKey: deviceID)
        linkAliveAt.removeValue(forKey: deviceID)
        linkFailureStreak.removeValue(forKey: deviceID)
        linkProbeInFlight.remove(deviceID)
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
        guard hasVerifiedPeerPresence(device.id) else {
            status = "\(device.name) 已离线，打开对方 HM互传后会自动连接"
            return
        }
        if !receiverRunning {
            scheduleReceiverRecovery(after: .milliseconds(100))
        }
        if usesLinkWatch(device.id) {
            reconnectWatchedDevice(device)
        } else {
            scheduleReconnectProbes(for: device, restartDiscovery: true, showProgress: true)
        }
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
        logWarn("MAC-MARK-UNREACHABLE", "deviceId=\(device.deviceId)|ip=\(device.ip)|reason=\(reason)")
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
        // 接收服务必须知道本机设备 ID，否则无法应答对端的连接保活探测。
        receiver.setSelfDeviceID(deviceId)
        // tree-v2 的逐文件哈希尾帧用配对密钥做 HMAC，防止中间人同时替换数据与哈希。
        receiver.setTreeEntrySecretProvider { meta in
            TrustedDevicesStore.sharedSecret(for: meta.senderDeviceId)
        }
        receiver.setLinkWatchAuthentication { peerID in
            TrustedDevicesStore.sharedSecret(for: peerID)
        } onPresence: { [weak self] peerID, online in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if online { self.linkWatchIncomingAt[peerID] = Date() }
                else { self.linkWatchIncomingAt.removeValue(forKey: peerID) }
            }
        }
        receiver.setLinkPingObserver { [weak self] peerDeviceID in
            Task { @MainActor [weak self] in
                self?.markPeerLinkAlive(peerDeviceID)
            }
        }
        let progressThrottle = progressUpdateThrottle
        do {
            try receiver.start(
                port: localTCPPort,
                outputDirectory: receiveDirectory,
                onPairingRequest: { [self] request in
                    // 用户必须在这台 Mac 上显式批准；拒绝、关闭窗口或等待超时都不建立信任。
                    return evaluateOnMain(
                        timeout: 180,
                        fallback: PairingRequestDecision.reject(reason: "pairing_timeout")
                    ) {
                        // 重连失败的封禁与无效请求计数都必须有界，避免异常客户端撑大内存。
                        let now = Date()
                        self.prunePairingThrottle(now: now)
                        let requesterID = request.requesterDeviceId
                        if let blocked = self.pairingBlockedUntil[requesterID], now < blocked {
                            return .reject(reason: "rate_limited")
                        }
                        if let entry = self.pairingAttempts[requesterID],
                           entry.count >= Self.pairingMaxAttempts {
                            self.pairingBlockedUntil[requesterID] = now.addingTimeInterval(Self.pairingBlockDuration)
                            self.pairingAttempts.removeValue(forKey: requesterID)
                            return .reject(reason: "rate_limited")
                        }
                        guard self.pairingSeconds > 0,
                              request.targetDeviceId == self.deviceId,
                              request.targetFingerprint == self.identityFingerprint,
                              !request.requesterFingerprint.isEmpty,
                              request.requesterFingerprint.count <= 128,
                              request.requesterDeviceId.count <= 128,
                              request.requesterName.count <= 256,
                              request.requesterIP.count <= 64
                        else {
                            var invalid = self.pairingAttempts[requesterID] ?? (count: 0, firstAt: now)
                            invalid.count += 1
                            self.pairingAttempts[requesterID] = invalid
                            let reason = self.pairingSeconds > 0 ? "invalid_pairing_request" : "pairing_window_closed"
                            return .reject(reason: reason)
                        }
                        let code = self.pairingCode
                        // Count this pairing attempt before asking the user.
                        var attempt = self.pairingAttempts[requesterID] ?? (count: 0, firstAt: now)
                        attempt.count += 1
                        self.pairingAttempts[requesterID] = attempt
                        if attempt.count >= Self.pairingMaxAttempts {
                            self.pairingBlockedUntil[requesterID] = now.addingTimeInterval(Self.pairingBlockDuration)
                            self.pairingAttempts.removeValue(forKey: requesterID)
                            return .reject(reason: "rate_limited")
                        }
                        // 弹窗最多等到当前配对码窗口结束，窗口已过期则立即按拒绝处理。
                        let confirmationTimeout = TimeInterval(min(max(self.pairingSeconds, 1), 180))
                        switch promptForPairingConfirmation(request, timeout: confirmationTimeout) {
                        case .deny:
                            return .reject(reason: "user_rejected")
                        case .timedOut:
                            return .reject(reason: "pairing_timeout")
                        case .approve:
                            break
                        }
                        let device = DeviceInfo(
                            deviceName: request.requesterName,
                            platform: request.requesterPlatform,
                            ip: request.requesterIP,
                            port: request.requesterPort,
                            deviceId: request.requesterDeviceId,
                            systemVersion: request.requesterSystemVersion,
                            identityFingerprint: request.requesterFingerprint
                        )
                        let authorization = PairingAuthorization(code: code) { [weak self] sharedSecret in
                            TrustedDevicesStore.insert(
                                request.requesterDeviceId,
                                fingerprint: request.requesterFingerprint,
                                sharedSecret: sharedSecret,
                                securityVersion: hmTransSecurityVersion
                            )
                            DispatchQueue.main.async {
                                guard let self else { return }
                                // Successful pairing resets rate-limit counters.
                                self.pairingAttempts.removeValue(forKey: request.requesterDeviceId)
                                self.pairingBlockedUntil.removeValue(forKey: request.requesterDeviceId)
                                self.deviceLastSeenAt[device.deviceId] = Date()
                                self.mergeDiscoveredDevice(device)
                                self.useDevice(device)
                                try? self.discovery?.probe(address: device.ip)
                                self.status = "已与 \(device.deviceName) 完成安全配对，正在确认连接"
                            }
                        }
                        return .authorize(authorization)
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
                        return .reject(reason: "self_device")
                    }
                    if case .reject(let reason) = confirmIncomingFile(meta) {
                        return .reject(reason: reason)
                    }
                    let autoReceive = evaluateOnMain(timeout: 5, fallback: false) {
                        self.autoReceiveTrustedDevices
                    }
                    if autoReceive { return .accept }
                    let decision = evaluateOnMain(
                        timeout: 600,
                        fallback: IncomingFileDecision.timedOut
                    ) {
                        promptForIncomingFile(meta)
                    }
                    switch decision {
                    case .accept:
                        return .accept
                    case .reject:
                        return .reject(reason: "user_rejected")
                    case .timedOut:
                        return .reject(reason: "user_decision_timeout")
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

    /// 配对限次表必须有界：过期项及时清理，条目过多时淘汰最久未活动的记录。
    private func prunePairingThrottle(now: Date) {
        pairingAttempts = pairingAttempts.filter {
            now.timeIntervalSince($0.value.firstAt) <= Self.pairingAttemptWindow
        }
        pairingBlockedUntil = pairingBlockedUntil.filter { $0.value > now }
        if pairingAttempts.count > 256 {
            let overflow = pairingAttempts
                .sorted { $0.value.firstAt < $1.value.firstAt }
                .prefix(pairingAttempts.count - 256)
                .map(\.key)
            for key in overflow {
                pairingAttempts.removeValue(forKey: key)
            }
        }
        if pairingBlockedUntil.count > 256 {
            let overflow = pairingBlockedUntil
                .sorted { $0.value < $1.value }
                .prefix(pairingBlockedUntil.count - 256)
                .map(\.key)
            for key in overflow {
                pairingBlockedUntil.removeValue(forKey: key)
            }
        }
    }

}
