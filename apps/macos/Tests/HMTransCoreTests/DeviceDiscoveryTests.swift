import Darwin
import Foundation
import HMTransCore
import Testing

@Test("发现服务未运行时探测会报告错误而不是静默忽略")
func discoveryProbeReportsStoppedService() {
    let service = DiscoveryService(deviceId: "mac-test")
    #expect(throws: HMTransError.self) {
        try service.probe(address: "192.0.2.10")
    }
}

@Test("发现服务拒绝无效探测地址")
func discoveryProbeRejectsInvalidAddress() throws {
    let probe = socket(AF_INET, SOCK_DGRAM, 0)
    guard probe >= 0 else { throw HMTransError.system("test socket failed") }
    defer { close(probe) }
    var reuse: Int32 = 1
    setsockopt(probe, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))
    setsockopt(probe, SOL_SOCKET, SO_REUSEPORT, &reuse, socklen_t(MemoryLayout<Int32>.size))
    var address = sockaddr_in()
    address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    address.sin_family = sa_family_t(AF_INET)
    address.sin_addr = in_addr(s_addr: INADDR_ANY.bigEndian)
    let bound = withUnsafePointer(to: &address) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            bind(probe, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
        }
    }
    guard bound == 0 else { throw HMTransError.system("test bind failed") }
    var length = socklen_t(MemoryLayout<sockaddr_in>.size)
    guard getsockname(probe, withUnsafeMutablePointer(to: &address) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { $0 }
    }, &length) == 0 else { throw HMTransError.system("test getsockname failed") }
    let port = UInt16(bigEndian: address.sin_port)

    let service = DiscoveryService(discoveryPort: port, deviceId: "mac-test")
    try service.start(onDevice: { _ in })
    defer { service.stop() }

    #expect(throws: HMTransError.self) {
        try service.probe(address: "not-an-ipv4-address")
    }
}
