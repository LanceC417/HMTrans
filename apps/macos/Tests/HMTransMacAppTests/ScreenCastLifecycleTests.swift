import Foundation
import HMTransCore
import Testing
@testable import HMTransMacApp

private final class RecordingCastReceiver: ScreenCastReceiving {
    var callbacks: [ScreenCastReceiverService.Callbacks] = []
    var stoppedStreams: [String] = []
    var stoppedAll = 0
    var stoppedService = 0

    func start(port: UInt16, callbacks: ScreenCastReceiverService.Callbacks) throws {
        self.callbacks.append(callbacks)
    }
    func stop() { stoppedService += 1 }
    func stopStream(sessionID: String, reason: String) { stoppedStreams.append(sessionID) }
    func stopAllStreams(reason: String) { stoppedAll += 1 }
}

private func castHello(_ id: String) throws -> ScreenCastHello {
    let values: [String: Any] = [
        "app": "HMTrans", "protocol": screenCastProtocolVersion, "deviceId": "device-\(id)",
        "deviceName": "fixture", "identityFingerprint": "fixture", "sessionId": id,
        "connectionId": "link-\(id)", "codec": "h264-annexb", "width": 1134, "height": 1920, "frameRate": 30,
    ]
    return try JSONDecoder().decode(ScreenCastHello.self, from: JSONSerialization.data(withJSONObject: values))
}

private func drainMainQueue() async {
    await withCheckedContinuation { continuation in
        DispatchQueue.main.async { continuation.resume() }
    }
}

@MainActor
@Test("Screen cast local stop removes one stream immediately while another continues")
func screenCastLocalStopRemovesOneImmediately() async throws {
    let receiver = RecordingCastReceiver()
    let manager = ScreenCastManager(receiver: receiver, presentsWindows: false)
    manager.start(port: 51890)
    let callbacks = try #require(receiver.callbacks.first)
    callbacks.onConnected("a", try castHello("a"))
    callbacks.onConnected("b", try castHello("b"))
    await drainMainQueue()
    #expect(manager.activeSessionCount == 2)

    manager.stopCasting(sessionID: "a")
    manager.stopCasting(sessionID: "a")
    #expect(manager.session(for: "a") == nil)
    #expect(manager.session(for: "b") != nil)
    #expect(receiver.stoppedStreams == ["a"])

    // Disconnect acknowledgement and late video frames must not close the other stream.
    callbacks.onVideoFrame("a", Data([0]), 123, false, false)
    callbacks.onDisconnected("a", "late close")
    await drainMainQueue()
    #expect(manager.activeSessionCount == 1)
    manager.stopAllCasting()
    #expect(manager.activeSessionCount == 0)
    #expect(receiver.stoppedAll == 1)
}

@MainActor
@Test("Screen cast remote stop wins queued stream events with no second stop message")
func screenCastRemoteStopClosesInEventOrder() async throws {
    let receiver = RecordingCastReceiver()
    let manager = ScreenCastManager(receiver: receiver, presentsWindows: false)
    manager.start(port: 51890)
    let callbacks = try #require(receiver.callbacks.first)
    callbacks.onConnected("a", try castHello("a"))
    callbacks.onDisconnected("a", "系统已停止投屏")
    callbacks.onVideoFrame("a", Data([0]), 123, false, false)
    await drainMainQueue()
    #expect(manager.activeSessionCount == 0)
    #expect(manager.state == .listening)
    #expect(manager.detail == "系统已停止投屏")
    #expect(receiver.stoppedStreams.isEmpty)
}

@MainActor
@Test("Screen cast restart rejects queued callbacks from the previous listener")
func screenCastRestartIgnoresOldDisconnectAndFailure() async throws {
    let receiver = RecordingCastReceiver()
    let manager = ScreenCastManager(receiver: receiver, presentsWindows: false)
    manager.start(port: 51890)
    let original = try #require(receiver.callbacks.first)
    original.onConnected("old", try castHello("old"))
    await drainMainQueue()
    manager.restart(port: 51891)
    let replacement = try #require(receiver.callbacks.last)
    replacement.onConnected("new", try castHello("new"))
    original.onConnected("mismatched", try castHello("mismatched"))
    original.onDisconnected("new", "old receiver closing")
    original.onFailure("old receiver error")
    await drainMainQueue()
    #expect(manager.activeSessionCount == 1)
    #expect(manager.session(for: "new") != nil)
    #expect(manager.state == .connecting)
    #expect(manager.listeningPort == 51891)
    manager.stopService()
    replacement.onConnected("stale", try castHello("stale"))
    await drainMainQueue()
    #expect(manager.activeSessionCount == 0)
    #expect(manager.state == .stopped)
}
