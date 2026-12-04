import Foundation
import Network
import Testing
@testable import HMTransMacApp

private final class NetworkStatusBox: @unchecked Sendable {
    private let lock = NSLock()
    private var value: NWPath.Status

    init(_ value: NWPath.Status) {
        self.value = value
    }

    func load() -> NWPath.Status {
        lock.withLock { value }
    }

    func store(_ value: NWPath.Status) {
        lock.withLock { self.value = value }
    }
}

private final class NetworkEventBox: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [MacNetworkChangeEvent] = []

    func append(_ value: MacNetworkChangeEvent) {
        lock.withLock { values.append(value) }
    }

    func load() -> [MacNetworkChangeEvent] {
        lock.withLock { values }
    }
}

private typealias ScheduledNetworkAction = @Sendable () -> Void

private final class ManualNetworkScheduler: @unchecked Sendable {
    private let lock = NSLock()
    private var jobs: [(deadline: DispatchTime, action: ScheduledNetworkAction)] = []

    func schedule(deadline: DispatchTime, action: @escaping ScheduledNetworkAction) {
        lock.withLock { jobs.append((deadline, action)) }
    }

    func runAll() {
        while true {
            let next = lock.withLock { () -> ScheduledNetworkAction? in
                guard !jobs.isEmpty else { return nil }
                jobs.sort { $0.deadline < $1.deadline }
                return jobs.removeFirst().action
            }
            guard let next else { return }
            next()
        }
    }
}

@Test("网络恢复后即使缺少第二个路径回调也会解锁服务")
func networkMonitorUnlocksAfterDisplayLinkTransient() {
    let currentStatus = NetworkStatusBox(.satisfied)
    let scheduler = ManualNetworkScheduler()
    let events = NetworkEventBox()
    let monitor = MacNetworkChangeMonitor(
        pathStatusProvider: { currentStatus.load() },
        readyScheduler: scheduler.schedule,
        startSystemMonitors: false
    )
    monitor.start { events.append($0) }
    defer { monitor.stop() }

    monitor.pathStatusDidChange(.satisfied)
    monitor.pathStatusDidChange(.unsatisfied)
    monitor.systemConfigurationDidChange()
    currentStatus.store(.satisfied)
    scheduler.runAll()

    #expect(events.load().count == 2)
    #expect(events.load().first == .transitioning)
    #expect(events.load().last == .ready)

    monitor.pathStatusDidChange(.unsatisfied)
    #expect(events.load().count == 3)
    #expect(events.load().last == .transitioning)
}

@Test("网络持续不可用时不发送就绪，后续系统配置变化仍可恢复")
func networkMonitorWaitsWhilePathRemainsUnsatisfied() {
    let currentStatus = NetworkStatusBox(.satisfied)
    let scheduler = ManualNetworkScheduler()
    let events = NetworkEventBox()
    let monitor = MacNetworkChangeMonitor(
        pathStatusProvider: { currentStatus.load() },
        readyScheduler: scheduler.schedule,
        startSystemMonitors: false
    )
    monitor.start { events.append($0) }
    defer { monitor.stop() }

    monitor.pathStatusDidChange(.satisfied)
    monitor.pathStatusDidChange(.unsatisfied)
    currentStatus.store(.unsatisfied)
    monitor.systemConfigurationDidChange()
    scheduler.runAll()

    #expect(events.load() == [.transitioning])

    currentStatus.store(.satisfied)
    monitor.systemConfigurationDidChange()
    scheduler.runAll()

    #expect(events.load() == [.transitioning, .ready])
}
