import Foundation
import Network

/// One authenticated stream per peer; the OS reports FIN/RST even when the other app is killed.
public final class LinkWatchClient: @unchecked Sendable {
    private let queue = DispatchQueue(label: "HMTrans.LinkWatchClient", qos: .utility)
    private let connection: NWConnection
    private let requester: String
    private let target: String
    private let secret: String
    private let onState: @Sendable (Bool) -> Void
    private var timer: DispatchSourceTimer?
    private var inbox = Data()
    private var pending: LinkWatchFrame?
    private var waitingSince = DispatchTime.now()
    private var ended = false
    private var ready = false

    public init?(host: String, port: UInt16, requester: String, target: String,
                 secret: String, onState: @escaping @Sendable (Bool) -> Void) {
        guard let endpoint = NWEndpoint.Port(rawValue: port) else { return nil }
        self.connection = NWConnection(host: .init(host), port: endpoint, using: .tcp)
        self.requester = requester
        self.target = target
        self.secret = secret
        self.onState = onState
    }

    public func start() {
        queue.async { [weak self] in
            guard let self, !self.ended, self.timer == nil else { return }
            self.waitingSince = .now()
            let timer = DispatchSource.makeTimerSource(queue: self.queue)
            timer.schedule(deadline: .now() + .seconds(2), repeating: .seconds(2), leeway: .milliseconds(100))
            timer.setEventHandler { [weak self] in self?.tick() }
            self.timer = timer
            timer.resume()
            self.connection.stateUpdateHandler = { [weak self] state in
                guard let self, !self.ended else { return }
                switch state {
                case .ready:
                    self.ready = true
                    self.sendHeartbeat()
                    self.receive()
                case .failed, .cancelled:
                    self.finish(notify: true)
                default: break
                }
            }
            self.connection.start(queue: self.queue)
        }
    }

    public func cancel() {
        queue.async { [self] in finish(notify: false) }
    }

    private func tick() {
        guard !ended else { return }
        if !ready || pending != nil {
            if DispatchTime.now().uptimeNanoseconds - waitingSince.uptimeNanoseconds >= 3_800_000_000 {
                finish(notify: true)
            }
        } else {
            sendHeartbeat()
        }
    }

    private func sendHeartbeat() {
        do {
            let frame = try LinkWatchFrame(type: "link_watch", requesterDeviceId: requester, targetDeviceId: target,
                requestId: UUID().uuidString.lowercased(), issuedAt: Int64(Date().timeIntervalSince1970 * 1_000),
                sharedSecret: secret)
            var data = try JSONEncoder().encode(frame)
            data.append(0x0A)
            pending = frame
            waitingSince = .now()
            connection.send(content: data, completion: .contentProcessed { [weak self] error in
                if error != nil { self?.finish(notify: true) }
            })
        } catch { finish(notify: true) }
    }

    private func receive() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 4096) { [weak self] data, _, complete, error in
            guard let self, !self.ended else { return }
            if let data { self.inbox.append(data) }
            guard self.inbox.count <= 4096 else { self.finish(notify: true); return }
            while let newline = self.inbox.firstIndex(of: 0x0A) {
                let bytes = Data(self.inbox[..<newline])
                self.inbox.removeSubrange(..<self.inbox.index(after: newline))
                guard let ack = try? JSONDecoder().decode(LinkWatchFrame.self, from: bytes),
                      let pending = self.pending, ack.type == "link_watch_ack",
                      ack.requestId == pending.requestId, ack.requesterDeviceId == self.requester,
                      ack.targetDeviceId == self.target, ack.issuedAt == pending.issuedAt,
                      ack.isAuthentic(using: self.secret)
                else { self.finish(notify: true); return }
                self.pending = nil
                self.onState(true)
            }
            if complete || error != nil { self.finish(notify: true) }
            else { self.receive() }
        }
    }

    private func finish(notify: Bool) {
        guard !ended else { return }
        ended = true
        timer?.cancel()
        timer = nil
        connection.stateUpdateHandler = nil
        connection.cancel()
        if notify { onState(false) }
    }
}
