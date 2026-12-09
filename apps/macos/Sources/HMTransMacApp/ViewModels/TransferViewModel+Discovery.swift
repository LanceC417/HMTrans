import Darwin
import Foundation
import HMTransCore

protocol DeviceDiscovering: AnyObject, Sendable {
    func start(onDevice: @escaping @Sendable (DeviceInfo) -> Void) throws
    func stop()
    func probe(address: String) throws
}

extension DiscoveryService: DeviceDiscovering {}

typealias DiscoveryServiceFactory = @MainActor @Sendable (
    UInt16,
    String,
    String
) -> any DeviceDiscovering

/// 设备发现与身份去重独立于传输状态，确保回退 TCP 探测不会创建第二个物理设备。
@MainActor
extension TransferViewModel {
    @discardableResult
    func startDiscovery() -> Bool {
        guard discoveryEnabled else {
            stopDiscovery()
            return false
        }
        discovery?.stop()
        discoveryGeneration &+= 1
        let generation = discoveryGeneration
        let service: any DeviceDiscovering
        if let discoveryFactory {
            service = discoveryFactory(localDiscoveryPort, deviceId, identityFingerprint)
        } else {
            service = DiscoveryService(
                // 设备名已在 ViewModel 初始化时读取并缓存。网络切换期间再次调用
                // Host.current().localizedName 可能等待系统完成主机名/网络配置，阻塞 MainActor。
                deviceName: deviceName,
                transferPort: localTCPPort,
                screenCastPort: localScreenCastPort,
                discoveryPort: localDiscoveryPort,
                deviceId: deviceId,
                identityFingerprint: identityFingerprint,
                shouldAcknowledge: { device in
                    TrustedDevicesStore.matches(device.deviceId, fingerprint: device.identityFingerprint)
                }
            )
        }
        discovery = service
        do {
            try service.start { [weak self] device in
                Task { @MainActor in
                    guard let self, self.discoveryEnabled,
                          self.discoveryGeneration == generation,
                          self.discovery === service else {
                        return
                    }
                    self.mergeDiscoveredDevice(device)
                    if device.transferCapabilities?.contains(hmTransLinkWatchCapability) == true {
                        self.ensureLinkWatch(device)
                    }
                    if TrustedDevicesStore.matches(device.deviceId, fingerprint: device.identityFingerprint)
                        && self.isBidirectionallyConnected(device) {
                        self.autoSelectDevice(device)
                    }
                }
            }
            // stopDiscovery 会停掉保活（网络切换、关闭连接、改端口都会走它），
            // 因此发现服务重新启动时必须把保活一起拉起来，否则连接状态从此不再刷新。
            startLinkKeepalive()
            return true
        } catch {
            if discoveryGeneration == generation { discovery = nil }
            recordDiagnostic(code: "TRN-DISC-001", module: "discovery", message: "\(error)")
            status = "设备发现启动失败：\(error)"
            return false
        }
    }

    func stopDiscovery() {
        cancelReconnectTasks()
        stopLinkKeepalive()
        linkWatches.values.forEach { $0.cancel() }
        linkWatches.removeAll()
        linkWatchTokens.removeAll()
        linkWatchAddresses.removeAll()
        linkWatchNegotiated.removeAll()
        linkWatchIncomingAt.removeAll()
        discoveryGeneration &+= 1
        discovery?.stop()
        discovery = nil
        nearbyDevices = []
        deviceLastSeenAt = [:]
        confirmedDeviceLastSeenAt = [:]
        connectedDeviceIDs = []
        linkAliveAt = [:]
        linkFailureStreak = [:]
        linkProbeStartedAt = [:]
        lastLinkProbeAttemptAt = [:]
        lastLinkStaleAckLogAt = [:]
        lastLinkProbeRunAt = .distantPast
        lastPublishedAliveDeviceIDs = []
    }

    func mergeDiscoveredDevice(_ incoming: DeviceInfo) {
        // 缺少身份数据只表示数据包未验证，不代表已配对安装更换了身份。
        // 仅当对端提供明确且不同于本地记录的指纹时才撤销信任。
        if TrustedDevicesStore.contains(incoming.deviceId),
           let fingerprint = incoming.identityFingerprint,
           !fingerprint.isEmpty,
           !TrustedDevicesStore.matches(incoming.deviceId, fingerprint: fingerprint) {
            TrustedDevicesStore.remove(incoming.deviceId)
            selectedTargetDeviceIDs.remove(incoming.deviceId)
            status = "设备身份已变化，请重新配对：\(incoming.deviceName)"
            recordDiagnostic(
                code: "PAIR-IDENTITY-CHANGED",
                module: "pairing",
                message: "stored fingerprint mismatch",
                deviceID: incoming.deviceId
            )
        }
        let matches = nearbyDevices.filter { discoveredDevice($0, matches: incoming) }

        nearbyDevices.removeAll { discoveredDevice($0, matches: incoming) }
        nearbyDevices.append(incoming)
        nearbyDevices.sort { $0.deviceName.localizedCaseInsensitiveCompare($1.deviceName) == .orderedAscending }
        for match in matches { deviceLastSeenAt.removeValue(forKey: match.deviceId) }
        deviceLastSeenAt[incoming.deviceId] = Date()
        let acknowledgementMatches = incoming.acknowledgedDeviceId == deviceId
        if acknowledgementMatches {
            markDeviceConfirmed(incoming.deviceId)
        }
        // 即使收到了 UDP 回执，只要 TCP 保活不在有效期内就补一次应用层确认：
        // 手机在广播但链路已死时，只靠回执会让 Mac 单侧停在「已连接」。
        if !isBidirectionallyConnected(incoming) {
            confirmByTCPFallback(incoming)
        }
        persist(device: incoming)
    }

    func handleReceiveFailure(_ error: Error) {
        let detail = "\(error)"
        if detail.contains("监听失败") {
            receiverRunning = false
            status = "接收服务中断，正在自动恢复：\(detail)"
            scheduleReceiverRecovery()
            return
        }
        status = "接收错误：\(detail)"
        recordDiagnostic(code: "TRN-RECV-002", module: "receiver", message: detail)
        guard let connectionError = error as? ReceiveConnectionError,
              let itemID = receivingTransferIds[connectionError.transferID],
              let item = currentTransfers.first(where: { $0.id == itemID }),
              item.state != .paused, item.state != .waiting else { return }
        markTransferWaiting(id: item.id, detail: "接收连接中断，分片已保留")
    }

    func receivingWireID(for itemID: UUID) -> String? {
        receivingTransferIds.first(where: { $0.value == itemID })?.key
    }

    /// 自动续传：单任务单计时器 + 指数退避 + 上限。
    ///
    /// 旧实现只睡 2 秒重试一次、且多个入口（链路恢复、手动继续）各自排期：
    /// 手机端不在前台时 TCP 连接会被持续拒绝，于是每 10 秒重建一次发送任务，
    /// 日志与主线程被刷爆，界面看起来就是卡死；同一任务还可能并发两条连接，
    /// 接收端出现两份写入者，目录树校验必然失败。
    func scheduleAutomaticResume(id: UUID) {
        guard scheduledResumeTasks[id] == nil else { return }
        let attempt = resumeAttempts[id] ?? 0
        guard attempt < Self.maximumResumeAttempts else {
            resumeAttempts[id] = nil
            logWarn("MAC-RESUME-GIVEUP", "transferId=\(id.uuidString)|attempts=\(attempt)")
            if let index = currentTransfers.firstIndex(where: { $0.id == id && $0.state == .waiting }) {
                currentTransfers[index].detail = "连接中断，多次重连失败，可手动继续"
                currentTransfers[index].updatedAt = Date()
            }
            return
        }
        let delays: [Double] = [2, 5, 10, 20, 30]
        let delay = delays[min(attempt, delays.count - 1)]
        logFlow("MAC-RESUME-SCHEDULE", "transferId=\(id.uuidString)|attempt=\(attempt)|delay=\(delay)")
        scheduledResumeTasks[id] = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard let self else { return }
            self.scheduledResumeTasks[id] = nil
            guard let item = self.currentTransfers.first(where: { $0.id == id && $0.state == .waiting }) else {
                self.resumeAttempts[id] = nil
                return
            }
            self.resumeAttempts[id] = attempt + 1
            // 设备必须真的在线才值得发起连接；否则保持等待，等链路恢复事件或下一轮退避。
            guard let device = self.matchingNearbyDevice(for: item),
                  self.isBidirectionallyConnected(device) else {
                self.scheduleAutomaticResume(id: id)
                return
            }
            guard !self.inFlightSendTransferIDs.contains(id), self.transferControls[id] == nil else {
                self.scheduleAutomaticResume(id: id)
                return
            }
            // 端口探测放到后台线程，绝不能在主线程做阻塞连接测试。
            let reachable = await Task.detached(priority: .utility) {
                tcpPortIsOpen(host: device.ip, port: device.port, timeout: 0.6)
            }.value
            guard reachable else {
                logFlow("MAC-RESUME-PORT-CLOSED", "transferId=\(id.uuidString)|attempt=\(attempt)")
                self.scheduleAutomaticResume(id: id)
                return
            }
            self.resumePersistedTransfer(item, using: device)
        }
    }

    /// 链路恢复后不要立即重连：先探测对端接收端口是否真的在监听。
    func scheduleReceiverPortCheckedResume(for device: DeviceInfo) {
        let waiting = currentTransfers.filter { item in
            item.direction == .sending && item.state == .waiting &&
            item.deviceId == device.deviceId && !inFlightSendTransferIDs.contains(item.id)
        }
        guard !waiting.isEmpty else { return }
        Task { @MainActor [weak self] in
            guard let self else { return }
            let reachable = await Task.detached(priority: .utility) {
                tcpPortIsOpen(host: device.ip, port: device.port, timeout: 0.6)
            }.value
            guard reachable, self.isBidirectionallyConnected(device) else {
                logFlow("MAC-RESUME-PORT-CLOSED", "deviceId=\(device.deviceId)|waiting=\(waiting.count)")
                return
            }
            self.resumeWaitingTransfers(for: device)
        }
    }

    /// 任务结束/取消/转为其他状态后必须取消退避计时器，否则会在后台继续重连。
    func cancelAutomaticResume(id: UUID, resetAttempts: Bool = true) {
        scheduledResumeTasks[id]?.cancel()
        scheduledResumeTasks[id] = nil
        if resetAttempts { resumeAttempts[id] = nil }
    }

    func cancelAllAutomaticResumes() {
        for (_, task) in scheduledResumeTasks { task.cancel() }
        scheduledResumeTasks.removeAll()
        resumeAttempts.removeAll()
    }

    func startDevicePruning() {
        guard pruneTask == nil else { return }
        pruneTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                self?.pruneStaleDevices()
                self?.startFallbackNetworkScan()
                // 四秒一次可避免旧实现每秒唤醒一次空闲应用。
                try? await Task.sleep(for: .seconds(4))
            }
        }
        startLinkKeepalive()
    }

    /// 独立定时器驱动的保活：不依赖任何 UDP 包是否到达。
    func startLinkKeepalive() {
        guard linkProbeTask == nil else { return }
        // 只有确实需要探测（发现开关打开）时才阻止 App Nap，避免空转耗电。
        if discoveryEnabled { updateLinkKeepaliveActivity() }
        linkProbeTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                self?.runLinkProbes()
                try? await Task.sleep(for: .seconds(Self.linkProbeInterval))
            }
        }
        logFlow("LINK-KEEPALIVE", "action=start|trusted=\(trustedDeviceCount)|\(linkDiagnosticSummary())")
    }

    func stopLinkKeepalive() {
        if linkProbeTask != nil {
            logFlow("LINK-KEEPALIVE", "action=stop|\(linkDiagnosticSummary())")
        }
        linkProbeTask?.cancel()
        linkProbeTask = nil
        linkProbeInFlight.removeAll()
        linkProbeStartedAt = [:]
        lastLinkProbeRunAt = .distantPast
        endLinkKeepaliveActivity()
    }

    /// 应用回到前台 / 系统唤醒 / 网络恢复时强制重启保活。
    ///
    /// App Nap 会把后台应用的定时器节流到分钟级，期间 linkAliveAt 已过期但
    /// SwiftUI 不会因时间流逝重算；这里直接重挂保活循环、清掉可能残留的
    /// in-flight 标记并立即补测一次，避免界面停在旧的「已连接」。
    func handleLinkKeepaliveResume(reason: String) {
        guard discoveryEnabled else { return }
        let staleInFlight = linkProbeInFlight.count
        stopLinkKeepalive()
        startLinkKeepalive()
        logFlow("LINK-RESUME", "reason=\(reason)|staleInFlight=\(staleInFlight)|\(linkDiagnosticSummary())")
        runLinkProbes(force: true)
        publishLinkStateIfNeeded()
    }

    /// 时间流逝不是 SwiftUI 的观察依赖：linkAliveAt 到期本身不会触发重绘，
    /// 界面可能停在旧的「已连接」。每次保活 tick 比对在线集合，变化时才整体赋值。
    func publishLinkStateIfNeeded() {
        let aliveIDs = Set(nearbyDevices.filter { isLinkAlive($0.deviceId) }.map(\.deviceId))
        let previous = lastPublishedAliveDeviceIDs
        guard aliveIDs != previous else { return }
        lastPublishedAliveDeviceIDs = aliveIDs
        connectedDeviceIDs = aliveIDs
        // TTL 到期时没有 markLinkFailed 事件，状态文案也要跟着收敛，
        // 否则顶部会一直写着「已连接：…」而卡片已经回到离线分组。
        if !previous.subtracting(aliveIDs).isEmpty, status.hasPrefix("已连接") {
            status = "设备已离线，等待重新上线"
        }
        // 整体赋值可以稳定触发 Observation，让设备卡片在已连接/离线分组之间移动。
        nearbyDevices = nearbyDevices
        logFlow("LINK-STATE-SYNC", "alive=\(aliveIDs.count)|\(linkDiagnosticSummary())")
    }

    /// 保活期间持有 ProcessInfo 活动令牌，避免 App Nap 把 5 秒定时器节流到分钟级。
    /// 只在存在已配对设备时持有，没有连接对象时立刻释放，避免无谓地阻止 App Nap。
    private func updateLinkKeepaliveActivity() {
        if trustedDeviceCount > 0 {
            guard linkKeepaliveActivity == nil else { return }
            linkKeepaliveActivity = ProcessInfo.processInfo.beginActivity(
                options: [.userInitiatedAllowingIdleSystemSleep, .suddenTerminationDisabled],
                reason: "HM互传正在保活局域网连接"
            )
            logFlow("LINK-ACTIVITY", "action=begin|trusted=\(trustedDeviceCount)")
        } else {
            endLinkKeepaliveActivity()
        }
    }

    private func endLinkKeepaliveActivity() {
        guard let activity = linkKeepaliveActivity else { return }
        ProcessInfo.processInfo.endActivity(activity)
        linkKeepaliveActivity = nil
        logFlow("LINK-ACTIVITY", "action=end")
    }

    private var trustedDeviceCount: Int {
        persistedDevices.reduce(0) { count, device in
            TrustedDevicesStore.contains(device.id) ? count + 1 : count
        }
    }

    /// LINK-* 诊断：把定时器、in-flight、失败计数与上次探测时间压成一行，便于复现长期静默问题。
    func linkDiagnosticSummary() -> String {
        let now = Date()
        let inFlight = linkProbeInFlight.sorted().map { deviceID -> String in
            let age = linkProbeStartedAt[deviceID].map { Int(now.timeIntervalSince($0) * 1000) } ?? -1
            return "\(deviceID):\(age)ms"
        }.joined(separator: ",")
        let streaks = linkFailureStreak
            .filter { $0.value > 0 }
            .sorted { $0.key < $1.key }
            .map { "\($0.key):\($0.value)" }
            .joined(separator: ",")
        let aliveAge = linkAliveAt
            .sorted { $0.key < $1.key }
            .map { "\($0.key):\(Int(now.timeIntervalSince($0.value) * 1000))ms" }
            .joined(separator: ",")
        let lastProbe = lastLinkProbeAttemptAt
            .sorted { $0.key < $1.key }
            .map { "\($0.key):\(Int(now.timeIntervalSince($0.value) * 1000))ms" }
            .joined(separator: ",")
        let lastRunAgo = lastLinkProbeRunAt == .distantPast
            ? -1
            : Int(now.timeIntervalSince(lastLinkProbeRunAt) * 1000)
        return "timer=\(linkProbeTask != nil ? "on" : "off")|lastRunAgoMs=\(lastRunAgo)"
            + "|inFlight=[\(inFlight)]|lastProbe=[\(lastProbe)]|streak=[\(streaks)]|aliveAge=[\(aliveAge)]"
    }

    /// UDP 回执在 TCP 证据过期后仍到达，是「对端在广播但链路已死」的典型单侧证据。
    /// 每台设备 30 秒最多记录一次，避免广播周期把文件日志刷满。
    /// 调用方 markDeviceConfirmed 在 TransferViewModel.swift 里，跨文件访问需要 internal。
    func shouldLogStaleLinkAck(_ deviceID: String) -> Bool {
        let now = Date()
        if let last = lastLinkStaleAckLogAt[deviceID], now.timeIntervalSince(last) < 30 { return false }
        lastLinkStaleAckLogAt[deviceID] = now
        return true
    }

    func hasVerifiedPeerPresence(_ id: String) -> Bool {
        let age = linkWatchIncomingAt[id].map { Date().timeIntervalSince($0) } ?? .infinity
        return age < 5 || isLinkAlive(id)
    }

    func usesLinkWatch(_ id: String) -> Bool {
        linkWatchNegotiated.contains(id) || persistedDevices.contains {
            $0.id == id && $0.linkWatchVerified == true
        } || nearbyDevices.contains {
            $0.deviceId == id && $0.transferCapabilities?.contains(hmTransLinkWatchCapability) == true
        }
    }

    private func ensureLinkWatch(_ peer: DeviceInfo) {
        let id = peer.deviceId
        let address = "\(peer.ip):\(peer.port)"
        guard TrustedDevicesStore.matches(id, fingerprint: peer.identityFingerprint),
              let secret = TrustedDevicesStore.sharedSecret(for: id) else { return }
        if linkWatches[id] != nil, linkWatchAddresses[id] == address { return }
        linkWatches[id]?.cancel()
        let token = UUID()
        guard let watch = LinkWatchClient(host: peer.ip, port: peer.port, requester: deviceId, target: id,
                                         secret: secret, onState: { [weak self] alive in
            Task { @MainActor [weak self] in
                guard let self, self.linkWatchTokens[id] == token else { return }
                if alive {
                    guard TrustedDevicesStore.matches(id, fingerprint: peer.identityFingerprint) else { return }
                    let firstVerifiedAck = self.linkWatchNegotiated.insert(id).inserted
                    let current = self.nearbyDevices.first(where: {
                        $0.deviceId == id && $0.identityFingerprint == peer.identityFingerprint
                    }) ?? peer
                    if firstVerifiedAck { self.persist(device: current) }
                    if !self.nearbyDevices.contains(where: { $0.deviceId == id }) {
                        self.nearbyDevices.append(current)
                    }
                    self.markLinkAlive(current)
                } else {
                    self.linkWatches.removeValue(forKey: id)
                    self.linkWatchTokens.removeValue(forKey: id)
                    self.linkWatchAddresses.removeValue(forKey: id)
                    if self.isLinkAlive(id) {
                        self.linkAliveAt.removeValue(forKey: id)
                        self.confirmedDeviceLastSeenAt.removeValue(forKey: id)
                        self.connectedDeviceIDs.remove(id)
                        self.nearbyDevices = self.nearbyDevices
                        if self.status.hasPrefix("已连接") { self.status = "\(peer.deviceName) 已离线" }
                    }
                }
            }
        }) else { return }
        linkWatches[id] = watch
        linkWatchAddresses[id] = address
        linkWatchTokens[id] = token
        watch.start()
    }

    private func runLinkProbes(force: Bool = false) {
        let now = Date()
        let previousRunAt = lastLinkProbeRunAt
        var forceProbe = force
        lastLinkProbeRunAt = now
        // 定时器间隔明显拉长说明刚被 App Nap / 系统休眠挂起过：先清残留再强制补测。
        if !forceProbe, previousRunAt != .distantPast,
           now.timeIntervalSince(previousRunAt) > Self.linkProbeResumeGap {
            logWarn("LINK-RESUME-GAP", "gapMs=\(Int(now.timeIntervalSince(previousRunAt) * 1000))|\(linkDiagnosticSummary())")
            linkProbeInFlight.removeAll()
            linkProbeStartedAt = [:]
            forceProbe = true
        }
        // 接收服务重启中不应连带让发送侧的连接状态失效：探测发往的是对端监听端口。
        guard discoveryEnabled else {
            publishLinkStateIfNeeded()
            return
        }
        // 接收服务重启中不阻断探测：发送侧的「已连接」不应因接收服务恢复慢被一起拖成离线。
        // （状态由 linkDiagnosticSummary 里的 timer/lastRun 体现，避免每 5 秒刷一条日志。）
        updateLinkKeepaliveActivity()
        for id in Array(linkWatches.keys) where !TrustedDevicesStore.contains(id) {
            linkWatches.removeValue(forKey: id)?.cancel()
            linkWatchTokens.removeValue(forKey: id)
            linkWatchAddresses.removeValue(forKey: id)
            linkWatchNegotiated.remove(id)
        }
        for device in persistedDevices where TrustedDevicesStore.contains(device.id) {
            if usesLinkWatch(device.id) {
                if let peer = watchTarget(for: device) { ensureLinkWatch(peer) }
                continue
            }
            if linkProbeInFlight.contains(device.id) {
                let startedAt = linkProbeStartedAt[device.id]
                let age = startedAt.map { now.timeIntervalSince($0) } ?? 0
                // App Nap/后台冻结时 Task.detached 的回调可能一直不回来；超时后必须回收，
                // 否则该设备永远不会再被探测，连接状态卡死在离线。
                if !forceProbe, age < Self.linkProbeStaleLimit { continue }
                logWarn("LINK-INFLIGHT-RECLAIM",
                        "deviceId=\(device.id)|ageMs=\(Int(age * 1000))|force=\(forceProbe)|\(linkDiagnosticSummary())")
                linkProbeInFlight.remove(device.id)
                linkProbeStartedAt.removeValue(forKey: device.id)
            }
            let targets = linkProbeTargets(for: device)
            guard !targets.isEmpty else { continue }
            linkProbeInFlight.insert(device.id)
            linkProbeStartedAt[device.id] = now
            lastLinkProbeAttemptAt[device.id] = now
            let deviceID = device.id
            let selfID = deviceId
            let timeout = Self.linkProbeTimeout
            // 网络切换/关闭连接会 stopDiscovery 并清空 link 状态；迟到的探测回调
            // 不能把旧链路重新写回「已连接」。
            let generation = discoveryGeneration
            Task.detached { [weak self] in
                var reachableDevice: DeviceInfo?
                for target in targets {
                    if linkPing(
                        host: target.ip,
                        port: target.port,
                        requesterDeviceId: selfID,
                        targetDeviceId: deviceID,
                        timeout: timeout
                    ) {
                        reachableDevice = target
                        break
                    }
                }
                await MainActor.run {
                    guard let self else { return }
                    self.linkProbeInFlight.remove(deviceID)
                    self.linkProbeStartedAt.removeValue(forKey: deviceID)
                    guard self.discoveryGeneration == generation, !self.usesLinkWatch(deviceID) else { return }
                    guard let target = reachableDevice ?? targets.first else { return }
                    if let reachableDevice {
                        self.markLinkAlive(reachableDevice)
                    } else {
                        self.markLinkFailed(target, reason: "link_ping_unreachable")
                    }
                }
            }
        }
        publishLinkStateIfNeeded()
    }

    func reconnectWatchedDevice(_ device: PersistedDevice) {
        if let peer = watchTarget(for: device) {
            linkWatchTokens.removeValue(forKey: device.id)
            linkWatches.removeValue(forKey: device.id)?.cancel()
            linkWatchAddresses.removeValue(forKey: device.id)
            ensureLinkWatch(peer)
        }
    }

    private func watchTarget(for device: PersistedDevice) -> DeviceInfo? {
        if let live = nearbyDevices.first(where: {
            $0.deviceId == device.id && TrustedDevicesStore.matches($0.deviceId, fingerprint: $0.identityFingerprint)
        }) { return live }
        guard device.linkWatchVerified == true,
              let target = linkProbeTargets(for: device).first,
              let fingerprint = PairingConfigurationStore.verifiedFingerprint(for: device.id) else { return nil }
        return DeviceInfo(deviceName: target.deviceName, platform: target.platform, ip: target.ip, port: target.port,
                          deviceId: target.deviceId, systemVersion: target.systemVersion,
                          identityFingerprint: fingerprint, transferCapabilities: [hmTransLinkWatchCapability])
    }

    /// 保活探测候选地址：当前发现地址优先，其后是本机记录的历史地址。
    private func linkProbeTargets(for device: PersistedDevice) -> [DeviceInfo] {
        var result: [DeviceInfo] = []
        var seen = Set<String>()
        let append = { (ip: String, port: UInt16) in
            guard Self.isUsableAddress(ip), !seen.contains(ip), !isLocalIPv4Address(ip) else { return }
            seen.insert(ip)
            result.append(DeviceInfo(
                deviceName: device.name,
                platform: device.platform,
                ip: ip,
                port: port,
                deviceId: device.id,
                systemVersion: device.systemVersion
            ))
        }
        if let live = nearbyDevices.first(where: { $0.deviceId == device.id }) {
            append(live.ip, live.port)
        }
        append(device.address, device.port)
        device.addressHistory?.forEach { append($0, device.port) }
        return Array(result.prefix(6))
    }

    func startFallbackNetworkScan(force: Bool = false) {
        guard discoveryEnabled else { return }
        let now = Date()
        guard force || now.timeIntervalSince(lastFallbackScan) > 12 else { return }
        lastFallbackScan = now
        let targetPort = port
        let candidates = fallbackScanCandidates(savedHost: host)
        guard !candidates.isEmpty else { return }
        Task.detached { [weak self] in
            await withTaskGroup(of: String?.self) { group in
                for ip in candidates {
                    group.addTask { tcpPortIsOpen(host: ip, port: targetPort, timeout: 0.22) ? ip : nil }
                }
                for await ip in group {
                    guard let ip else { continue }
                    await MainActor.run { self?.mergeFallbackDevice(ip: ip, port: targetPort) }
                }
            }
        }
    }

    func rememberTarget() {
        UserDefaults.standard.set(host, forKey: "lastHost")
        UserDefaults.standard.set(portText, forKey: "lastPort")
    }

    func clearLocalSavedTargetIfNeeded() {
        guard isLocalIPv4Address(host) else { return }
        host = ""
        portText = String(defaultPort)
        rememberTarget()
        status = "已清除本机保存地址"
    }

    func persist(device: DeviceInfo) {
        let previous = persistedDevices.first { $0.id == device.deviceId }
        let saved = PersistedDevice(
            id: device.deviceId,
            name: device.deviceName,
            platform: device.platform,
            systemVersion: device.systemVersion ?? "未知版本",
            address: device.ip,
            port: device.port,
            isPaired: TrustedDevicesStore.contains(device.deviceId),
            lastSeenAt: Date(),
            addressHistory: Self.mergedAddressHistory(previous?.addressHistory, current: device.ip),
            linkWatchVerified: TrustedDevicesStore.contains(device.deviceId)
                && (linkWatchNegotiated.contains(device.deviceId) || previous?.linkWatchVerified == true)
        )
        // 只按设备 ID 去重。IP 会被 DHCP 重新分配，按地址合并会让另一台设备顶替已配对设备。
        persistedDevices.removeAll { $0.id == saved.id }
        persistedDevices.insert(saved, at: 0)
        store.upsert(device: saved)
    }

    /// 保留最近若干个已知地址供回连探测，当前地址始终排在最前。
    private static func mergedAddressHistory(_ history: [String]?, current: String) -> [String] {
        guard Self.isUsableAddress(current) else { return history ?? [] }
        var result = [current]
        for address in history ?? [] where result.count < 6 && address != current {
            result.append(address)
        }
        return result
    }

    /// 已配对设备的回连候选地址：当前地址优先，其后是历史地址。
    func candidateAddresses(for device: PersistedDevice) -> [String] {
        var result: [String] = []
        let appendIfUsable = { (value: String) in
            guard Self.isUsableAddress(value), !result.contains(value), !isLocalIPv4Address(value) else { return }
            result.append(value)
        }
        appendIfUsable(device.address)
        device.addressHistory?.forEach(appendIfUsable)
        return Array(result.prefix(6))
    }

    /// 向一组地址发定向发现报文，让已配对设备在新网段里被主动找回，而不必等下一次广播周期。
    func probe(addresses: [String]) {
        guard let discovery else { return }
        for address in addresses {
            do {
                try discovery.probe(address: address)
            } catch {
                let detail = "\(error)"
                recordDiagnostic(code: "TRN-DISC-002", module: "discovery", message: detail)
                status = "设备探测失败：\(detail)"
            }
        }
    }

    /// 网络恢复后主动探测所有已配对设备。信任关系不因探测结果变化。
    func probeTrustedDevices() {
        for device in persistedDevices where TrustedDevicesStore.contains(device.id) {
            scheduleReconnectProbes(for: device, restartDiscovery: false, showProgress: false)
        }
    }

    private static func isUsableAddress(_ value: String) -> Bool {
        guard !value.isEmpty, value != "0.0.0.0", value != "127.0.0.1" else { return false }
        var address = in_addr()
        return inet_pton(AF_INET, value, &address) == 1
    }

    private func pruneStaleDevices() {
        let now = Date()
        // 保活在线的设备即使 UDP 发现包全部丢失也必须保留：连接状态由 TCP 保活决定，
        // 设备从列表里消失会让用户看到「刚刚还连着，突然就没了」。
        nearbyDevices = nearbyDevices.filter {
            if isLinkAlive($0.deviceId) { return true }
            guard let lastSeen = deviceLastSeenAt[$0.deviceId] else { return false }
            return now.timeIntervalSince(lastSeen) < discoveredDeviceTTL
        }
        let ids = Set(nearbyDevices.map(\.deviceId))
        deviceLastSeenAt = deviceLastSeenAt.filter { ids.contains($0.key) || isLinkAlive($0.key) }
        // confirmedDeviceLastSeenAt 不再承担 TTL 判定，降级只由保活失败计数触发。
        confirmedDeviceLastSeenAt = confirmedDeviceLastSeenAt.filter { isLinkAlive($0.key) }
        var updated = connectedDeviceIDs.filter { isLinkAlive($0) }
        for device in nearbyDevices where isLinkAlive(device.deviceId) {
            updated.insert(device.deviceId)
        }
        connectedDeviceIDs = updated
    }

    private func mergeFallbackDevice(ip: String, port _: UInt16) {
        guard !isLocalIPv4Address(ip) else { return }
        if let existing = nearbyDevices.first(where: { $0.ip == ip }) {
            deviceLastSeenAt[existing.deviceId] = Date()
        }
        // TCP 探测成功并不提供稳定设备 ID 或指纹。它可以刷新已发现设备，
        // 但绝不能伪造第二个可点击并再次要求配对的设备。
    }

    /// 设备身份只由稳定设备 ID 决定。IP 属于网络地址，可能被复用或重分配，
    /// 用它做去重会让两台不同设备被误合并，也会让已配对设备在新网段里丢失。
    private func discoveredDevice(_ lhs: DeviceInfo, matches rhs: DeviceInfo) -> Bool {
        lhs.deviceId == rhs.deviceId
    }

}
