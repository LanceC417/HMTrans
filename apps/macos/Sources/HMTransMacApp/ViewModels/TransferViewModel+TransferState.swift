import AppKit
import Foundation
import HMTransCore

/// 将任务状态变更集中管理，使界面操作、持久化和后台活动始终观察到同一次状态转换。
@MainActor
extension TransferViewModel {
    func redactDiagnosticText(_ value: String) -> String {
        redactDiagnosticTextForSharing(value)
    }

    func retryHistoryItem(_ item: TransferListItem) {
        guard item.direction == .sending,
              item.state == .failed || item.state == .cancelled,
              let path = item.localPath,
              FileManager.default.fileExists(atPath: path) else {
            status = "无法重试：原文件不存在或已移动"
            return
        }
        guard let device = matchingNearbyDevice(for: item) else {
            status = "请先重新连接 \(item.peerName)"
            return
        }
        historyTransfers.removeAll { $0.id == item.id }
        var resumed = item
        resumed.deviceId = device.deviceId
        resumed.peerName = device.deviceName
        resumed.state = .waiting
        resumed.detail = "用户重试，正在协商断点"
        resumed.updatedAt = Date()
        currentTransfers.insert(resumed, at: 0)
        host = device.ip
        portText = String(device.port)
        selectedTargetDeviceIDs.insert(device.deviceId)
        persistTransfers()
        resumePersistedTransfer(resumed)
    }

    func pauseGroup(containing item: TransferListItem) {
        guard let groupID = item.groupId else {
            togglePause(item)
            return
        }
        let rows = currentTransfers.filter { $0.groupId == groupID }
        let shouldResume = rows.allSatisfy { $0.state == .paused || $0.state == .waiting }
        for row in rows {
            let shouldToggle = shouldResume
                ? (row.state == .paused || row.state == .waiting)
                : row.state != .paused
            if shouldToggle { togglePause(row) }
        }
    }

    func cancelGroup(containing item: TransferListItem) {
        guard let groupID = item.groupId else {
            cancel(item)
            return
        }
        // 取消操作会修改 currentTransfers，因此先创建快照。
        for row in currentTransfers.filter({ $0.groupId == groupID }) { cancel(row) }
    }

    func upsertCurrentTransfer(_ item: TransferListItem) {
        currentTransfers.removeAll { $0.id == item.id }
        currentTransfers.insert(item, at: 0)
        syncBackgroundActivity()
        persistTransfers()
    }

    func updateCurrentTransfer(id: UUID, progress: Double, current: Int64, total: Int64) {
        guard let index = currentTransfers.firstIndex(where: { $0.id == id }) else { return }
        // 新连接已经产生真实字节进度时，恢复中的任务必须回到“传输中”。
        // 用户主动暂停后可能仍收到一个在途回调，因此只修正准备/等待状态。
        if currentTransfers[index].state == .queued
            || currentTransfers[index].state == .preparing
            || currentTransfers[index].state == .waiting {
            currentTransfers[index].state = .active
        }
        currentTransfers[index].progress = progress
        currentTransfers[index].detail = transferProgressDetail(
            current: current,
            total: total,
            startedAt: currentTransfers[index].startedAt
        )
        if currentTransfers[index].fileSize == 0 { currentTransfers[index].fileSize = total }
        currentTransfers[index].confirmedOffset = current
        currentTransfers[index].updatedAt = Date()
        persistTransfers()
    }

    func updatePreparedTransfer(id: UUID, fileName: String, fileSize: Int64, fileType: String, detail: String) {
        guard let index = currentTransfers.firstIndex(where: { $0.id == id }) else { return }
        currentTransfers[index].fileName = fileName
        currentTransfers[index].fileSize = fileSize
        currentTransfers[index].fileType = fileType
        currentTransfers[index].detail = detail
        currentTransfers[index].updatedAt = Date()
        persistTransfers()
    }

    func markTransferVerifying(id: UUID) {
        guard let index = currentTransfers.firstIndex(where: { $0.id == id }) else { return }
        currentTransfers[index].state = .verifying
        currentTransfers[index].detail = "正在计算 SHA-256，确保原文件完整"
        currentTransfers[index].updatedAt = Date()
        syncBackgroundActivity()
        persistTransfers()
    }

    func markTransferWaiting(id: UUID, detail: String) {
        guard let index = currentTransfers.firstIndex(where: { $0.id == id }) else { return }
        currentTransfers[index].state = .waiting
        currentTransfers[index].detail = detail
        currentTransfers[index].updatedAt = Date()
        syncBackgroundActivity()
        persistTransfers()
    }

    func upsertReceivingTransfer(meta: FileMeta, progress: Double, current: Int64, total: Int64) {
        let id = receivingTransferIds[meta.transferId] ?? UUID()
        if receivingTransferIds[meta.transferId] == nil {
            receivingTransferIds[meta.transferId] = id
            upsertCurrentTransfer(TransferListItem(
                id: id,
                fileName: meta.sourceName ?? meta.fileName,
                peerName: meta.senderName ?? meta.senderPlatform ?? "未知设备",
                direction: .receiving,
                progress: progress,
                detail: transferProgressDetail(current: current, total: total, startedAt: Date()),
                fileSize: meta.fileSize,
                fileType: fileTypeLabel(meta.sourceName ?? meta.fileName),
                deviceId: meta.senderDeviceId
            ))
        } else {
            updateCurrentTransfer(id: id, progress: progress, current: current, total: total)
        }
    }

    func completeReceivingTransfer(
        meta: FileMeta,
        savedName: String,
        success: Bool,
        detail: String,
        localURL: URL? = nil
    ) {
        let id = receivingTransferIds.removeValue(forKey: meta.transferId) ?? UUID()
        if !currentTransfers.contains(where: { $0.id == id }) {
            upsertCurrentTransfer(TransferListItem(
                id: id,
                fileName: meta.sourceName ?? savedName,
                peerName: meta.senderName ?? meta.senderPlatform ?? "未知设备",
                direction: .receiving,
                progress: success ? 1 : 0,
                detail: detail,
                fileSize: meta.fileSize,
                fileType: fileTypeLabel(meta.sourceName ?? savedName),
                localPath: localURL?.path,
                deviceId: meta.senderDeviceId
            ))
        }
        if let localURL, let index = currentTransfers.firstIndex(where: { $0.id == id }) {
            currentTransfers[index].localPath = localURL.path
        }
        completeTransfer(id: id, success: success, detail: detail)
    }

    func openTransferItem(_ item: TransferListItem) {
        guard item.state == .done, let url = resolvedTransferURL(item) else {
            showMissingTransferFileAlert(item)
            return
        }
        guard NSWorkspace.shared.open(url) else {
            showMissingTransferFileAlert(item)
            return
        }
        status = "已打开：\(item.fileName)"
    }

    func revealTransferItem(_ item: TransferListItem) {
        guard item.state == .done, let url = resolvedTransferURL(item) else {
            showMissingTransferFileAlert(item)
            return
        }
        NSWorkspace.shared.activateFileViewerSelecting([url])
        status = "已在 Finder 中显示：\(item.fileName)"
    }

    func failOldestReceivingTransfer(detail: String) {
        guard let item = currentTransfers.first(where: { $0.direction == .receiving }) else { return }
        receivingTransferIds = receivingTransferIds.filter { $0.value != item.id }
        completeTransfer(id: item.id, success: false, detail: detail)
    }

    func completeTransfer(id: UUID, success: Bool, detail: String) {
        // 任务进入终态后必须同时撤销退避重试与在途标记，否则后台会继续尝试重连。
        cancelAutomaticResume(id: id)
        inFlightSendTransferIDs.remove(id)
        guard let index = currentTransfers.firstIndex(where: { $0.id == id }) else { return }
        var item = currentTransfers.remove(at: index)
        item.progress = success ? 1 : item.progress
        item.detail = transferCompletionDetail(prefix: detail, item: item)
        item.state = success ? .done : .failed
        item.timeText = TransferListItem.nowText()
        syncBackgroundActivity()
        appendHistory(item)
    }

    func handleSystemWillSleep() {
        cancelAllAutomaticResumes()
        inFlightSendTransferIDs.removeAll()
        for (id, control) in transferControls {
            if let index = currentTransfers.firstIndex(where: { $0.id == id }) {
                currentTransfers[index].state = .waiting
                currentTransfers[index].detail = "Mac 即将休眠，已保存断点"
                currentTransfers[index].updatedAt = Date()
            }
            control.cancel()
        }
        transferControls.removeAll()
        backgroundController.setActive(false)
        store.saveImmediately(current: currentTransfers, history: historyTransfers)
    }

    func handleSystemDidWake() {
        status = "Mac 已唤醒，正在恢复设备与任务"
        ensureReceiverAndDiscovery()
        refreshDevices()
    }

    func syncBackgroundActivity() {
        let active = currentTransfers.contains {
            $0.state == .preparing || $0.state == .active || $0.state == .verifying
        }
        backgroundController.setActive(backgroundTransferProtection && active)
    }

    func recordDiagnostic(
        code: String,
        module: String,
        message: String,
        transferID: String? = nil,
        deviceID: String? = nil
    ) {
        store.recordDiagnostic(
            code: code,
            module: module,
            message: message,
            transferID: transferID,
            deviceID: deviceID
        )
    }

    nonisolated static func initialFileSizeForDisplay(_ url: URL) -> Int64 {
        let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
        return (attributes?[.size] as? NSNumber)?.int64Value ?? 0
    }

    /// 历史记录上限。长时间使用后历史会无界增长，内存与数据库都会被拖垮；
    /// 这里在写入点截断，TransferStore.save/saveImmediately 再做一次落库兜底。
    static let maxHistoryItems = 500

    func appendHistory(_ item: TransferListItem) {
        // 自动续传等路径可能让同一任务二次收敛；按 ID 去重，避免历史出现重复记录。
        historyTransfers.removeAll { $0.id == item.id }
        historyTransfers.insert(item, at: 0)
        if historyTransfers.count > Self.maxHistoryItems {
            historyTransfers = Array(historyTransfers.prefix(Self.maxHistoryItems))
        }
        persistTransfers()
    }

    func persistTransfers() {
        // 合并 500ms 内的连续更新，但不要每次调用都取消重建任务：
        // 传输中进度回调可能每 100ms 一次，旧实现会让任务永远处于取消状态，
        // 结果活动任务的快照从未落库（App 重启后只能恢复旧记录）。
        guard persistenceTask == nil else { return }
        persistenceTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(500))
            guard let self else { return }
            self.persistenceTask = nil
            self.store.save(current: self.currentTransfers, history: self.historyTransfers)
        }
    }

    private func resolvedTransferURL(_ item: TransferListItem) -> URL? {
        if let url = item.localURL?.standardizedFileURL,
           url.isFileURL,
           FileManager.default.fileExists(atPath: url.path) {
            if isUsableLocalFileName(url.lastPathComponent) { return url }
        }
        guard let safeName = sanitizedFileName(item.fileName) else { return nil }
        let base = URL(fileURLWithPath: receiveDirectory, isDirectory: true).standardizedFileURL
        let candidate = base.appendingPathComponent(safeName, isDirectory: false).standardizedFileURL
        guard isPathInside(candidate: candidate, base: base) else { return nil }
        return FileManager.default.fileExists(atPath: candidate.path) ? candidate : nil
    }

    /// 对端可控的文件名：分隔符、相对段、控制字符一律失败关闭。
    /// 不再用 lastPathComponent 兜底——"../etc/passwd" 会被静默降级成 "passwd"，
    /// 让调用方误以为名字安全；直接返回 nil，让 UI 走「文件不存在或已被移动」。
    func sanitizedFileName(_ name: String) -> String? {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if trimmed.contains("/") || trimmed.contains("\\") || trimmed.contains("..") { return nil }
        for scalar in trimmed.unicodeScalars where scalar.value < 0x20 || scalar.value == 0x7F { return nil }
        guard trimmed != ".", trimmed != ".." else { return nil }
        guard trimmed.count <= 255, trimmed.utf8.count <= 1024 else { return nil }
        return trimmed
    }

    /// 本机已落盘的绝对路径只做异常字符检查：它不参与路径拼接，
    /// 因此允许名字里带 ".."（例如 "报告..最终版.pdf"）。
    private func isUsableLocalFileName(_ name: String) -> Bool {
        guard !name.isEmpty, name != ".", name != ".." else { return false }
        for scalar in name.unicodeScalars where scalar.value < 0x20 || scalar.value == 0x7F { return false }
        return name.count <= 255
    }

    func isPathInside(candidate: URL, base: URL) -> Bool {
        let candidatePath = candidate.standardizedFileURL.path
        let basePath = base.standardizedFileURL.path
        if candidatePath == basePath { return true }
        let baseWithSlash = basePath.hasSuffix("/") ? basePath : basePath + "/"
        return candidatePath.hasPrefix(baseWithSlash)
    }

    private func showMissingTransferFileAlert(_ item: TransferListItem) {
        status = "文件不存在或已被移动：\(item.fileName)"
        let alert = NSAlert()
        alert.messageText = "找不到文件"
        alert.informativeText = "\(item.fileName) 可能已被移动、重命名或删除。历史记录仍会保留。"
        alert.addButton(withTitle: "知道了")
        alert.runModal()
    }
}

private func transferProgressDetail(current: Int64, total: Int64, startedAt: Date) -> String {
    guard total > 0 else { return "传输中" }
    let elapsed = max(Date().timeIntervalSince(startedAt), 0.15)
    let speed = Int64(Double(current) / elapsed)
    return "\(formatBytes(current)) / \(formatBytes(total)) · \(formatBytes(speed))/s"
}

private func transferCompletionDetail(prefix: String, item: TransferListItem) -> String {
    let elapsed = max(Date().timeIntervalSince(item.startedAt), 0.15)
    let size = item.fileSize
    let sizeText = size > 0 ? formatBytes(size) : "未知大小"
    let typeText = item.fileType.isEmpty ? fileTypeLabel(item.fileName) : item.fileType
    let averageText = size > 0 ? "\(formatBytes(Int64(Double(size) / elapsed)))/s" : "-"
    // 完成记录保留大小/类型/平均速度，并追加本次传输的总耗时：四项用 · 连接。
    return "\(prefix) · \(sizeText) · \(typeText) · 平均 \(averageText) · 耗时 \(transferDurationText(elapsed))"
}

/// 把秒数格式化为「12 秒」「9 分 55 秒」「1 小时 3 分」这类中文可读时长。
/// 小于 1 秒的传输显示「不足 1 秒」，避免出现「0 秒」这种误导性文案。
private func transferDurationText(_ seconds: TimeInterval) -> String {
    let total = max(Int(seconds.rounded()), 0)
    if total < 1 { return "不足 1 秒" }
    if total < 60 { return "\(total) 秒" }
    if total < 3600 {
        let minutes = total / 60
        let remainder = total % 60
        return remainder == 0 ? "\(minutes) 分" : "\(minutes) 分 \(remainder) 秒"
    }
    let hours = total / 3600
    let minutes = (total % 3600) / 60
    return minutes == 0 ? "\(hours) 小时" : "\(hours) 小时 \(minutes) 分"
}
