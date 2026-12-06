import CryptoKit
import Foundation

/// 目录树直传能力标识。发现层广播它，发送端据此决定走 tree 还是回退 zip。
public let hmTransTreeCapability = "tree-v1"

/// 目录树流式校验能力标识：清单只含结构，逐文件 SHA-256 在发送过程中计算，
/// 以「字节 + 哈希尾帧」的方式送达接收端。接收端据此实现「零预哈希」的发送准备。
public let hmTransStreamingTreeCapability = "tree-v2"

/// 内容级去重能力标识：接收端保存已交付文件的内容索引，
/// 同一文件夹再次发送时先比对已存在内容，相同条目直接跳过传输。
public let hmTransTreeDedupCapability = "tree-dedup-v1"

/// 单个目录树允许的最大条目数与总字节数，与接收端 ZIP 安全检查保持同一量级。
public let maxTreeEntryCount = 100_000
public let maxTreePathLength = 4096
public let maxTreeTotalBytes: Int64 = 512 * 1_024 * 1_024 * 1_024

/// 目录树中的一个条目。空目录是一等条目：kind 为 directory，size 为 0，不带哈希。
public struct TreeEntry: Codable, Sendable, Equatable {
    public let path: String
    public let kind: String
    public let size: Int64
    public let sha256: String?

    public var isDirectory: Bool { kind == "directory" }

    public init(path: String, kind: String, size: Int64, sha256: String?) {
        self.path = path
        self.kind = kind
        self.size = size
        self.sha256 = sha256
    }
}

public struct TreeManifest: Codable, Sendable {
    public let type: String
    public let app: String
    public let version: String
    public let transferId: String
    public let rootName: String
    public let entries: [TreeEntry]

    public init(
        type: String = "tree_manifest",
        app: String = "HMTrans",
        version: String = hmTransProtocolVersion,
        transferId: String,
        rootName: String,
        entries: [TreeEntry]
    ) {
        self.type = type
        self.app = app
        self.version = version
        self.transferId = transferId
        self.rootName = rootName
        self.entries = entries
    }
}

/// 接收端在读完并校验清单后回复，resumeIndex 表示已完整落盘的条目数。
public struct TreeManifestAck: Codable, Sendable {
    public let type: String
    public let transferId: String
    public let accepted: Bool
    public let reason: String?
    public let resumeIndex: Int

    public init(
        type: String = "tree_manifest_ack",
        transferId: String,
        accepted: Bool,
        reason: String? = nil,
        resumeIndex: Int = 0
    ) {
        self.type = type
        self.transferId = transferId
        self.accepted = accepted
        self.reason = reason
        self.resumeIndex = resumeIndex
    }
}

/// 发送端已解析好的本地条目，携带真实文件地址以便按序流式发送。
public struct TreeSourceEntry: Sendable {
    public let entry: TreeEntry
    public let url: URL
}

public struct TreeSource: Sendable {
    public let rootName: String
    public let entries: [TreeSourceEntry]
    public let manifestData: Data
    public let manifestSha256: String
    public let totalSize: Int64
    public let fileCount: Int
    /// 1 = 清单内携带全部哈希（tree-v1）；2 = 结构清单，哈希随数据流发送（tree-v2）。
    public let treeVersion: Int

    public init(
        rootName: String,
        entries: [TreeSourceEntry],
        manifestData: Data,
        manifestSha256: String,
        totalSize: Int64,
        fileCount: Int,
        treeVersion: Int = 1
    ) {
        self.rootName = rootName
        self.entries = entries
        self.manifestData = manifestData
        self.manifestSha256 = manifestSha256
        self.totalSize = totalSize
        self.fileCount = fileCount
        self.treeVersion = treeVersion
    }
}

/// 去重协商：接收端按「同一设备 + 同一根目录 + 相对路径 + 大小」给出候选内容摘要。
/// 发送端只对候选条目做哈希比对，因此不会退回「发送前全量哈希」。
public struct TreeDupEntry: Codable, Sendable {
    public let index: Int
    public let sha256: String

    public init(index: Int, sha256: String) {
        self.index = index
        self.sha256 = sha256
    }
}

public struct TreeDupCandidates: Codable, Sendable {
    public let type: String
    public let transferId: String
    public let part: Int
    public let entries: [TreeDupEntry]
    public let last: Bool

    public init(
        type: String = "tree_dup_candidates",
        transferId: String,
        part: Int,
        entries: [TreeDupEntry],
        last: Bool
    ) {
        self.type = type
        self.transferId = transferId
        self.part = part
        self.entries = entries
        self.last = last
    }
}

public struct TreeDupDecision: Codable, Sendable {
    public let type: String
    public let transferId: String
    public let part: Int
    public let indices: [Int]
    public let last: Bool

    public init(
        type: String = "tree_dup_decision",
        transferId: String,
        part: Int,
        indices: [Int],
        last: Bool
    ) {
        self.type = type
        self.transferId = transferId
        self.part = part
        self.indices = indices
        self.last = last
    }
}

public struct TreeDupReady: Codable, Sendable {
    public let type: String
    public let transferId: String
    /// 接收端确认可跳过、且已从本地内容索引物化到暂存目录的条目。
    public let accepted: [Int]
    /// 接收端无法复用、需要发送端补数据的条目（索引失效或文件已被改动）。
    public let resend: [Int]

    public init(
        type: String = "tree_dup_ready",
        transferId: String,
        accepted: [Int],
        resend: [Int]
    ) {
        self.type = type
        self.transferId = transferId
        self.accepted = accepted
        self.resend = resend
    }
}

/// tree-v2 中紧跟在单个文件字节之后的哈希尾帧。
/// 接收端先按清单长度读取并同时计算 SHA-256，再读这一行做校验；
/// 因此发送端无需在发字节前先读一遍文件，哈希计算与网络发送完全重叠。
public struct TreeEntryResult: Codable, Sendable {
    public let type: String
    public let transferId: String
    public let index: Int
    public let sha256: String
    /// 已配对链路上用配对密钥对「任务/序号/路径/大小/哈希」做 HMAC，
    /// 保证逐条目哈希与 v1 清单内哈希具有同等的端到端完整性。
    public let signature: String?

    public init(
        type: String = "tree_entry",
        transferId: String,
        index: Int,
        sha256: String,
        signature: String? = nil
    ) {
        self.type = type
        self.transferId = transferId
        self.index = index
        self.sha256 = sha256
        self.signature = signature
    }
}

/// 拒绝路径穿越、绝对路径和盘符路径；规则与接收端 ZIP 条目校验一致。
public func validateTreeEntryPath(_ rawPath: String) throws {
    let name = rawPath.replacingOccurrences(of: "\\", with: "/")
    let components = name.split(separator: "/", omittingEmptySubsequences: false)
    if name.isEmpty || name.hasPrefix("/") || name.hasSuffix("/") {
        throw HMTransError.protocolError("目录树条目路径非法：\(rawPath)")
    }
    if name.range(of: "^[A-Za-z]:", options: .regularExpression) != nil {
        throw HMTransError.protocolError("目录树条目路径非法：\(rawPath)")
    }
    if components.contains("..") || components.contains(".") || components.contains("") {
        throw HMTransError.protocolError("目录树条目路径非法：\(rawPath)")
    }
    if name.utf8.count > maxTreePathLength {
        throw HMTransError.protocolError("目录树条目路径过长")
    }
    if name.utf8.contains(0) {
        throw HMTransError.protocolError("目录树条目路径包含非法字符")
    }
}

/// 校验整份清单：条目数、路径安全、累计大小与重复路径。
/// requiresHashes 为 false 时允许 tree-v2 的「结构清单」不带逐文件哈希；
/// 每条数据在接收阶段由认证后的哈希尾帧单独校验。
public func validateTreeManifest(_ manifest: TreeManifest, requiresHashes: Bool = true) throws {
    guard manifest.type == "tree_manifest", manifest.app == "HMTrans" else {
        throw HMTransError.protocolError("不支持的目录树清单")
    }
    guard !manifest.rootName.isEmpty else {
        throw HMTransError.protocolError("目录树缺少根目录名称")
    }
    try validateTreeEntryPath(manifest.rootName)
    guard manifest.entries.count <= maxTreeEntryCount else {
        throw HMTransError.protocolError("目录树条目过多")
    }
    var seen = Set<String>()
    var total: Int64 = 0
    for entry in manifest.entries {
        try validateTreeEntryPath(entry.path)
        guard seen.insert(entry.path).inserted else {
            throw HMTransError.protocolError("目录树存在重复条目：\(entry.path)")
        }
        if entry.isDirectory {
            guard entry.size == 0, entry.sha256 == nil else {
                throw HMTransError.protocolError("目录树目录条目不应携带大小或哈希")
            }
            continue
        }
        guard entry.kind == "file" else {
            throw HMTransError.protocolError("目录树条目类型非法：\(entry.kind)")
        }
        guard entry.size >= 0 else {
            throw HMTransError.protocolError("目录树条目大小非法")
        }
        if let digest = entry.sha256, !digest.isEmpty, digest.count != 64 {
            throw HMTransError.protocolError("目录树文件条目 SHA-256 格式非法")
        }
        if requiresHashes && (entry.sha256?.count ?? 0) != 64 {
            throw HMTransError.protocolError("目录树文件条目缺少 SHA-256")
        }
        total += entry.size
        guard total <= maxTreeTotalBytes else {
            throw HMTransError.protocolError("目录树总大小超过 512 GiB 上限")
        }
    }
}

/// 枚举目录并为每个文件计算 SHA-256，产出可直接发送的清单与字节。
/// 目录条目按路径排序，保证发送端与接收端的条目顺序完全一致。
/// onProgress 回报「已哈希 / 总文件数」，大目录这一步可能持续数分钟。
public func buildTreeSource(
    root: URL,
    transferId: String,
    onProgress: (@Sendable (_ hashed: Int, _ total: Int) -> Void)? = nil
) throws -> TreeSource {
    let rootName = root.lastPathComponent
    try validateTreeEntryPath(rootName)

    var collected: [TreeSourceEntry] = []
    guard let enumerator = FileManager.default.enumerator(
        at: root,
        includingPropertiesForKeys: [.isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey, .fileSizeKey],
        options: []
    ) else {
        throw HMTransError.system("无法读取文件夹：\(rootName)")
    }

    // 第一遍只枚举，不算哈希：先拿到文件总数，后续才能给出「已处理 N / 共 M」。
    var pendingHashes: [Int] = []
    for case let child as URL in enumerator {
        let values = try child.resourceValues(
            forKeys: [.isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey, .fileSizeKey]
        )
        // 符号链接无法在接收端安全还原，与 ZIP 分支一致直接拒绝。
        if values.isSymbolicLink == true {
            throw HMTransError.system("文件夹包含符号链接，无法发送：\(child.lastPathComponent)")
        }
        let relative = relativePath(of: child, under: root)
        try validateTreeEntryPath(relative)
        if values.isDirectory == true {
            collected.append(TreeSourceEntry(
                entry: TreeEntry(path: relative, kind: "directory", size: 0, sha256: nil),
                url: child
            ))
        } else if values.isRegularFile == true {
            pendingHashes.append(collected.count)
            collected.append(TreeSourceEntry(
                entry: TreeEntry(path: relative, kind: "file", size: Int64(values.fileSize ?? 0), sha256: nil),
                url: child
            ))
        }
    }

    // 第二遍逐文件算哈希并回报进度；大目录这一步可能持续数分钟，必须让界面可见。
    for (hashed, index) in pendingHashes.enumerated() {
        let target = collected[index]
        let digest = try sha256Hex(for: target.url)
        collected[index] = TreeSourceEntry(
            entry: TreeEntry(
                path: target.entry.path,
                kind: "file",
                size: target.entry.size,
                sha256: digest
            ),
            url: target.url
        )
        onProgress?(hashed + 1, pendingHashes.count)
    }

    // 父目录必须先于子条目，接收端才能逐级建目录。
    collected.sort { $0.entry.path < $1.entry.path }

    guard collected.count <= maxTreeEntryCount else {
        throw HMTransError.system("文件夹条目过多，无法发送")
    }

    var total: Int64 = 0
    var fileCount = 0
    for item in collected where !item.entry.isDirectory {
        total += item.entry.size
        fileCount += 1
    }
    guard total <= maxTreeTotalBytes else {
        throw HMTransError.system("文件夹总大小超过 512 GiB 上限")
    }

    let manifest = TreeManifest(
        transferId: transferId,
        rootName: rootName,
        entries: collected.map(\.entry)
    )
    let data = try JSONEncoder().encode(manifest)
    let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    return TreeSource(
        rootName: rootName,
        entries: collected,
        manifestData: data,
        manifestSha256: digest,
        totalSize: total,
        fileCount: fileCount,
        treeVersion: 1
    )
}

/// 只枚举结构、不预哈希的 tree-v2 清单构建。
/// 大目录（数十万文件 / 数百 GB）准备阶段从「复制 + 全量哈希」降为「复制 + 枚举」，
/// 哈希改为随发送流增量计算，首次字节前的等待不再随总字节数增长。
public func buildStreamingTreeSource(
    root: URL,
    transferId: String
) throws -> TreeSource {
    let rootName = root.lastPathComponent
    try validateTreeEntryPath(rootName)

    var collected: [TreeSourceEntry] = []
    guard let enumerator = FileManager.default.enumerator(
        at: root,
        includingPropertiesForKeys: [.isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey, .fileSizeKey],
        options: []
    ) else {
        throw HMTransError.system("无法读取文件夹：\(rootName)")
    }

    for case let child as URL in enumerator {
        let values = try child.resourceValues(
            forKeys: [.isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey, .fileSizeKey]
        )
        if values.isSymbolicLink == true {
            throw HMTransError.system("文件夹包含符号链接，无法发送：\(child.lastPathComponent)")
        }
        let relative = relativePath(of: child, under: root)
        try validateTreeEntryPath(relative)
        if values.isDirectory == true {
            collected.append(TreeSourceEntry(
                entry: TreeEntry(path: relative, kind: "directory", size: 0, sha256: nil),
                url: child
            ))
        } else if values.isRegularFile == true {
            collected.append(TreeSourceEntry(
                entry: TreeEntry(path: relative, kind: "file", size: Int64(values.fileSize ?? 0), sha256: nil),
                url: child
            ))
        }
    }

    collected.sort { $0.entry.path < $1.entry.path }
    guard collected.count <= maxTreeEntryCount else {
        throw HMTransError.system("文件夹条目过多，无法发送")
    }
    var total: Int64 = 0
    var fileCount = 0
    for item in collected where !item.entry.isDirectory {
        total += item.entry.size
        fileCount += 1
    }
    guard total <= maxTreeTotalBytes else {
        throw HMTransError.system("文件夹总大小超过 512 GiB 上限")
    }

    let manifest = TreeManifest(transferId: transferId, rootName: rootName, entries: collected.map(\.entry))
    let data = try JSONEncoder().encode(manifest)
    let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    return TreeSource(
        rootName: rootName,
        entries: collected,
        manifestData: data,
        manifestSha256: digest,
        totalSize: total,
        fileCount: fileCount,
        treeVersion: 2
    )
}

/// 清单只含文件与目录两类条目；完全没有任何条目时视为空文件夹。
public func treeHasEntries(_ source: TreeSource) -> Bool {
    !source.entries.isEmpty
}

private func relativePath(of child: URL, under root: URL) -> String {
    let rootPath = root.standardizedFileURL.path
    let childPath = child.standardizedFileURL.path
    guard childPath.hasPrefix(rootPath) else { return child.lastPathComponent }
    var suffix = String(childPath.dropFirst(rootPath.count))
    while suffix.hasPrefix("/") { suffix.removeFirst() }
    return suffix
}
