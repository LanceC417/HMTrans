import Foundation
import HMTransCore

@MainActor
extension TransferViewModel {
    func sendSelectedFile() {
        guard let selectedFile else {
            status = "请先选择或拖入文件"
            return
        }
        sendFiles([selectedFile])
    }

    func sendDroppedFiles(_ urls: [URL]) {
        guard !urls.isEmpty else { return }
        selectedFile = urls.first
        sendFiles(urls)
    }

    func sendFiles(_ urls: [URL], reusingTransferID: UUID? = nil) {
        let targets = activeTransferTargets
        guard !targets.isEmpty else {
            status = "请先在连接页输入六位配对码并完成配对"
            return
        }
        let groupID = UUID()
        logFlow("MAC-DROP-DISPATCH", "urls=\(urls.count)|first=\(urls.first.map { basenameForLog($0.path) } ?? "")|targets=\(targets.count)")
        for target in targets {
            sendFiles(
                urls,
                to: target,
                reusingTransferID: targets.count == 1 ? reusingTransferID : nil,
                groupID: groupID
            )
        }
    }

    func toggleTransferTarget(_ device: DeviceInfo) {
        guard TrustedDevicesStore.matches(device.deviceId, fingerprint: device.identityFingerprint) else {
            selectDevice(device)
            return
        }
        if selectedTargetDeviceIDs.contains(device.deviceId), selectedTargetDeviceIDs.count > 1 {
            selectedTargetDeviceIDs.remove(device.deviceId)
            status = "已取消选择：\(device.deviceName)"
        } else {
            selectedTargetDeviceIDs.insert(device.deviceId)
            useDevice(device)
            status = "已选择发送目标：\(device.deviceName)"
        }
    }

    func sendFiles(
        _ urls: [URL],
        to targetDevice: DeviceInfo,
        reusingTransferID: UUID? = nil,
        groupID: UUID? = nil
    ) {
        let targetHost = targetDevice.ip
        let targetPort = targetDevice.port
        logFlow("MAC-SEND-BEGIN", "host=\(targetHost):\(targetPort)|urls=\(urls.count)|deviceId=\(targetDevice.deviceId)")
        guard let targetSharedSecret = TrustedDevicesStore.sharedSecret(for: targetDevice.deviceId) else {
            status = "该设备仍使用旧版配对信息，请移除后重新安全配对"
            return
        }
        guard !isLocalIPv4Address(targetHost) else {
            clearSavedTarget()
            status = "已阻止发送到本机地址，请等待发现 MatePad"
            return
        }

        rememberTarget()
        // 自动续传/链路恢复/手动继续可能同时到达。同一任务只允许一条在途发送：
        // 并发建立多条连接会让接收端出现两个写入者，目录树条目校验必然失败。
        if let reusingTransferID {
            guard !inFlightSendTransferIDs.contains(reusingTransferID) else {
                logFlow("MAC-SEND-SKIP-INFLIGHT", "transferId=\(reusingTransferID.uuidString)")
                return
            }
            inFlightSendTransferIDs.insert(reusingTransferID)
        }
        isSending = true
        progress = 0
        let senderDeviceId = deviceId
        let senderName = deviceName
        let senderFingerprint = identityFingerprint
        let generation = transferGeneration
        let progressThrottle = progressUpdateThrottle

        Task.detached { [weak self] in
            guard let gate = self?.sendConcurrencyGate,
                  let sourceStore = self?.sharedPreparedSources else { return }
            await gate.acquire()
            let isCurrentGeneration = await MainActor.run { self?.transferGeneration == generation }
            guard isCurrentGeneration else {
                await MainActor.run {
                    if let reusingTransferID { self?.inFlightSendTransferIDs.remove(reusingTransferID) }
                }
                await gate.release()
                return
            }
            // 端口预检只用于诊断，不能阻断发送：NWConnection 的 waiting 是正常状态，
            // 0.8 秒内未 ready 并不代表设备不可达。真实失败由后续连接与发送流程决定，
            // 这样任务一定会先进入历史，不会出现“拖入后无记录、手机也没收到”。
            if !tcpPortIsOpen(host: targetHost, port: targetPort, timeout: 0.8) {
                logWarn("MAC-PORT-PROBE-SLOW", "host=\(targetHost):\(targetPort)|continue=true")
            }

            for (index, url) in urls.enumerated() {
                let transferId = (urls.count == 1 ? reusingTransferID : nil) ?? UUID()
                let control = TransferControl()
                logFlow("MAC-TRANSFER-CREATED", "transferId=\(transferId.uuidString)|file=\(basenameForLog(url.path))")
                await MainActor.run {
                    self?.transferControls[transferId] = control
                    self?.status = "准备发送 \(index + 1)/\(urls.count)：\(url.lastPathComponent)"
                    if let existingIndex = self?.currentTransfers.firstIndex(where: { $0.id == transferId }) {
                        self?.currentTransfers[existingIndex].state = .preparing
                        self?.currentTransfers[existingIndex].detail = "正在协商断点"
                        self?.currentTransfers[existingIndex].updatedAt = Date()
                        self?.persistTransfers()
                    } else {
                        self?.upsertCurrentTransfer(
                            TransferListItem(
                                id: transferId,
                                fileName: url.lastPathComponent,
                                peerName: targetDevice.deviceName,
                                direction: .sending,
                                progress: 0,
                                detail: "准备发送",
                                fileSize: Self.initialFileSizeForDisplay(url),
                                fileType: fileTypeLabel(url.lastPathComponent),
                                localPath: url.path,
                                deviceId: targetDevice.deviceId,
                                groupId: groupID
                            )
                        )
                    }
                }

                do {
                    let artifactGroupID = groupID ?? transferId
                    // 对端声明支持目录树直传时优先走 tree；否则回退 zip 归档以兼容已发布版本。
                    let useTree = Self.isDirectoryURL(url) && targetDevice.supportsDirectoryTree
                    logFlow("MAC-PAYLOAD-MODE", "transferId=\(transferId.uuidString)|useTree=\(useTree)|supportsTree=\(targetDevice.supportsDirectoryTree)")
                    if useTree {
                        // self 已释放时不能静默跳过并把任务标成成功。
                        guard let self else {
                            await gate.release()
                            return
                        }
                        try await self.sendDirectoryTreeTask(
                            url: url,
                            transferId: transferId,
                            targetDevice: targetDevice,
                            targetHost: targetHost,
                            targetPort: targetPort,
                            senderDeviceId: senderDeviceId,
                            senderName: senderName,
                            senderFingerprint: senderFingerprint,
                            targetSharedSecret: targetSharedSecret,
                            control: control,
                            progressThrottle: progressThrottle,
                            generation: generation
                        )
                        await MainActor.run {
                            logFlow("MAC-SEND-COMPLETE", "transferId=\(transferId.uuidString)|kind=tree")
                            self.transferControls.removeValue(forKey: transferId)
                            self.completeTransfer(id: transferId, success: true, detail: "发送完成")
                            self.isSending = !self.transferControls.isEmpty
                        }
                        continue
                    }

                    let prepared = try sourceStore.acquire(
                        url: url,
                        groupID: artifactGroupID
                    )
                    let preparedSize = Self.initialFileSizeForDisplay(prepared.url)
                    await MainActor.run {
                        self?.status = "发送 \(index + 1)/\(urls.count)：\(prepared.displayName)"
                        self?.updatePreparedTransfer(
                            id: transferId,
                            fileName: prepared.displayName,
                            fileSize: preparedSize,
                            fileType: prepared.sourceKind == "folder" ? "文件夹" : fileTypeLabel(prepared.displayName),
                            detail: prepared.cleanupDirectory == nil ? "准备发送" : "已压缩为 zip，准备发送"
                        )
                        // 多 GB 载荷的哈希计算可能耗时明显，因此在 Core 开始前先展示此阶段。
                        self?.markTransferVerifying(id: transferId)
                    }
                    try sendFile(
                        fileURL: prepared.url,
                        host: targetHost,
                        port: targetPort,
                        transferId: transferId.uuidString,
                        senderDeviceId: senderDeviceId,
                        senderName: senderName,
                        senderPlatform: "macOS \(ProcessInfo.processInfo.operatingSystemVersionString)",
                        sourceKind: prepared.sourceKind,
                        payloadKind: prepared.payloadKind,
                        sourceName: prepared.sourceName,
                        sourceSize: prepared.sourceSize,
                        sourceFileCount: prepared.sourceFileCount,
                        senderFingerprint: senderFingerprint,
                        sharedSecret: targetSharedSecret,
                        control: control,
                        onWaitingForReceiver: {
                            Task { @MainActor in
                                // 接收方可能弹窗等待用户点「接收」，先给出准确阶段提示。
                                self?.status = "等待 \(targetDevice.deviceName) 确认接收：\(prepared.displayName)"
                                self?.updatePreparedTransfer(
                                    id: transferId,
                                    fileName: prepared.displayName,
                                    fileSize: preparedSize,
                                    fileType: prepared.sourceKind == "folder" ? "文件夹" : fileTypeLabel(prepared.displayName),
                                    detail: "已发出接收请求，等待对方确认"
                                )
                            }
                        },
                        onProgress: { current, total in
                            guard progressThrottle.shouldPublish(
                                id: transferId.uuidString,
                                current: current,
                                total: total
                            ) else { return }
                            Task { @MainActor in
                                if let currentIndex = self?.currentTransfers.firstIndex(where: { $0.id == transferId }) {
                                    self?.currentTransfers[currentIndex].state = .active
                                }
                                self?.progress = total == 0 ? 1 : Double(current) / Double(total)
                                self?.status = "发送中 \(Int((self?.progress ?? 0) * 100))%：\(prepared.displayName)"
                                self?.updateCurrentTransfer(
                                    id: transferId,
                                    progress: self?.progress ?? 0,
                                    current: current,
                                    total: total
                                )
                            }
                        }
                    )
                    await MainActor.run {
                        logFlow("MAC-SEND-COMPLETE", "transferId=\(transferId.uuidString)|kind=file")
                        self?.transferControls.removeValue(forKey: transferId)
                        self?.completeTransfer(id: transferId, success: true, detail: "发送完成")
                        self?.isSending = !(self?.transferControls.isEmpty ?? true)
                    }
                    sourceStore.release(
                        url: url,
                        groupID: artifactGroupID,
                        preserveForResume: false
                    )
                } catch {
                    let wasCancelled = control.isCancelled
                    let shouldWaitForReconnect: Bool
                    if case HMTransError.system = error {
                        shouldWaitForReconnect = true
                    } else if case HMTransError.rejected(let reason) = error,
                              reason.contains("receiver_paused") {
                        shouldWaitForReconnect = true
                    } else {
                        shouldWaitForReconnect = false
                    }
                    await MainActor.run {
                        self?.transferControls.removeValue(forKey: transferId)
                        self?.inFlightSendTransferIDs.remove(transferId)
                        self?.isSending = !(self?.transferControls.isEmpty ?? true)
                        if wasCancelled {
                            self?.status = "已取消：\(url.lastPathComponent)"
                        } else if shouldWaitForReconnect {
                            logWarn("MAC-SEND-WAITING", "transferId=\(transferId.uuidString)|error=\(error)")
                            self?.status = "连接中断，等待设备恢复：\(url.lastPathComponent)"
                            self?.markTransferWaiting(id: transferId, detail: "连接中断，已保存断点")
                            self?.scheduleAutomaticResume(id: transferId)
                        } else {
                            logErrorFlow("MAC-SEND-FAIL", "transferId=\(transferId.uuidString)|error=\(error)")
                            self?.recordDiagnostic(
                                code: "TRN-SEND-001",
                                module: "send",
                                message: "\(error)",
                                transferID: transferId.uuidString,
                                deviceID: targetDevice.deviceId
                            )
                            self?.status = "发送失败：\(error)"
                            self?.completeTransfer(id: transferId, success: false, detail: "\(error)")
                        }
                    }
                    sourceStore.release(
                        url: url,
                        groupID: groupID ?? transferId,
                        preserveForResume: shouldWaitForReconnect && !wasCancelled
                    )
                    await gate.release()
                    return
                }
            }

            await MainActor.run {
                self?.progress = 1
                self?.isSending = false
                self?.status = "发送完成"
            }
            await gate.release()
        }
    }

    nonisolated static func isDirectoryURL(_ url: URL) -> Bool {
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory)
            && isDirectory.boolValue
    }

    /// 目录树直传：不再打包 zip，直接按清单逐条目发送原始文件。
    /// 必须 nonisolated：内部 sendDirectoryTree 是阻塞式网络调用（连接/读写的信号量等待），
    /// 若留在 MainActor 上会直接阻塞主线程，手机不可达时每次 10 秒，界面就是「卡死」。
    nonisolated private func sendDirectoryTreeTask(
        url: URL,
        transferId: UUID,
        targetDevice: DeviceInfo,
        targetHost: String,
        targetPort: UInt16,
        senderDeviceId: String,
        senderName: String,
        senderFingerprint: String,
        targetSharedSecret: String,
        control: TransferControl,
        progressThrottle: TransferProgressThrottle,
        generation: Int
    ) async throws {
        let prepareStartedAt = Date()
        logFlow("MAC-TREE-PREP-BEGIN", "transferId=\(transferId.uuidString)|name=\(basenameForLog(url.path))")
        await MainActor.run {
            self.status = "正在读取文件夹结构：\(url.lastPathComponent)"
            self.updatePreparedTransfer(
                id: transferId,
                fileName: url.lastPathComponent,
                fileSize: Self.initialFileSizeForDisplay(url),
                fileType: "文件夹",
                detail: "正在读取目录结构"
            )
        }

        // 清单构建要逐文件算哈希，大目录可能持续数分钟；放到后台线程，
        // 避免阻塞主线程让用户以为界面卡死。
        let source = try await Task.detached(priority: .userInitiated) { [weak self] in
            try buildTreeSource(root: url, transferId: transferId.uuidString) { hashed, total in
                guard total > 0 else { return }
                if hashed % 100 == 0 || hashed == total {
                    logFlow("MAC-TREE-HASH-PROGRESS", "transferId=\(transferId.uuidString)|processed=\(hashed)|total=\(total)|elapsed=\(Date().timeIntervalSince(prepareStartedAt))")
                }
                Task { @MainActor in
                    self?.updatePreparedTransfer(
                        id: transferId,
                        fileName: url.lastPathComponent,
                        fileSize: Self.initialFileSizeForDisplay(url),
                        fileType: "文件夹",
                        detail: "正在计算校验值 \(hashed)/\(total) 个文件"
                    )
                }
            }
        }.value

        logFlow("MAC-TREE-PREP-END", "transferId=\(transferId.uuidString)|entries=\(source.entries.count)|files=\(source.fileCount)|bytes=\(source.totalSize)|elapsed=\(Date().timeIntervalSince(prepareStartedAt))")

        let displaySize = source.totalSize
        await MainActor.run {
            self.status = "发送 \(source.fileCount) 个文件：\(source.rootName)"
            self.updatePreparedTransfer(
                id: transferId,
                fileName: source.rootName,
                fileSize: displaySize,
                fileType: "文件夹",
                detail: "目录树直传，共 \(source.entries.count) 个条目，准备完成"
            )
            self.markTransferVerifying(id: transferId)
        }

        try sendDirectoryTree(
            source: source,
            host: targetHost,
            port: targetPort,
            transferId: transferId.uuidString,
            senderDeviceId: senderDeviceId,
            senderName: senderName,
            senderPlatform: "macOS \(ProcessInfo.processInfo.operatingSystemVersionString)",
            senderFingerprint: senderFingerprint,
            sharedSecret: targetSharedSecret,
            control: control,
            onWaitingForReceiver: {
                Task { @MainActor in
                    self.status = "等待 \(targetDevice.deviceName) 确认接收：\(source.rootName)"
                    self.updatePreparedTransfer(
                        id: transferId,
                        fileName: source.rootName,
                        fileSize: source.totalSize,
                        fileType: "文件夹",
                        detail: "已发出接收请求，等待对方确认"
                    )
                }
            },
            onProgress: { current, total in
                guard progressThrottle.shouldPublish(
                    id: transferId.uuidString,
                    current: current,
                    total: total
                ) else { return }
                Task { @MainActor in
                    if let currentIndex = self.currentTransfers.firstIndex(where: { $0.id == transferId }) {
                        self.currentTransfers[currentIndex].state = .active
                    }
                    self.progress = total == 0 ? 1 : Double(current) / Double(total)
                    self.status = "发送中 \(Int(self.progress * 100))%：\(source.rootName)"
                    self.updateCurrentTransfer(
                        id: transferId,
                        progress: self.progress,
                        current: current,
                        total: total
                    )
                }
            }
        )
    }
}
