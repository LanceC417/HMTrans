import Darwin
import Foundation

/// 原子发布已经校验的载荷；文件夹归档在所有路径通过校验并完成解压前始终留在私有目录。
func publishReceivedPayload(
    meta: FileMeta,
    payloadURL: URL,
    defaultDestination: URL,
    outputDirectory: URL,
    stagingRoot: URL
) throws -> URL {
    guard meta.sourceKind == "folder", meta.payloadKind == "zip" else {
        let destination = FileManager.default.fileExists(atPath: defaultDestination.path)
            ? uniqueDestinationURL(directory: outputDirectory, fileName: meta.fileName)
            : defaultDestination
        do {
            try atomicPublish(source: payloadURL, destination: destination)
        } catch {
            try? FileManager.default.removeItem(at: payloadURL)
            throw error
        }
        return destination
    }

    let archive = try ZipArchiveInspector.inspect(payloadURL)
    let fileSystem = try FileManager.default.attributesOfFileSystem(forPath: stagingRoot.path)
    let available = (fileSystem[.systemFreeSize] as? NSNumber)?.int64Value ?? 0
    let safetyMargin: Int64 = 64 * 1_024 * 1_024
    guard available >= archive.expandedSize + safetyMargin else {
        try? FileManager.default.removeItem(at: payloadURL)
        throw HMTransError.system("文件夹解压空间不足")
    }
    let rawSource = meta.sourceName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    let sanitizedSource: String
    if rawSource.isEmpty {
        sanitizedSource = "接收的文件夹"
    } else {
        guard !rawSource.contains("\u{0000}"), rawSource.utf8.count <= 255 else {
            try? FileManager.default.removeItem(at: payloadURL)
            throw HMTransError.protocolError("文件夹来源名非法")
        }
        guard !rawSource.contains("/"), !rawSource.contains("\\") else {
            try? FileManager.default.removeItem(at: payloadURL)
            throw HMTransError.protocolError("文件夹来源名非法")
        }
        guard rawSource != ".", rawSource != ".." else {
            try? FileManager.default.removeItem(at: payloadURL)
            throw HMTransError.protocolError("文件夹来源名非法")
        }
        for scalar in rawSource.unicodeScalars {
            if scalar.value < 0x20 || scalar.value == 0x7F {
                try? FileManager.default.removeItem(at: payloadURL)
                throw HMTransError.protocolError("文件夹来源名非法")
            }
        }
        sanitizedSource = rawSource
    }
    let unpackRoot = stagingRoot.appendingPathComponent("\(meta.transferId)-unpack", isDirectory: true)
    try? FileManager.default.removeItem(at: unpackRoot)
    try FileManager.default.createDirectory(at: unpackRoot, withIntermediateDirectories: true)
    do {
        try runPublishingProcess(
            executable: "/usr/bin/ditto",
            arguments: ["-x", "-k", payloadURL.path, unpackRoot.path]
        )
        let visibleChildren = try FileManager.default.contentsOfDirectory(
            at: unpackRoot,
            includingPropertiesForKeys: [.isDirectoryKey]
        ).filter { $0.lastPathComponent != "__MACOSX" }
        let destination = uniqueDestinationURL(
            directory: outputDirectory,
            fileName: sanitizedSource
        )
        // 解压后最终落点可能与暂存区不在同一个卷；目标卷还需要一次完整拷贝的空间。
        if !sameVolume(stagingRoot, outputDirectory) {
            let destinationFileSystem = try FileManager.default.attributesOfFileSystem(forPath: outputDirectory.path)
            let destinationAvailable = (destinationFileSystem[.systemFreeSize] as? NSNumber)?.int64Value ?? 0
            guard destinationAvailable >= archive.expandedSize + safetyMargin else {
                throw HMTransError.system("接收目录所在磁盘空间不足")
            }
        }
        if visibleChildren.count == 1,
           (try? visibleChildren[0].resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true {
            try atomicPublish(source: visibleChildren[0], destination: destination)
            try? FileManager.default.removeItem(at: unpackRoot)
        } else {
            try atomicPublish(source: unpackRoot, destination: destination)
        }
        try? FileManager.default.removeItem(at: payloadURL)
        return destination
    } catch {
        try? FileManager.default.removeItem(at: unpackRoot)
        try? FileManager.default.removeItem(at: payloadURL)
        throw error
    }
}

/// 先尝试同卷 rename（原子）；跨卷时复制到目标目录内的隐藏临时名，fsync 后
/// 再 rename 到最终名。任何时刻最终文件名要么不存在，要么就是完整内容。
func atomicPublish(source: URL, destination: URL) throws {
    let parent = destination.deletingLastPathComponent()
    try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
    do {
        try FileManager.default.moveItem(at: source, to: destination)
        try? fsyncDirectory(parent)
        return
    } catch let moveError {
        let temporary = parent.appendingPathComponent(
            ".\(destination.lastPathComponent).hmtrans-tmp-\(UUID().uuidString)"
        )
        try? FileManager.default.removeItem(at: temporary)
        do {
            try FileManager.default.copyItem(at: source, to: temporary)
            try fsyncTree(temporary)
            guard !FileManager.default.fileExists(atPath: destination.path) else {
                throw HMTransError.system("目标文件已存在：\(destination.lastPathComponent)")
            }
            try FileManager.default.moveItem(at: temporary, to: destination)
            try? fsyncDirectory(parent)
            try? FileManager.default.removeItem(at: source)
        } catch {
            try? FileManager.default.removeItem(at: temporary)
            throw moveError
        }
    }
}

private func sameVolume(_ lhs: URL, _ rhs: URL) -> Bool {
    let keys: Set<URLResourceKey> = [.volumeIdentifierKey]
    guard let left = try? lhs.resourceValues(forKeys: keys).volumeIdentifier,
          let right = try? rhs.resourceValues(forKeys: keys).volumeIdentifier else {
        return false
    }
    return String(describing: left) == String(describing: right)
}

private func fsyncTree(_ url: URL) throws {
    var isDirectory: ObjCBool = false
    guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) else { return }
    if isDirectory.boolValue {
        for child in try FileManager.default.contentsOfDirectory(
            at: url, includingPropertiesForKeys: nil
        ) {
            try fsyncTree(child)
        }
        try fsyncDirectory(url)
    } else {
        let handle = try FileHandle(forReadingFrom: url)
        try handle.synchronize()
        try? handle.close()
    }
}

private func fsyncDirectory(_ url: URL) throws {
    let descriptor = open(url.path, O_RDONLY)
    guard descriptor >= 0 else { return }
    defer { close(descriptor) }
    _ = fsync(descriptor)
}

func uniqueDestinationURL(directory: URL, fileName: String) -> URL {
    var raw = fileName
    if raw.contains("\u{0000}") {
        raw = raw.replacingOccurrences(of: "\u{0000}", with: "_")
    }
    raw = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    if raw.isEmpty { raw = "未命名文件" }
    raw = utf8SafePrefix(raw, maxBytes: 255)
    let safeName = URL(fileURLWithPath: raw).lastPathComponent
    let finalName = safeName.isEmpty ? "未命名文件" : safeName
    let base = directory.appendingPathComponent(finalName)
    if !FileManager.default.fileExists(atPath: base.path) { return base }
    let ext = base.pathExtension
    let stem = base.deletingPathExtension().lastPathComponent
    var index = 1
    while true {
        let name = ext.isEmpty ? "\(stem)-\(index)" : "\(stem)-\(index).\(ext)"
        let candidate = directory.appendingPathComponent(name)
        if !FileManager.default.fileExists(atPath: candidate.path) { return candidate }
        index += 1
        if index > 10000 {
            return directory.appendingPathComponent("\(stem)-\(UUID().uuidString).\(ext)")
        }
    }
}

/// 按 UTF-8 字节上限截断，保证不切断多字节字符。
func utf8SafePrefix(_ value: String, maxBytes: Int) -> String {
    guard value.utf8.count > maxBytes else { return value }
    var result = ""
    for character in value {
        let candidate = result + String(character)
        if candidate.utf8.count > maxBytes { break }
        result = candidate
    }
    return result.isEmpty ? "未命名文件" : result
}

private func runPublishingProcess(executable: String, arguments: [String]) throws {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: executable)
    process.arguments = arguments
    process.standardOutput = Pipe()
    process.standardError = Pipe()
    try process.run()
    process.waitUntilExit()
    guard process.terminationStatus == 0 else {
        throw HMTransError.system("文件夹解压失败")
    }
}
