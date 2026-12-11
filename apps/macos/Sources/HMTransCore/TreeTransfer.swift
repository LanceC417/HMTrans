import CryptoKit
import Foundation
import OSLog

private let treeLog = Logger(subsystem: "com.linksc.hmtrans", category: "tree")

/// 目录树数据帧的收发块大小。1 MiB 在高延迟 Wi-Fi 上会让逐块发送退化为停等，
/// 4 MiB 配合发送端 4 块流水线可以把带宽吃满，同时仍受内存与 TCP 缓冲约束。
let treePayloadChunkSize = 4 * 1_024 * 1_024

/// 目录树直传的发送与接收。载荷不再是 zip，而是「清单 + 逐条目字节流」。
///
/// 线协议顺序：
/// 1. 发送端发 `file_meta`（payloadKind = "tree"，fileSize 为全部文件字节总和）。
/// 2. 接收端回 `receive_decision`。
/// 3. 发送端发清单 JSON 字节，随后逐条目发送文件内容。
/// 4. 接收端校验全部条目后原子发布目录，回 `transfer_result`。
/// 5. 发送端回 `transfer_ack`。
///
/// 断点续传粒度是「条目」而非字节：接收端在清单确认帧里给出 resumeIndex，
/// 发送端从该条目继续，已落盘条目不再重传。
public func sendDirectoryTree(
    source: TreeSource,
    host: String,
    port: UInt16 = defaultPort,
    transferId: String = UUID().uuidString,
    senderDeviceId: String? = nil,
    senderName: String? = nil,
    senderPlatform: String? = nil,
    senderFingerprint: String? = nil,
    sharedSecret: String? = nil,
    networkTimeout: TimeInterval = 30,
    control: TransferControl? = nil,
    receiveDecisionTimeout: TimeInterval = hmTransReceiveDecisionTimeout,
    onWaitingForReceiver: (() -> Void)? = nil,
    onProgress: ProgressHandler? = nil
) throws {
    let sendStartedAt = Date()
    treeLog.info("TREE-SEND-BEGIN \(transferId, privacy: .public) entries=\(source.entries.count) total=\(source.totalSize)")
    try control?.waitIfNeeded()

    let totalChunks = Int((source.totalSize + Int64(defaultChunkSize) - 1) / Int64(defaultChunkSize))
    let unsignedMeta = FileMeta(
        transferId: transferId,
        senderDeviceId: senderDeviceId,
        senderName: senderName,
        senderPlatform: senderPlatform,
        fileName: source.rootName,
        fileSize: source.totalSize,
        sha256: source.manifestSha256,
        totalChunks: totalChunks,
        resumeSupported: true,
        sourceKind: "folder",
        payloadKind: "tree",
        sourceName: source.rootName,
        sourceSize: source.totalSize,
        sourceFileCount: source.fileCount,
        senderFingerprint: senderFingerprint,
        manifestSize: Int64(source.manifestData.count),
        entryCount: source.entries.count
    )
    let meta = if let sharedSecret {
        try authenticatedFileMeta(unsignedMeta, sharedSecret: sharedSecret)
    } else {
        unsignedMeta
    }

    let connection = try BlockingNetworkConnection.connect(
        host: host,
        port: port,
        operationTimeout: networkTimeout
    )
    control?.installCancellationHandler { connection.cancel() }
    defer { connection.cancel() }

    try control?.waitIfNeeded()
    try sendJSONLine(meta, connection: connection)
    onWaitingForReceiver?()

    let decision: ReceiveDecision = try readJSONLine(
        connection: connection,
        totalTimeout: receiveDecisionTimeout
    )
    treeLog.info("TREE-DECISION \(transferId, privacy: .public) accepted=\(decision.accepted) elapsed=\(Date().timeIntervalSince(sendStartedAt))")
    guard decision.accepted else {
        throw HMTransError.rejected("接收方拒绝：\(decision.reason ?? "无原因")")
    }

    // 清单始终完整重发：它很小，且接收端靠它的哈希判断能否复用已有分片。
    try connection.send(source.manifestData)

    let ack: TreeManifestAck = try readJSONLine(connection: connection)
    treeLog.info("TREE-MANIFEST-ACK \(transferId, privacy: .public) accepted=\(ack.accepted) resume=\(ack.resumeIndex) elapsed=\(Date().timeIntervalSince(sendStartedAt))")
    guard ack.type == "tree_manifest_ack", ack.transferId == transferId else {
        throw HMTransError.protocolError("目录树清单确认无效")
    }
    guard ack.accepted else {
        throw HMTransError.rejected("接收方拒绝目录树：\(ack.reason ?? "无原因")")
    }

    let resumeIndex = ack.resumeIndex
    guard resumeIndex >= 0, resumeIndex <= source.entries.count else {
        throw HMTransError.protocolError("接收方返回了无效断点：\(resumeIndex)")
    }

    // 进度按「全部文件字节」统计，与 file_meta.fileSize 保持一致。
    var sent = source.entries.prefix(resumeIndex).reduce(Int64(0)) { partial, item in
        partial + (item.entry.isDirectory ? 0 : item.entry.size)
    }
    onProgress?(sent, source.totalSize)

    for item in source.entries.dropFirst(resumeIndex) {
        try control?.waitIfNeeded()
        if item.entry.isDirectory { continue }
        // 闭包按值捕获基准偏移，避免在并发回调里引用可变变量。
        let base = sent
        try streamFile(
            item.url,
            connection: connection,
            fileSize: item.entry.size,
            startingOffset: 0,
            control: control
        ) { current, _ in
            onProgress?(base + current, source.totalSize)
        }
        sent += item.entry.size
        onProgress?(sent, source.totalSize)
    }
    treeLog.info("TREE-BYTES-DONE \(transferId, privacy: .public) sent=\(sent) total=\(source.totalSize) elapsed=\(Date().timeIntervalSince(sendStartedAt))")

    try control?.waitIfNeeded()
    let result: TransferResult = try readJSONLine(connection: connection)
    treeLog.info("TREE-RESULT-LINE \(transferId, privacy: .public) type=\(result.type, privacy: .public) resultId=\(result.transferId, privacy: .public) elapsed=\(Date().timeIntervalSince(sendStartedAt))")
    guard result.transferId == transferId else {
        throw HMTransError.protocolError("接收方回执任务不匹配：\(result.transferId)")
    }
    guard result.type == "transfer_success" else {
        throw HMTransError.protocolError("接收方报告失败：\(result.reason ?? "unknown")")
    }
    try? sendJSONLine(TransferAck(transferId: transferId), connection: connection)
}

/// tree-v2 发送端：清单只带结构，逐文件边读边算 SHA-256 并在文件字节后追加哈希尾帧。
/// 目前产品路径由 HarmonyOS 发送端使用 v2；这里保留同构实现，供回环测试与后续能力复用。
public func sendStreamingDirectoryTree(
    source: TreeSource,
    host: String,
    port: UInt16 = defaultPort,
    transferId: String = UUID().uuidString,
    senderDeviceId: String? = nil,
    senderName: String? = nil,
    senderPlatform: String? = nil,
    senderFingerprint: String? = nil,
    sharedSecret: String? = nil,
    dedupe: Bool = false,
    networkTimeout: TimeInterval = 30,
    control: TransferControl? = nil,
    receiveDecisionTimeout: TimeInterval = hmTransReceiveDecisionTimeout,
    onWaitingForReceiver: (() -> Void)? = nil,
    onProgress: ProgressHandler? = nil
) throws {
    let sendStartedAt = Date()
    treeLog.info("TREE-V2-SEND-BEGIN \(transferId, privacy: .public) entries=\(source.entries.count) total=\(source.totalSize)")
    try control?.waitIfNeeded()

    let totalChunks = Int((source.totalSize + Int64(defaultChunkSize) - 1) / Int64(defaultChunkSize))
    let unsignedMeta = FileMeta(
        transferId: transferId,
        senderDeviceId: senderDeviceId,
        senderName: senderName,
        senderPlatform: senderPlatform,
        fileName: source.rootName,
        fileSize: source.totalSize,
        sha256: source.manifestSha256,
        totalChunks: totalChunks,
        resumeSupported: true,
        sourceKind: "folder",
        payloadKind: "tree",
        sourceName: source.rootName,
        sourceSize: source.totalSize,
        sourceFileCount: source.fileCount,
        senderFingerprint: senderFingerprint,
        manifestSize: Int64(source.manifestData.count),
        entryCount: source.entries.count,
        treeVersion: 2,
        dedupe: dedupe ? true : nil
    )
    let meta = if let sharedSecret {
        try authenticatedFileMeta(unsignedMeta, sharedSecret: sharedSecret)
    } else {
        unsignedMeta
    }

    let connection = try BlockingNetworkConnection.connect(
        host: host,
        port: port,
        operationTimeout: networkTimeout
    )
    control?.installCancellationHandler { connection.cancel() }
    defer { connection.cancel() }

    try control?.waitIfNeeded()
    try sendJSONLine(meta, connection: connection)
    onWaitingForReceiver?()
    // 接收方可能要等用户点「接收」，不能沿用控制消息默认的 30 秒。
    let decision: ReceiveDecision = try readJSONLine(
        connection: connection,
        totalTimeout: receiveDecisionTimeout
    )
    guard decision.accepted else {
        throw HMTransError.rejected("接收方拒绝：\(decision.reason ?? "无原因")")
    }
    try connection.send(source.manifestData)
    let ack: TreeManifestAck = try readJSONLine(connection: connection)
    guard ack.type == "tree_manifest_ack", ack.transferId == transferId else {
        throw HMTransError.protocolError("目录树清单确认无效")
    }
    guard ack.accepted else {
        throw HMTransError.rejected("接收方拒绝目录树：\(ack.reason ?? "无原因")")
    }
    let resumeIndex = ack.resumeIndex
    guard resumeIndex >= 0, resumeIndex <= source.entries.count else {
        throw HMTransError.protocolError("接收方返回了无效断点：\(resumeIndex)")
    }

    var sent = source.entries.prefix(resumeIndex).reduce(Int64(0)) { partial, item in
        partial + (item.entry.isDirectory ? 0 : item.entry.size)
    }
    onProgress?(sent, source.totalSize)

    // 内容级去重（与 HarmonyOS 发送端同一套帧）：接收端给出候选摘要，
    // 发送端只对候选文件哈希比对，一致则跳过发送。
    var skipIndices = Set<Int>()
    if dedupe {
        var candidates: [Int: String] = [:]
        while true {
            let frame: TreeDupCandidates = try readJSONLine(connection: connection)
            guard frame.type == "tree_dup_candidates", frame.transferId == transferId else {
                throw HMTransError.protocolError("目录树去重候选帧无效")
            }
            for item in frame.entries where item.index >= resumeIndex && item.index < source.entries.count {
                candidates[item.index] = item.sha256
            }
            if frame.last { break }
        }
        var matched: [Int] = []
        for (index, digest) in candidates {
            let item = source.entries[index]
            guard !item.entry.isDirectory else { continue }
            if try sha256Hex(for: item.url, control: control) == digest {
                matched.append(index)
            }
        }
        matched.sort()
        if matched.isEmpty {
            try sendJSONLine(
                TreeDupDecision(transferId: transferId, part: 0, indices: [], last: true),
                connection: connection
            )
        } else {
            let chunk = 1_000
            var part = 0
            while part * chunk < matched.count {
                let lower = part * chunk
                let upper = min(matched.count, lower + chunk)
                try sendJSONLine(
                    TreeDupDecision(
                        transferId: transferId,
                        part: part,
                        indices: Array(matched[lower..<upper]),
                        last: upper >= matched.count
                    ),
                    connection: connection
                )
                part += 1
            }
        }
        let ready: TreeDupReady = try readJSONLine(connection: connection)
        guard ready.type == "tree_dup_ready", ready.transferId == transferId else {
            throw HMTransError.protocolError("目录树去重确认帧无效")
        }
        for index in ready.accepted { skipIndices.insert(index) }
        treeLog.info("TREE-DUP-READY-\(transferId, privacy: .public) accepted=\(ready.accepted.count) resend=\(ready.resend.count)")
    }

    for index in resumeIndex..<source.entries.count {
        try control?.waitIfNeeded()
        let item = source.entries[index]
        if item.entry.isDirectory { continue }
        if skipIndices.contains(index) {
            sent += item.entry.size
            onProgress?(sent, source.totalSize)
            continue
        }
        let handle = try FileHandle(forReadingFrom: item.url)
        defer { try? handle.close() }
        var hasher = SHA256()
        var entrySent: Int64 = 0
        let base = sent
        while true {
            try control?.waitIfNeeded()
            let data = try handle.read(upToCount: defaultChunkSize) ?? Data()
            if data.isEmpty { break }
            hasher.update(data: data)
            try connection.send(data)
            entrySent += Int64(data.count)
            onProgress?(base + entrySent, source.totalSize)
        }
        let digest = hasher.finalize().map { String(format: "%02x", $0) }.joined()
        let trailer: TreeEntryResult
        if let sharedSecret {
            trailer = try authenticateTreeEntry(
                sharedSecret: sharedSecret,
                transferId: transferId,
                index: index,
                path: item.entry.path,
                size: item.entry.size,
                sha256: digest
            )
        } else {
            trailer = TreeEntryResult(transferId: transferId, index: index, sha256: digest)
        }
        try sendJSONLine(trailer, connection: connection)
        sent += item.entry.size
        onProgress?(sent, source.totalSize)
    }

    try control?.waitIfNeeded()
    let result: TransferResult = try readJSONLine(connection: connection)
    guard result.transferId == transferId else {
        throw HMTransError.protocolError("接收方回执任务不匹配：\(result.transferId)")
    }
    guard result.type == "transfer_success" else {
        throw HMTransError.protocolError("接收方报告失败：\(result.reason ?? "unknown")")
    }
    try? sendJSONLine(TransferAck(transferId: transferId), connection: connection)
    treeLog.info("TREE-V2-SEND-DONE \(transferId, privacy: .public) elapsed=\(Date().timeIntervalSince(sendStartedAt))")
}

/// 目录树接收的暂存布局与续传状态。
struct TreeReceiveStaging {
    let root: URL
    let manifestURL: URL
    let progressURL: URL

    static func make(stagingRoot: URL, transferID: String) throws -> TreeReceiveStaging {
        let safeID = transferID.replacingOccurrences(
            of: "[^A-Za-z0-9._-]",
            with: "_",
            options: .regularExpression
        )
        let name = safeID.isEmpty ? UUID().uuidString : safeID
        let root = stagingRoot.appendingPathComponent("\(name)-tree", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return TreeReceiveStaging(
            root: root,
            manifestURL: stagingRoot.appendingPathComponent("\(name)-tree.manifest.json"),
            progressURL: stagingRoot.appendingPathComponent("\(name)-tree.progress.json")
        )
    }
}

/// 记录已完整落盘并通过哈希校验的条目数，用于断点续传。
private struct TreeProgressState: Codable {
    let manifestSha256: String
    let completedIndex: Int
    let entrySHA256: [String]?
}

private struct TreeProgress {
    let recordedIndex: Int
    let entrySHA256: [String]
}

private func loadTreeProgress(_ url: URL, manifestSha256: String) -> TreeProgress {
    guard let data = try? Data(contentsOf: url),
          let state = try? JSONDecoder().decode(TreeProgressState.self, from: data),
          state.manifestSha256 == manifestSha256,
          state.completedIndex >= 0 else {
        return TreeProgress(recordedIndex: 0, entrySHA256: [])
    }
    var hashes = state.entrySHA256 ?? []
    if hashes.count > state.completedIndex {
        hashes = Array(hashes.prefix(state.completedIndex))
    }
    return TreeProgress(recordedIndex: state.completedIndex, entrySHA256: hashes)
}

private func saveTreeProgress(
    _ url: URL,
    manifestSha256: String,
    completedIndex: Int,
    entrySHA256: [String]
) {
    let state = TreeProgressState(
        manifestSha256: manifestSha256,
        completedIndex: completedIndex,
        entrySHA256: Array(entrySHA256.prefix(completedIndex))
    )
    guard let data = try? JSONEncoder().encode(state) else { return }
    try? data.write(to: url, options: .atomic)
}

/// 接收目录树：读清单、建目录、逐条目落盘并校验，全部通过后原子发布。
///
/// tree-v1：清单内已带全部 SHA-256，逐条目写入后校验。
/// tree-v2：清单只含结构；发送端在「文件字节之后」跟一条带 HMAC 的哈希尾帧。
/// 接收端边写盘边增量计算 SHA-256，再与尾帧比对——不再落盘后重读文件，
/// 也不需要发送端在发首字节前先完整读一遍所有文件。
func receiveDirectoryTree(
    connection: BlockingNetworkConnection,
    meta: FileMeta,
    stagingRoot: URL,
    outputDirectory: URL,
    onProgress: ReceiveProgressHandler?,
    entrySecret: String? = nil,
    catalog: TreeContentCatalog = .shared
) throws -> URL {
    let receiveStartedAt = Date()
    let treeVersion = meta.treeVersion ?? 1
    treeLog.info("TREE-RECV-BEGIN \(meta.transferId, privacy: .public) manifestSize=\(meta.manifestSize ?? 0) version=\(treeVersion)")
    guard meta.payloadKind == "tree" else {
        throw HMTransError.protocolError("非目录树载荷")
    }
    guard treeVersion == 1 || treeVersion == 2 else {
        throw HMTransError.protocolError("不支持的目录树协议版本：\(treeVersion)")
    }
    guard let manifestSize = meta.manifestSize, manifestSize > 0, manifestSize <= 32 * 1_024 * 1_024 else {
        throw HMTransError.protocolError("目录树清单大小非法")
    }

    let staging = try TreeReceiveStaging.make(stagingRoot: stagingRoot, transferID: meta.transferId)

    // 清单按声明长度精确读取，随后立即校验哈希，避免把伪造清单落到磁盘。
    let manifestData = try connection.readExactBytes(count: Int(manifestSize))
    let digest = sha256Hex(for: manifestData)
    guard digest == meta.sha256 else {
        throw HMTransError.protocolError("目录树清单 SHA-256 不一致")
    }
    let manifest = try JSONDecoder().decode(TreeManifest.self, from: manifestData)
    guard manifest.transferId == meta.transferId else {
        throw HMTransError.protocolError("目录树清单任务不匹配")
    }
    try validateTreeManifest(manifest, requiresHashes: treeVersion == 1)
    guard Int64(manifest.entries.reduce(Int64(0)) { $0 + ($1.isDirectory ? 0 : $1.size) }) == meta.fileSize else {
        throw HMTransError.protocolError("目录树清单大小与元数据不一致")
    }
    if let declaredCount = meta.entryCount, declaredCount != manifest.entries.count {
        throw HMTransError.protocolError("目录树条目数与元数据不一致")
    }

    let stagingRootPath = staging.root
    let progress = loadTreeProgress(staging.progressURL, manifestSha256: meta.sha256)
    let resumeIndex = min(progress.recordedIndex, manifest.entries.count)

    // 续传前逐条重算已落盘内容的 SHA-256，不能只比大小：
    // 前缀文件可能被截断、替换或来自旧版本的不可靠进度。
    // v1 清单自带哈希，旧进度缺逐条记录时可用清单补齐；
    // v2 清单没有哈希，缺记录就无法复验，只能从可验证边界重收。
    var expectedHashes = progress.entrySHA256
    var verifyCount = resumeIndex
    if treeVersion == 1 {
        while expectedHashes.count < verifyCount {
            expectedHashes.append(manifest.entries[expectedHashes.count].sha256 ?? "")
        }
    } else {
        verifyCount = min(verifyCount, expectedHashes.count)
    }
    var verifiedIndex = 0
    if verifyCount > 0 {
        verifiedIndex = verifyTreePrefix(
            manifest: manifest,
            root: stagingRootPath,
            hashes: Array(expectedHashes.prefix(verifyCount)),
            count: verifyCount
        )
    }
    if verifiedIndex == 0 {
        try? FileManager.default.removeItem(at: stagingRootPath)
        try FileManager.default.createDirectory(at: stagingRootPath, withIntermediateDirectories: true)
    }

    // 空间检查按剩余条目计算，避免与已完成部分重复占用。
    let remainingBytes = manifest.entries.dropFirst(verifiedIndex).reduce(Int64(0)) { partial, entry in
        partial + (entry.isDirectory ? 0 : entry.size)
    }
    let safetyMargin: Int64 = 64 * 1_024 * 1_024
    if let available = try? stagingRoot.resourceValues(
        forKeys: [.volumeAvailableCapacityForImportantUsageKey]
    ).volumeAvailableCapacityForImportantUsage,
       available < remainingBytes + safetyMargin {
        try sendJSONLine(
            TreeManifestAck(
                transferId: meta.transferId,
                accepted: false,
                reason: "insufficient_space:required=\(remainingBytes + safetyMargin),available=\(available)"
            ),
            connection: connection
        )
        throw HMTransError.system("目录树接收空间不足")
    }

    try? manifestData.write(to: staging.manifestURL, options: .atomic)
    try sendJSONLine(
        TreeManifestAck(transferId: meta.transferId, accepted: true, resumeIndex: verifiedIndex),
        connection: connection
    )
    treeLog.info("TREE-RECV-ACK-SENT \(meta.transferId, privacy: .public) resume=\(verifiedIndex) elapsed=\(Date().timeIntervalSince(receiveStartedAt))")

    // 内容级去重：发送端请求、接收端索引中有候选时，先交换摘要再决定哪些条目可以跳过。
    // 只对「同一设备 + 同一根目录 + 同一相对路径 + 相同大小」的候选做比对，
    // 发送端仅对这些候选计算 SHA-256，不会退回「发送前全量哈希」。
    var dedupAccepted = Set<Int>()
    var dedupHashes: [Int: String] = [:]
    let dedupeRequested = meta.dedupe == true && treeVersion == 2
    if dedupeRequested {
        let deviceID = meta.senderDeviceId ?? ""
        let candidates = catalog.candidates(
            deviceID: deviceID,
            rootName: manifest.rootName,
            manifest: manifest,
            fromIndex: verifiedIndex
        )
        var candidateHashes: [Int: String] = [:]
        for candidate in candidates { candidateHashes[candidate.index] = candidate.sha256 }
        treeLog.info("TREE-DUP-CANDIDATES \(meta.transferId, privacy: .public) count=\(candidates.count) from=\(verifiedIndex)")
        let chunkSize = 400
        var part = 0
        if candidates.isEmpty {
            try sendJSONLine(
                TreeDupCandidates(transferId: meta.transferId, part: 0, entries: [], last: true),
                connection: connection
            )
        } else {
            while part * chunkSize < candidates.count {
                let lower = part * chunkSize
                let upper = min(candidates.count, lower + chunkSize)
                let slice = Array(candidates[lower..<upper])
                try sendJSONLine(
                    TreeDupCandidates(
                        transferId: meta.transferId,
                        part: part,
                        entries: slice,
                        last: upper >= candidates.count
                    ),
                    connection: connection
                )
                part += 1
            }
        }

        var requested: Set<Int> = []
        while true {
            let decision: TreeDupDecision = try readJSONLine(connection: connection)
            guard decision.type == "tree_dup_decision", decision.transferId == meta.transferId else {
                throw HMTransError.protocolError("目录树去重决定无效")
            }
            for index in decision.indices where index >= verifiedIndex && index < manifest.entries.count {
                requested.insert(index)
            }
            if decision.last { break }
        }

        var accepted: [Int] = []
        var resend: [Int] = []
        for index in requested.sorted() {
            let entry = manifest.entries[index]
            guard !entry.isDirectory else { continue }
            if catalog.materialize(
                deviceID: deviceID,
                rootName: manifest.rootName,
                manifestEntry: entry,
                index: index,
                stagingRoot: stagingRootPath
            ) {
                accepted.append(index)
                dedupAccepted.insert(index)
                if let digest = candidateHashes[index] { dedupHashes[index] = digest }
            } else {
                resend.append(index)
            }
        }
        try sendJSONLine(
            TreeDupReady(transferId: meta.transferId, accepted: accepted, resend: resend),
            connection: connection
        )
        treeLog.info("TREE-DUP-READY \(meta.transferId, privacy: .public) accepted=\(accepted.count) resend=\(resend.count)")
    }

    var completed = verifiedIndex
    var receivedBytes = manifest.entries.prefix(verifiedIndex).reduce(Int64(0)) { partial, entry in
        partial + (entry.isDirectory ? 0 : entry.size)
    }
    onProgress?(meta, receivedBytes, meta.fileSize)
    var receivedHashes: [String: String] = [:]
    for index in 0..<verifiedIndex {
        let entry = manifest.entries[index]
        guard !entry.isDirectory, index < expectedHashes.count else { continue }
        receivedHashes[entry.path] = expectedHashes[index]
    }
    var completedEntryHashes = Array(expectedHashes.prefix(verifiedIndex))

    for (index, entry) in manifest.entries.enumerated() where index >= verifiedIndex {
        let destination = stagingRootPath.appendingPathComponent(entry.path)
        if entry.isDirectory {
            // 空目录是合法条目，必须原样建出来。
            try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
            completedEntryHashes.append("")
        } else if dedupAccepted.contains(index) {
            // 已在去重阶段从本地索引物化：内容就是上次校验通过的那份，直接计入完成。
            let digest = dedupHashes[index] ?? (try? sha256Hex(for: destination)) ?? ""
            receivedHashes[entry.path] = digest
            completedEntryHashes.append(digest)
            receivedBytes += entry.size
            onProgress?(meta, receivedBytes, meta.fileSize)
        } else {
            try FileManager.default.createDirectory(
                at: destination.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            let base = receivedBytes
            let actual = try connection.readPayloadHashing(
                to: destination,
                fileSize: entry.size,
                startingOffset: 0,
                chunkSize: treePayloadChunkSize
            ) { current, _ in
                onProgress?(meta, base + current, meta.fileSize)
            }

            if treeVersion == 2 {
                // 哈希尾帧：校验任务/序号归属，已配对时再用配对密钥校验 HMAC，
                // 保证逐条目哈希和 v1 清单内哈希一样不可被中间人替换。
                let result: TreeEntryResult = try readJSONLine(connection: connection)
                guard result.type == "tree_entry",
                      result.transferId == meta.transferId,
                      result.index == index,
                      result.sha256.count == 64 else {
                    throw HMTransError.protocolError("目录树哈希尾帧无效：\(entry.path)")
                }
                if let entrySecret {
                    guard verifyTreeEntryAuthentication(
                        result,
                        transferId: meta.transferId,
                        path: entry.path,
                        size: entry.size,
                        sharedSecret: entrySecret
                    ) else {
                        throw HMTransError.protocolError("目录树哈希尾帧认证失败：\(entry.path)")
                    }
                }
                guard actual == result.sha256 else {
                    throw HMTransError.protocolError("目录树条目校验失败：\(entry.path)")
                }
                receivedHashes[entry.path] = result.sha256
                completedEntryHashes.append(result.sha256)
            } else {
                guard actual == entry.sha256 else {
                    throw HMTransError.protocolError("目录树条目校验失败：\(entry.path)")
                }
                let digest = entry.sha256 ?? actual
                receivedHashes[entry.path] = digest
                completedEntryHashes.append(digest)
            }
            receivedBytes += entry.size
            onProgress?(meta, receivedBytes, meta.fileSize)
        }
        completed = index + 1
        saveTreeProgress(
            staging.progressURL,
            manifestSha256: meta.sha256,
            completedIndex: completed,
            entrySHA256: completedEntryHashes
        )
    }

    // 发布前再按清单复验一次整个暂存树，防止接收完成后内容被截断或替换。
    try validateStagedTree(
        manifest: manifest,
        root: stagingRootPath,
        entryHashes: completedEntryHashes
    )

    // 全部条目校验通过后才整体发布，用户不会看到半成品目录。
    let destination = uniqueDestinationURL(directory: outputDirectory, fileName: manifest.rootName)
    try atomicPublish(source: stagingRootPath, destination: destination)
    try? FileManager.default.removeItem(at: staging.manifestURL)
    try? FileManager.default.removeItem(at: staging.progressURL)
    // 登记本次交付内容：同一文件夹下一次发送时可跳过内容一致的条目。
    catalog.record(
        deviceID: meta.senderDeviceId ?? "",
        rootName: manifest.rootName,
        manifest: manifest,
        hashes: receivedHashes,
        destination: destination
    )
    treeLog.info("TREE-RECV-DONE \(meta.transferId, privacy: .public) elapsed=\(Date().timeIntervalSince(receiveStartedAt)) dup=\(dedupAccepted.count)")
    return destination
}

/// 按 UTF-8 内容逐条复验可续传前缀，返回从第 0 条起连续完整的条目数。
/// 任何一条缺失、大小不符、哈希不符或缺少可信哈希都立即停止，
/// 调用方会把该位置之后的内容全部重收。
private func verifyTreePrefix(
    manifest: TreeManifest,
    root: URL,
    hashes: [String],
    count: Int
) -> Int {
    var verified = 0
    for index in 0..<min(count, manifest.entries.count) {
        let entry = manifest.entries[index]
        let url = root.appendingPathComponent(entry.path)
        if entry.isDirectory {
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory),
                  isDirectory.boolValue else { break }
        } else {
            let expected: String?
            if index < hashes.count, !hashes[index].isEmpty {
                expected = hashes[index]
            } else {
                expected = entry.sha256
            }
            guard let expected,
                  let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
                  (attributes[.type] as? FileAttributeType) != .typeDirectory,
                  let size = (attributes[.size] as? NSNumber)?.int64Value,
                  size == entry.size,
                  (try? sha256Hex(for: url)) == expected else { break }
        }
        verified = index + 1
    }
    return verified
}

/// 发布前按清单复验整个暂存树：内容哈希、大小、类型都必须一致，
/// 且暂存区不能有清单之外的条目。任何不一致都阻止发布。
private func validateStagedTree(manifest: TreeManifest, root: URL, entryHashes: [String]) throws {
    guard entryHashes.count >= manifest.entries.count else {
        throw HMTransError.protocolError("目录树暂存校验记录不完整")
    }
    let expectedPaths = Set(manifest.entries.map(\.path))
    let enumerator = FileManager.default.enumerator(
        at: root,
        includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
        options: []
    )
    while let url = enumerator?.nextObject() as? URL {
        let relativePath: String
        if url.path.hasPrefix(root.path + "/") {
            relativePath = String(url.path.dropFirst(root.path.count + 1))
        } else {
            relativePath = url.path
        }
        guard expectedPaths.contains(relativePath) else {
            throw HMTransError.protocolError("目录树暂存区存在清单外条目：\(relativePath)")
        }
        if (try? url.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == true {
            throw HMTransError.protocolError("目录树暂存区不允许符号链接：\(relativePath)")
        }
    }

    for (index, entry) in manifest.entries.enumerated() {
        let url = root.appendingPathComponent(entry.path)
        if entry.isDirectory {
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory),
                  isDirectory.boolValue else {
                throw HMTransError.protocolError("目录树暂存目录缺失：\(entry.path)")
            }
            continue
        }
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        guard (attributes[.type] as? FileAttributeType) != .typeDirectory,
              let size = (attributes[.size] as? NSNumber)?.int64Value,
              size == entry.size else {
            throw HMTransError.protocolError("目录树暂存文件大小不符：\(entry.path)")
        }
        let expected = index < entryHashes.count && !entryHashes[index].isEmpty
            ? entryHashes[index]
            : (entry.sha256 ?? "")
        guard !expected.isEmpty, (try? sha256Hex(for: url)) == expected else {
            throw HMTransError.protocolError("目录树暂存文件校验失败：\(entry.path)")
        }
    }
}
