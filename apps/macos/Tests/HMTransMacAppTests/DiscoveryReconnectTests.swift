import Foundation
import HMTransCore
import Testing
@testable import HMTransMacApp

private final class FakeDiscovery: DeviceDiscovering, @unchecked Sendable {
    private let lock = NSLock()
    private var callback: (@Sendable (DeviceInfo) -> Void)?
    private var startCount = 0
    private var stopCount = 0
    private var probedAddresses: [String] = []

    func start(onDevice: @escaping @Sendable (DeviceInfo) -> Void) throws {
        lock.withLock {
            callback = onDevice
            startCount += 1
        }
    }

    func stop() {
        lock.withLock { stopCount += 1 }
    }

    func probe(address: String) throws {
        lock.withLock { probedAddresses.append(address) }
    }

    @discardableResult
    func emit(_ device: DeviceInfo) -> Bool {
        let callback = lock.withLock { callback }
        guard let callback else { return false }
        callback(device)
        return true
    }

    var starts: Int { lock.withLock { startCount } }
    var stops: Int { lock.withLock { stopCount } }
    var probes: [String] { lock.withLock { probedAddresses } }
}

private final class FakeDiscoveryFactory: @unchecked Sendable {
    private let lock = NSLock()
    private var services: [FakeDiscovery] = []

    func make() -> FakeDiscovery {
        let service = FakeDiscovery()
        lock.withLock { services.append(service) }
        return service
    }

    var created: [FakeDiscovery] { lock.withLock { services } }
}

@MainActor
private func makeViewModel(
    factory: DiscoveryServiceFactory? = nil
) throws -> (model: TransferViewModel, root: URL) {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("HMTransDiscoveryTests-\(UUID())", isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let store = TransferStore(databaseURL: root.appendingPathComponent("test.sqlite3"))
    return (TransferViewModel(store: store, discoveryFactory: factory), root)
}

@MainActor
private func makeTrustedDevice() -> (device: PersistedDevice, fingerprint: String) {
    let id = "discovery-test-\(UUID().uuidString)"
    let fingerprint = String(repeating: "a", count: 64)
    TrustedDevicesStore.insert(id, fingerprint: fingerprint, sharedSecret: String(repeating: "b", count: 64))
    let device = PersistedDevice(
        id: id,
        name: "Test Mac",
        platform: "macOS",
        systemVersion: "26",
        address: "192.0.2.10",
        port: 51888,
        isPaired: true,
        lastSeenAt: Date(),
        addressHistory: ["192.0.2.11"]
    )
    return (device, fingerprint)
}

@MainActor
private func removeTrustedDevice(_ device: PersistedDevice) {
    TrustedDevicesStore.remove(device.id)
}

@MainActor
private func removeTestFiles(_ root: URL) {
    for suffix in ["", "-wal", "-shm"] {
        let url = URL(fileURLWithPath: root.appendingPathComponent("test.sqlite3").path + suffix)
        try? FileManager.default.removeItem(at: url)
    }
    try? FileManager.default.removeItem(at: root)
}

@MainActor
@Test("点击重连会重建缺失的发现服务并立即探测已知地址")
func reconnectRebuildsMissingDiscovery() async throws {
    let factory = FakeDiscoveryFactory()
    let (model, root) = try makeViewModel { _, _, _ in factory.make() }
    defer { removeTestFiles(root) }
    let (device, _) = makeTrustedDevice()
    defer { removeTrustedDevice(device) }
    model.receiverEnabled = false
    model.discoveryEnabled = true
    model.persistedDevices = [device]
    model.discovery = nil

    model.linkWatchIncomingAt[device.id] = Date()
    model.reconnectPersistedDevice(device)
    model.stopDiscovery()

    #expect(factory.created.count == 1)
    #expect(factory.created.first?.starts == 1)
    #expect(factory.created.first?.probes == ["192.0.2.10", "192.0.2.11"])
}

@MainActor
@Test("首次定向探测丢包后会再次探测而不是等待下一次广播")
func reconnectRetriesAfterLostProbe() async throws {
    let factory = FakeDiscoveryFactory()
    let (model, root) = try makeViewModel { _, _, _ in factory.make() }
    defer { removeTestFiles(root) }
    let (device, _) = makeTrustedDevice()
    defer { removeTrustedDevice(device) }
    model.receiverEnabled = false
    model.discoveryEnabled = true
    model.persistedDevices = [device]
    model.discovery = nil

    model.linkWatchIncomingAt[device.id] = Date()
    model.reconnectPersistedDevice(device)
    let discovery = try #require(factory.created.first)
    for _ in 0..<100 where discovery.probes.count < 4 {
        try await Task.sleep(for: .milliseconds(20))
    }
    model.stopDiscovery()

    #expect(discovery.probes.count >= 4)
    #expect(discovery.probes.prefix(4) == ["192.0.2.10", "192.0.2.11", "192.0.2.10", "192.0.2.11"])
}

@MainActor
@Test("停止的发现服务回调不会重新插入离线设备")
func stoppedDiscoveryCannotMergeStaleCallback() async throws {
    let factory = FakeDiscoveryFactory()
    let (model, root) = try makeViewModel { _, _, _ in factory.make() }
    defer { removeTestFiles(root) }
    model.discoveryEnabled = true
    #expect(model.startDiscovery())
    let first = try #require(factory.created.first)
    model.stopDiscovery()
    #expect(model.startDiscovery())
    let stale = DeviceInfo(
        deviceName: "Stale Mac",
        platform: "macOS",
        ip: "192.0.2.20",
        port: 51888,
        deviceId: "stale-\(UUID().uuidString)"
    )

    #expect(first.emit(stale))
    for _ in 0..<50 where model.nearbyDevices.isEmpty {
        try await Task.sleep(for: .milliseconds(10))
    }
    let staleDeviceWasInserted = !model.nearbyDevices.isEmpty
    let staleTimestampWasInserted = model.deviceLastSeenAt[stale.deviceId] != nil
    model.stopDiscovery()

    #expect(!staleDeviceWasInserted)
    #expect(!staleTimestampWasInserted)
    #expect(model.nearbyDevices.isEmpty)
    #expect(model.deviceLastSeenAt[stale.deviceId] == nil)
}

@MainActor
@Test("离线的已配对设备不启动手动重连，也不删除信任")
func offlinePeerDoesNotTriggerReconnect() throws {
    let factory = FakeDiscoveryFactory()
    let (model, root) = try makeViewModel { _, _, _ in factory.make() }
    defer { removeTestFiles(root) }
    let (device, _) = makeTrustedDevice()
    defer { removeTrustedDevice(device) }
    model.receiverEnabled = false
    model.discoveryEnabled = true
    model.persistedDevices = [device]
    #expect(!model.hasVerifiedPeerPresence(device.id))
    model.reconnectPersistedDevice(device)
    #expect(factory.created.isEmpty)
    #expect(model.status.contains("已离线"))
    #expect(TrustedDevicesStore.contains(device.id))
}
