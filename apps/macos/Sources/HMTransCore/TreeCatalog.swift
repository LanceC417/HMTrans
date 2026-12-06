import Darwin
import Foundation
import OSLog

private let catalogLog = Logger(subsystem: "com.linksc.hmtrans", category: "tree")

/// 已交付内容索引：记录每个成功接收的目录树条目「相对路径 → 大小 + SHA-256 + 本地文件」。
///
/// 用途：同一文件夹第二次发送时，接收端先给出「我本地已有相同路径、相同大小」的候选，
/// 发送端只对这些候选做 SHA-256 比对；内容完全一致才跳过传输。因此：
/// - 文件被删除/改名（相对路径变化）：不再是候选，正常重传；
/// - 同名但内容不同（哈希不同）：发送端算完哈希发现不一致，正常重传；
/// - 文件大小变了：不进入候选，正常重传。
///
/// 索引只保存接收端自己校验通过的内容，发送端无法用伪造条目让接收端跳过文件；
/// 物化时仍会复核文件存在、大小与 mtime，避免索引过期。
public final class TreeContentCatalog: @unchecked Sendable {
    public static let shared = TreeContentCatalog()

    struct Entry: Codable, Sendable {
        let size: Int64
        let sha256: String
        let path: String
        let mtime: Double
    }

    private struct Snapshot: Codable {
        var version: Int
        var entries: [String: Entry]
    }

    private let lock = NSLock()
    private let fileURL: URL
    private var entries: [String: Entry] = [:]
    private var loaded = false
    private var dirty = false
    private let maximumEntries = 200_000

    public init(fileURL: URL? = nil) {
        if let fileURL {
            self.fileURL = fileURL
        } else {
            let base = (try? FileManager.default.url(
                for: .applicationSupportDirectory,
                in: .userDomainMask,
                appropriateFor: nil,
                create: true
            )) ?? URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            let root = base.appendingPathComponent("HMTrans", isDirectory: true)
            try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            self.fileURL = root.appendingPathComponent("TreeCatalog.json", isDirectory: false)
        }
    }

    private func key(deviceID: String, rootName: String, path: String) -> String {
        "\(deviceID)|\(rootName)|\(path)"
    }

    private func loadIfNeeded() {
        guard !loaded else { return }
        loaded = true
        guard let data = try? Data(contentsOf: fileURL),
              let snapshot = try? JSONDecoder().decode(Snapshot.self, from: data),
              snapshot.version == 1 else {
            return
        }
        entries = snapshot.entries
        catalogLog.info("TREE-CATALOG-LOAD entries=\(self.entries.count)")
    }

    /// 返回「同一设备、同一根目录、同一相对路径且大小一致」的候选索引与摘要。
    /// 只返回文件仍然存在且元信息未变化的条目，避免把过期索引交给发送端。
    func candidates(
        deviceID: String,
        rootName: String,
        manifest: TreeManifest,
        fromIndex: Int
    ) -> [TreeDupEntry] {
        guard !deviceID.isEmpty else { return [] }
        loadIfNeeded()
        lock.lock()
        let snapshot = entries
        lock.unlock()

        var result: [TreeDupEntry] = []
        result.reserveCapacity(manifest.entries.count)
        for (index, entry) in manifest.entries.enumerated() where index >= fromIndex {
            guard !entry.isDirectory, entry.size > 0 else { continue }
            let lookup = key(deviceID: deviceID, rootName: rootName, path: entry.path)
            guard let known = snapshot[lookup], known.size == entry.size else { continue }
            guard fileStillMatches(known) else { continue }
            result.append(TreeDupEntry(index: index, sha256: known.sha256))
        }
        return result
    }

    /// 把索引里的文件物化到暂存目录。返回 false 表示无法复用，发送端需要补发该条目。
    func materialize(
        deviceID: String,
        rootName: String,
        manifestEntry: TreeEntry,
        index: Int,
        stagingRoot: URL
    ) -> Bool {
        guard !deviceID.isEmpty, !manifestEntry.isDirectory, manifestEntry.size > 0 else { return false }
        loadIfNeeded()
        lock.lock()
        let known = entries[key(deviceID: deviceID, rootName: rootName, path: manifestEntry.path)]
        lock.unlock()
        guard let known, known.size == manifestEntry.size, fileStillMatches(known) else { return false }

        let source = URL(fileURLWithPath: known.path)
        let destination = stagingRoot.appendingPathComponent(manifestEntry.path)
        do {
            try FileManager.default.createDirectory(
                at: destination.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            if FileManager.default.fileExists(atPath: destination.path) {
                try? FileManager.default.removeItem(at: destination)
            }
            try Self.cloneItem(from: source, to: destination)
            catalogLog.info("TREE-DUP-MATERIALIZE index=\(index) bytes=\(known.size)")
            return true
        } catch {
            catalogLog.warning("TREE-DUP-MATERIALIZE-FAIL index=\(index) error=\(error.localizedDescription, privacy: .public)")
            return false
        }
    }

    /// 发布成功后登记本次交付内容，供下一次同一文件夹去重。
    func record(
        deviceID: String,
        rootName: String,
        manifest: TreeManifest,
        hashes: [String: String],
        destination: URL
    ) {
        guard !deviceID.isEmpty, !hashes.isEmpty else { return }
        loadIfNeeded()
        var recorded = 0
        lock.lock()
        for entry in manifest.entries where !entry.isDirectory {
            guard let digest = hashes[entry.path], digest.count == 64 else { continue }
            let url = destination.appendingPathComponent(entry.path)
            guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
                  let size = (attributes[.size] as? NSNumber)?.int64Value,
                  size == entry.size else { continue }
            let mtime = (attributes[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
            entries[key(deviceID: deviceID, rootName: rootName, path: entry.path)] = Entry(
                size: entry.size,
                sha256: digest,
                path: url.path,
                mtime: mtime
            )
            recorded += 1
        }
        if entries.count > maximumEntries {
            pruneLocked()
        }
        dirty = true
        lock.unlock()
        catalogLog.info("TREE-CATALOG-RECORD root=\(rootName, privacy: .public) entries=\(recorded) total=\(self.entries.count)")
        saveIfNeeded()
    }

    func saveIfNeeded() {
        lock.lock()
        guard dirty else {
            lock.unlock()
            return
        }
        dirty = false
        let snapshot = Snapshot(version: 1, entries: entries)
        lock.unlock()
        guard let data = try? JSONEncoder().encode(snapshot) else { return }
        do {
            try data.write(to: fileURL, options: .atomic)
        } catch {
            catalogLog.warning("TREE-CATALOG-SAVE-FAIL \(error.localizedDescription, privacy: .public)")
        }
    }

    private func pruneLocked() {
        var removed = 0
        for (key, entry) in entries where !fileStillMatches(entry) {
            entries.removeValue(forKey: key)
            removed += 1
            if removed > 20_000 { break }
        }
        if entries.count > maximumEntries {
            // 仍然超出上限时退化为按字典序裁剪，保证内存与落盘体积有界。
            let overflow = entries.count - maximumEntries
            for key in entries.keys.prefix(overflow) {
                entries.removeValue(forKey: key)
            }
        }
    }

    private func fileStillMatches(_ entry: Entry) -> Bool {
        let url = URL(fileURLWithPath: entry.path)
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              let size = (attributes[.size] as? NSNumber)?.int64Value,
              size == entry.size else { return false }
        let mtime = (attributes[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        // 允许 1 秒以内的文件系统时间精度误差。
        return abs(mtime - entry.mtime) < 1.0
    }

    /// APFS 克隆优先：同一卷内复制 40 GB 目录接近瞬时且不额外占空间；
    /// 跨卷或不支持克隆时退回 copyfile 的 clone 模式，最后才整文件复制。
    private static func cloneItem(from source: URL, to destination: URL) throws {
        if clonefile(source.path, destination.path, 0) == 0 {
            return
        }
        let state = copyfile_state_alloc()
        defer { copyfile_state_free(state) }
        let flags = copyfile_flags_t(COPYFILE_ALL | COPYFILE_CLONE_FORCE)
        if copyfile(source.path, destination.path, state, flags) == 0 {
            return
        }
        try FileManager.default.copyItem(at: source, to: destination)
    }
}
