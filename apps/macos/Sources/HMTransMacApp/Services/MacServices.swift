import AppKit
import Darwin
import Foundation
import Network
import HMTransCore

enum TrustedDevicesStore {
    static func contains(_ deviceId: String?) -> Bool {
        PairingConfigurationStore.contains(deviceId)
    }

    static func insert(
        _ deviceId: String?, fingerprint: String?, sharedSecret: String? = nil,
        securityVersion: Int = hmTransSecurityVersion
    ) {
        PairingConfigurationStore.insert(
            deviceId,
            fingerprint: fingerprint,
            sharedSecret: sharedSecret,
            securityVersion: securityVersion
        )
    }

    static func sharedSecret(for deviceId: String?) -> String? {
        PairingConfigurationStore.sharedSecret(for: deviceId)
    }

    static func matches(_ deviceId: String?, fingerprint: String?) -> Bool {
        PairingConfigurationStore.matches(deviceId, fingerprint: fingerprint)
    }

    static func remove(_ deviceId: String?) {
        PairingConfigurationStore.remove(deviceId)
    }
}

/// 把 1 MB 网络分块产生的高频进度事件收敛到每任务约 10 Hz；首帧和完成帧始终上报。
final class TransferProgressThrottle: @unchecked Sendable {
    private let lock = NSLock()
    private var lastUpdates: [String: TimeInterval] = [:]
    private let interval: TimeInterval

    init(interval: TimeInterval = 0.1) {
        self.interval = interval
    }

    func shouldPublish(id: String, current: Int64, total: Int64) -> Bool {
        let now = ProcessInfo.processInfo.systemUptime
        lock.lock()
        defer { lock.unlock() }
        if current == 0 || current >= total {
            lastUpdates.removeValue(forKey: id)
            return true
        }
        if let last = lastUpdates[id], now - last < interval { return false }
        lastUpdates[id] = now
        return true
    }
}

/// 文件元数据签名允许短时间时钟偏差，但同一个认证 ID 只能使用一次，阻止局域网抓包后重放接收提示。
private final class FileMetadataReplayGuard: @unchecked Sendable {
    private let lock = NSLock()
    private var seen: [String: TimeInterval] = [:]
    private let retention: TimeInterval = 5 * 60
    private let maximumEntries = 2_048

    func accept(_ meta: FileMeta) -> Bool {
        guard let id = meta.authenticationId, !id.isEmpty, id.count <= 128, id.utf8.count <= 256 else { return false }
        let now = Date().timeIntervalSince1970
        return lock.withLock {
            seen = seen.filter { now - $0.value <= retention }
            guard seen[id] == nil else { return false }
            if seen.count >= maximumEntries, let oldest = seen.min(by: { $0.value < $1.value })?.key {
                seen.removeValue(forKey: oldest)
            }
            seen[id] = now
            return true
        }
    }
}

private let fileMetadataReplayGuard = FileMetadataReplayGuard()

/// 接收端对文件元数据的防御性校验。返回明确原因码，便于发送端显示准确提示；
/// 校验失败一律按拒绝处理，调用方不会看到「无原因」。
func confirmIncomingFile(_ meta: FileMeta) -> ReceiveAuthorization {
    guard let authId = meta.authenticationId, !authId.isEmpty, authId.count <= 128, authId.utf8.count <= 256 else {
        return .reject(reason: "invalid_metadata")
    }
    guard !meta.fileName.isEmpty, meta.fileName.count <= 255, meta.fileName.utf8.count <= 1024 else {
        return .reject(reason: "invalid_file_name")
    }
    let last = (meta.fileName as NSString).lastPathComponent
    guard last == meta.fileName, !last.contains(".."), !last.contains("/") else {
        return .reject(reason: "invalid_file_name")
    }
    // 目录树载荷的 fileSize 是树内文件总字节数，普通文件另有单文件上限；
    // 两者与核心层保持一致，不再用旧版 50 GiB 一刀切。
    let isTreePayload = meta.payloadKind == "tree"
    let sizeLimit: Int64 = isTreePayload ? maxTreeTotalBytes : hmTransMaxSingleFileBytes
    guard meta.fileSize >= 0, meta.fileSize <= sizeLimit else {
        return .reject(reason: "file_too_large:limit=\(sizeLimit),size=\(meta.fileSize)")
    }
    guard meta.sha256.count == 64 else { return .reject(reason: "invalid_metadata") }
    guard meta.chunkSize > 0, meta.chunkSize <= 16 * 1024 * 1024 else {
        return .reject(reason: "invalid_metadata")
    }
    let expectedChunks = meta.fileSize == 0
        ? 0
        : Int((meta.fileSize + Int64(meta.chunkSize) - 1) / Int64(meta.chunkSize))
    guard meta.totalChunks >= 0, meta.totalChunks <= 10_000_000,
          meta.totalChunks == expectedChunks else {
        return .reject(reason: "invalid_metadata")
    }
    guard let senderId = meta.senderDeviceId, !senderId.isEmpty, senderId.count <= 128 else {
        return .reject(reason: "invalid_metadata")
    }
    guard let fp = meta.senderFingerprint, !fp.isEmpty, fp.count <= 128 else {
        return .reject(reason: "invalid_metadata")
    }
    guard TrustedDevicesStore.matches(senderId, fingerprint: fp),
          let sharedSecret = TrustedDevicesStore.sharedSecret(for: senderId)
    else { return .reject(reason: "sender_not_trusted") }
    guard verifyFileMetaAuthentication(meta, sharedSecret: sharedSecret),
          fileMetadataReplayGuard.accept(meta) else {
        return .reject(reason: "authentication_failed")
    }
    return .accept
}

enum IncomingFileDecision: Sendable, Equatable {
    case accept
    case reject
    case timedOut
}

@MainActor
func promptForIncomingFile(_ meta: FileMeta, timeout: TimeInterval = 600) -> IncomingFileDecision {
    let alert = NSAlert()
    alert.messageText = "接收来自 \(meta.senderName ?? meta.senderPlatform ?? "已配对设备") 的文件？"
    alert.informativeText = "\(meta.fileName)\n大小：\(ByteCountFormatter.string(fromByteCount: meta.fileSize, countStyle: .file))\n\n等待超时或关闭窗口都会按拒绝处理。"
    alert.addButton(withTitle: "接收")
    alert.addButton(withTitle: "拒绝")
    let response = runAlertWithTimeout(alert, timeout: timeout)
    if response == .abort { return .timedOut }
    return response == .alertFirstButtonReturn ? .accept : .reject
}

enum PairingConfirmationDecision: Sendable, Equatable {
    case approve
    case deny
    case timedOut
}

/// 接收方必须显式确认后才能进入配对握手；关闭、拒绝或等待超时都不会建立信任。
@MainActor
func promptForPairingConfirmation(
    _ request: PairingRequest,
    timeout: TimeInterval
) -> PairingConfirmationDecision {
    let name = request.requesterName.trimmingCharacters(in: .whitespacesAndNewlines)
    let platform = request.requesterPlatform.trimmingCharacters(in: .whitespacesAndNewlines)
    let fingerprint = request.requesterFingerprint
    let shortFingerprint = fingerprint.count > 12 ? String(fingerprint.prefix(12)) : fingerprint
    let alert = NSAlert()
    alert.messageText = "允许 \(name.isEmpty ? "未知设备" : name) 与此 Mac 配对？"
    alert.informativeText = [
        "设备：\(name.isEmpty ? "未知设备" : name)",
        "平台：\(platform.isEmpty ? "未知" : platform)",
        "指纹：\(shortFingerprint)…",
        "",
        "只有在您主动在对方设备上发起配对时才允许；拒绝或超时不会保存任何信任关系。"
    ].joined(separator: "\n")
    alert.addButton(withTitle: "允许配对")
    alert.addButton(withTitle: "拒绝")
    let response = runAlertWithTimeout(alert, timeout: timeout)
    if response == .abort { return .timedOut }
    return response == .alertFirstButtonReturn ? .approve : .deny
}

/// 弹窗本身也带超时：配对码窗口到期后自动关闭，不能让一个已失效的批准请求一直挂着。
private final class ModalAnswerState: @unchecked Sendable {
    private let lock = NSLock()
    private var answered = false
    func markAnswered() { lock.withLock { answered = true } }
    var isAnswered: Bool { lock.withLock { answered } }
}

@MainActor
private func runAlertWithTimeout(
    _ alert: NSAlert,
    timeout: TimeInterval
) -> NSApplication.ModalResponse {
    guard timeout > 0 else { return .abort }
    let state = ModalAnswerState()
    let timer = Timer(timeInterval: timeout, repeats: false) { _ in
        guard !state.isAnswered else { return }
        Task { @MainActor in
            NSApp.abortModal()
        }
    }
    RunLoop.main.add(timer, forMode: .modalPanel)
    let response = alert.runModal()
    state.markAnswered()
    timer.invalidate()
    return response
}

@MainActor
func promptForPairingCode(device: DeviceInfo) -> String? {
    let alert = NSAlert()
    alert.messageText = "输入 \(device.deviceName) 的配对码"
    alert.informativeText = "请在对方设备上查看当前六位配对码。校验成功后双方才会保存信任关系。"
    let input = NSTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 28))
    input.placeholderString = "六位配对码"
    alert.accessoryView = input
    alert.addButton(withTitle: "配对并连接")
    alert.addButton(withTitle: "取消")
    guard alert.runModal() == .alertFirstButtonReturn else { return nil }
    let code = input.stringValue.filter(\.isNumber)
    guard code.count == 6 else {
        let error = NSAlert()
        error.messageText = "配对码格式错误"
        error.informativeText = "请输入对方设备显示的六位数字。"
        error.runModal()
        return nil
    }
    return code
}

@MainActor
func confirmForgetDevice(named deviceName: String) -> Bool {
    let alert = NSAlert()
    alert.messageText = "移除 \(deviceName)？"
    alert.informativeText = "将删除双方保存的配对关系；下次连接需要重新输入六位配对码。传输历史不会被删除。"
    alert.addButton(withTitle: "移除设备")
    alert.addButton(withTitle: "取消")
    alert.alertStyle = .warning
    return alert.runModal() == .alertFirstButtonReturn
}

/// 在不形成 `DispatchQueue.main.sync` 循环的情况下，将 Core 的同步接收回调桥接到 AppKit。
/// 接收器停止时不会等待此工作队列，界面未在 `timeout` 内响应时按拒绝处理。
func evaluateOnMain<T: Sendable>(
    timeout: TimeInterval,
    fallback: T,
    operation: @escaping @MainActor @Sendable () -> T
) -> T {
    if Thread.isMainThread {
        return MainActor.assumeIsolated { operation() }
    }
    let semaphore = DispatchSemaphore(value: 0)
    let result = MainThreadResultBox<T>()
    DispatchQueue.main.async {
        guard result.beginIfActive() else { return }
        result.store(operation())
        semaphore.signal()
    }
    guard semaphore.wait(timeout: .now() + timeout) == .success else {
        result.cancel()
        return fallback
    }
    return result.value ?? fallback
}

private final class MainThreadResultBox<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var storedValue: T?
    private var active = true

    var value: T? { lock.withLock { storedValue } }
    func beginIfActive() -> Bool {
        lock.withLock {
            guard active else { return false }
            active = false
            return true
        }
    }
    func cancel() { lock.withLock { active = false } }
    func store(_ value: T) { lock.withLock { storedValue = value } }
}

func fallbackScanCandidates(savedHost: String) -> [String] {
    let trimmed = savedHost.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty, !isLocalIPv4Address(trimmed) else { return [] }
    return [trimmed]
}

func localIPv4Addresses() -> [String] {
    var interfaces: UnsafeMutablePointer<ifaddrs>?
    guard getifaddrs(&interfaces) == 0, let first = interfaces else { return [] }
    defer { freeifaddrs(interfaces) }

    var addresses: [String] = []
    var pointer: UnsafeMutablePointer<ifaddrs>? = first
    while let current = pointer {
        defer { pointer = current.pointee.ifa_next }
        let flags = Int32(current.pointee.ifa_flags)
        guard flags & IFF_UP != 0, flags & IFF_LOOPBACK == 0 else { continue }
        guard current.pointee.ifa_addr.pointee.sa_family == UInt8(AF_INET) else { continue }

        let name = String(cString: current.pointee.ifa_name)
        guard name.hasPrefix("en") else { continue }

        let address = current.pointee.ifa_addr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) {
            ipv4String(from: $0.pointee)
        }
        addresses.append(address)
    }
    return addresses
}

func tcpPortIsOpen(host: String, port: UInt16, timeout: TimeInterval) -> Bool {
    guard let nwPort = NWEndpoint.Port(rawValue: port) else { return false }
    let probeStartedAt = Date()
    logFlow("PORT-PROBE-START", "host=\(host)|port=\(port)|timeout=\(timeout)")
    let connection = NWConnection(host: NWEndpoint.Host(host), port: nwPort, using: .tcp)
    let queue = DispatchQueue(label: "HMTrans.PortProbe", qos: .utility)
    let semaphore = DispatchSemaphore(value: 0)
    let box = ProbeBox()

    connection.stateUpdateHandler = { state in
        switch state {
        case .ready:
            logFlow("PORT-PROBE-STATE", "host=\(host)|state=ready|elapsed=\(Date().timeIntervalSince(probeStartedAt))")
            box.markReady()
            semaphore.signal()
        case .failed(let error):
            logFlow("PORT-PROBE-STATE", "host=\(host)|state=failed|error=\(error.localizedDescription)|elapsed=\(Date().timeIntervalSince(probeStartedAt))")
            semaphore.signal()
        case .cancelled:
            logFlow("PORT-PROBE-STATE", "host=\(host)|state=cancelled|elapsed=\(Date().timeIntervalSince(probeStartedAt))")
            semaphore.signal()
        case .waiting(let error):
            logFlow("PORT-PROBE-STATE", "host=\(host)|state=waiting|error=\(error.localizedDescription)|elapsed=\(Date().timeIntervalSince(probeStartedAt))")
        default:
            logFlow("PORT-PROBE-STATE", "host=\(host)|state=other|elapsed=\(Date().timeIntervalSince(probeStartedAt))")
        }
    }
    connection.start(queue: queue)
    let result = semaphore.wait(timeout: .now() + timeout)
    connection.cancel()
    let ready = result == .success && box.isReady
    logFlow("PORT-PROBE-RESULT", "host=\(host)|ready=\(ready)|elapsed=\(Date().timeIntervalSince(probeStartedAt))")
    return ready
}

/// 在 Network.framework 回调队列与调用线程之间保护探测结果。
/// 信号量只负责时序协调，不是 Swift 内存隔离原语，因此结果值仍由锁保护。
private final class ProbeBox: @unchecked Sendable {
    private let lock = NSLock()
    private var ready = false

    var isReady: Bool {
        lock.withLock { ready }
    }

    func markReady() {
        lock.withLock { ready = true }
    }
}

func ipv4String(from address: sockaddr_in) -> String {
    var addr = address.sin_addr
    var buffer = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
    inet_ntop(AF_INET, &addr, &buffer, socklen_t(INET_ADDRSTRLEN))
    let bytes = buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }
    return String(decoding: bytes, as: UTF8.self)
}

func fileTypeLabel(_ fileName: String) -> String {
    let ext = URL(fileURLWithPath: fileName).pathExtension.trimmingCharacters(in: .whitespacesAndNewlines)
    return ext.isEmpty ? "文件" : ext.uppercased()
}

/// 文件类型分类，与鸿蒙端 fileKindOf 的判定规则保持一致。
enum FileKind: String {
    case folder, image, video, audio, archive, android, apple, document, code, font, other
}

private let imageExtensions: Set<String> = [
    "jpg", "jpeg", "png", "gif", "heic", "heif", "webp", "bmp", "tiff", "tif", "svg", "ico", "avif", "raw", "dng",
]
private let videoExtensions: Set<String> = [
    "mp4", "mov", "m4v", "mkv", "avi", "wmv", "flv", "webm", "mpeg", "mpg", "3gp", "ts", "mts", "m2ts", "rmvb",
]
private let audioExtensions: Set<String> = [
    "mp3", "m4a", "aac", "wav", "flac", "ogg", "opus", "wma", "aiff", "aif", "mid", "midi", "ape",
]
private let archiveExtensions: Set<String> = [
    "zip", "rar", "7z", "tar", "gz", "tgz", "bz2", "xz", "zst", "iso", "deb", "rpm",
]
private let androidExtensions: Set<String> = ["apk", "xapk", "apks", "aab"]
private let appleExtensions: Set<String> = ["dmg", "pkg", "ipa", "ipsw"]
private let documentExtensions: Set<String> = [
    "pdf", "doc", "docx", "xls", "xlsx", "ppt", "pptx", "txt", "rtf", "md", "markdown", "csv", "pages", "numbers",
    "key", "odt", "ods", "odp", "epub", "mobi",
]
private let codeExtensions: Set<String> = [
    "swift", "ts", "tsx", "js", "jsx", "ets", "java", "kt", "py", "go", "rs", "c", "h", "cpp", "hpp", "m", "mm",
    "rb", "php", "sh", "bash", "zsh", "json", "yaml", "yml", "toml", "xml", "html", "css", "scss", "sql", "vue",
]
private let fontExtensions: Set<String> = ["ttf", "otf", "ttc", "woff", "woff2"]

/// 判定文件类型。文件夹由 fileType 决定，因为目录树与 zip 归档的显示名不带扩展名。
func fileKind(of fileName: String, fileType: String = "") -> FileKind {
    if fileType == "文件夹" { return .folder }
    let ext = URL(fileURLWithPath: fileName).pathExtension.lowercased()
    guard !ext.isEmpty else { return .other }
    // 安装包优先于压缩包判定：apk 与 dmg 既是包体也是归档。
    if androidExtensions.contains(ext) { return .android }
    if appleExtensions.contains(ext) { return .apple }
    if imageExtensions.contains(ext) { return .image }
    if videoExtensions.contains(ext) { return .video }
    if audioExtensions.contains(ext) { return .audio }
    if archiveExtensions.contains(ext) { return .archive }
    if documentExtensions.contains(ext) { return .document }
    if codeExtensions.contains(ext) { return .code }
    if fontExtensions.contains(ext) { return .font }
    return .other
}

/// 类型对应的 SVG 资源名。图标来自 Tabler Icons（MIT），与鸿蒙端共用同一份文件，
/// 保证两端视觉完全一致。
func fileKindAssetName(_ kind: FileKind) -> String {
    switch kind {
    case .folder: return "icon_kind_folder"
    case .image: return "icon_kind_image"
    case .video: return "icon_kind_video"
    case .audio: return "icon_kind_audio"
    case .archive: return "icon_kind_archive"
    case .android: return "icon_kind_android"
    case .apple: return "icon_kind_apple"
    case .document: return "icon_kind_document"
    case .code: return "icon_kind_code"
    case .font: return "icon_kind_font"
    case .other: return "icon_kind_file"
    }
}

/// 从应用资源包加载类型图标。SVG 由 NSImage 直接渲染，无需预编译为位图。
func fileKindImage(_ kind: FileKind) -> NSImage? {
    let name = fileKindAssetName(kind)
    guard let url = Bundle.module.url(forResource: name, withExtension: "svg"),
          let data = try? Data(contentsOf: url) else {
        return nil
    }
    return NSImage(data: data)
}

/// 类型的中文说明，用于无障碍朗读。
func fileKindName(_ kind: FileKind) -> String {
    switch kind {
    case .folder: return "文件夹"
    case .image: return "图片"
    case .video: return "视频"
    case .audio: return "音频"
    case .archive: return "压缩包"
    case .android: return "安卓应用"
    case .apple: return "苹果镜像"
    case .document: return "文档"
    case .code: return "代码"
    case .font: return "字体"
    case .other: return "文件"
    }
}

func isLocalIPv4Address(_ host: String) -> Bool {
    let value = host.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !value.isEmpty else { return false }
    if value == "localhost" || value == "127.0.0.1" || value == "0.0.0.0" {
        return true
    }
    return Set(localIPv4Addresses()).contains(value)
}
