import Foundation
import Network
import Darwin

final class LoopbackConnection: NearbyConnection {
    let done: DispatchSemaphore
    let ready: DispatchSemaphore
    let idle: UInt64?
    var seen: Data?
    var closures = 0
    init(_ connection: NWConnection, idle: UInt64?, done: DispatchSemaphore, ready: DispatchSemaphore) {
        self.idle = idle; self.done = done; self.ready = ready
        super.init(connection: connection, id: "loopback")
    }
    override func connectionReady() {
        if let idle = idle { startByteIdleTimeout(intervalNanoseconds: idle) }
        ready.signal()
    }
    override func processReceivedFrame(frameData: Data) {
        seen = frameData
        sendFrameAsync(Data("ACK".utf8))
        disconnect()
    }
    override func handleConnectionClosure() {
        super.handleConnectionClosure()
        closures += 1
        done.signal()
    }
}

final class OutgoingLoopback: OutboundNearbyConnection, OutboundNearbyConnectionDelegate {
    let ready = DispatchSemaphore(value: 0), wrote = DispatchSemaphore(value: 0), done = DispatchSemaphore(value: 0)
    var successCount = 0, failureCount = 0
    override func connectionReady() { ready.signal() }
    func outboundConnectionWasEstablished(connection: OutboundNearbyConnection) {}
    func outboundConnection(connection: OutboundNearbyConnection, transferProgress: Double) {}
    func outboundConnectionTransferAccepted(connection: OutboundNearbyConnection) {}
    func outboundConnection(connection: OutboundNearbyConnection, failedWithError: Error) { failureCount += 1; done.signal() }
    func outboundConnectionTransferFinished(connection: OutboundNearbyConnection) { successCount += 1; done.signal() }
    func sendFixture() {
        sendFrameAsync(Data("fixture".utf8)) { self.localWritesComplete(); self.wrote.signal() }
    }
}

@main struct LoopbackMain {
    static func run(_ mode: String) throws {
        let listener = socket(AF_INET, SOCK_STREAM, 0)
        precondition(listener >= 0); defer { close(listener) }
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        precondition(inet_pton(AF_INET, "127.0.0.1", &addr.sin_addr) == 1)
        let bound = withUnsafePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(listener, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
        precondition(bound == 0 && listen(listener, 1) == 0)
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        precondition(withUnsafeMutablePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(listener, $0, &length) } } == 0)
        let done = DispatchSemaphore(value: 0), ready = DispatchSemaphore(value: 0)
        let port = NWEndpoint.Port(rawValue: UInt16(bigEndian: addr.sin_port))!
        let interval: UInt64? = mode == "consent" ? nil : mode == "stall" ? 500_000_000 : 1_000_000_000
        let fixture = LoopbackConnection(NWConnection(host: "127.0.0.1", port: port, using: .tcp), idle: interval, done: done, ready: ready)
        fixture.start()
        let peer = accept(listener, nil, nil)
        precondition(peer >= 0); defer { close(peer) }
        precondition(ready.wait(timeout: .now() + 5) == .success)
        var timeout = timeval(tv_sec: 5, tv_usec: 0)
        precondition(setsockopt(peer, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size)) == 0)
        if mode == "consent" {
            usleep(700_000)
            precondition(done.wait(timeout: .now()) == .timedOut, "no idle timeout while waiting for consent")
            NearbyConnection.perform { fixture.disconnect() }
        } else {
            let input: [UInt8] = mode == "stall" ? [0, 0, 0, 3, 65] : [0, 0, 0, 3, 65, 66, 67]
            for (index, byte) in input.enumerated() {
                if mode == "slow" && index > 0 { usleep(200_000) }
                var part = byte
                precondition(write(peer, &part, 1) == 1)
            }
            if mode != "stall" { precondition(shutdown(peer, SHUT_WR) == 0) }
        }
        var output: [UInt8] = []
        while true {
            var buffer = [UInt8](repeating: 0, count: 64)
            let count = recv(peer, &buffer, buffer.count, 0)
            precondition(count >= 0, "timed out waiting for response and FIN")
            if count == 0 { break }
            output.append(contentsOf: buffer.prefix(count))
        }
        precondition(done.wait(timeout: .now() + 5) == .success)
        precondition(fixture.closures == 1)
        if mode == "stall" {
            guard case NearbyError.canceled(reason: .timedOut)? = fixture.lastError else { preconditionFailure("stalled transfer must time out") }
            precondition(output.isEmpty && fixture.seen == nil)
        } else if mode == "consent" {
            precondition(output.isEmpty && fixture.lastError == nil)
        } else {
            precondition(fixture.seen == Data("ABC".utf8))
            precondition(output == [0, 0, 0, 3, 65, 67, 75], "response was dropped after peer FIN")
            precondition(fixture.lastError == nil)
        }
    }
    static func runOutgoing(_ mode: String) throws {
        let listener = socket(AF_INET, SOCK_STREAM, 0)
        precondition(listener >= 0); defer { close(listener) }
        var addr = sockaddr_in(); addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size); addr.sin_family = sa_family_t(AF_INET)
        precondition(inet_pton(AF_INET, "127.0.0.1", &addr.sin_addr) == 1)
        precondition(withUnsafePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(listener, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } } == 0)
        precondition(listen(listener, 1) == 0)
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        precondition(withUnsafeMutablePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(listener, $0, &length) } } == 0)
        let fixture = OutgoingLoopback(connection: NWConnection(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: UInt16(bigEndian: addr.sin_port))!, using: .tcp), id: "fixture", content: .text("fixture"))
        fixture.delegate = fixture; fixture.peerCloseTimeoutSeconds = mode == "timeout" ? 0.3 : 5
        fixture.start()
        let peer = accept(listener, nil, nil); precondition(peer >= 0); defer { close(peer) }
        precondition(fixture.ready.wait(timeout: .now() + 5) == .success)
        if mode != "early" {
            NearbyConnection.perform { fixture.sendFixture() }
            precondition(fixture.wrote.wait(timeout: .now() + 5) == .success)
            precondition(fixture.done.wait(timeout: .now() + 0.1) == .timedOut, "local write must not finish")
        }
        switch mode {
        case "clean", "early": precondition(shutdown(peer, SHUT_WR) == 0)
        case "error": NearbyConnection.perform { fixture.lastError = NearbyError.inputOutput; fixture.disconnect() }
        case "cancel": NearbyConnection.perform { fixture.cancel() }
        case "timeout": break
        default: preconditionFailure()
        }
        precondition(fixture.done.wait(timeout: .now() + 5) == .success)
        if mode == "clean" { precondition(fixture.successCount == 1 && fixture.failureCount == 0) }
        else { precondition(fixture.successCount == 0 && fixture.failureCount == 1) }
        precondition(fixture.done.wait(timeout: .now() + 0.1) == .timedOut, "duplicate terminal")
        fixture.delegate = nil
    }
    static func checkPayloadFrames() throws {
        typealias Frame = Location_Nearby_Connections_PayloadTransferFrame
        func rejected(_ frame: Frame) -> Bool { do { _ = try AQClassifyPayload(frame); return false } catch { return true } }
        var ack = Frame(); ack.packetType = .payloadAck; ack.payloadHeader.id = 42
        if case .acknowledgment(42) = try AQClassifyPayload(ack) {} else { preconditionFailure() }
        ack.payloadHeader.totalSize = -1
        if case .acknowledgment(42) = try AQClassifyPayload(ack) {} else { preconditionFailure() }
        var bad = ack; bad.payloadHeader.clearID(); precondition(rejected(bad))
        for size: Int64 in [0, 42] {
            var compatible = ack; compatible.payloadHeader.totalSize = size
            if case .acknowledgment(42) = try AQClassifyPayload(compatible) {} else { preconditionFailure() }
        }
        bad = ack; bad.payloadHeader.type = .bytes; precondition(rejected(bad))
        bad = ack; bad.payloadChunk.offset = 0; precondition(rejected(bad))
        bad = ack; bad.controlMessage.offset = 0; precondition(rejected(bad))
        var data = Frame(); data.packetType = .data; data.payloadHeader.id = 42; data.payloadHeader.type = .bytes
        data.payloadChunk.offset = 0; data.payloadChunk.flags = 0
        if case .data = try AQClassifyPayload(data) {} else { preconditionFailure() }
        bad = data; bad.payloadHeader.clearType(); precondition(rejected(bad))
        bad = data; bad.payloadChunk.clearFlags(); precondition(rejected(bad))
        bad = data; bad.clearPayloadChunk(); precondition(rejected(bad))
        bad = data; bad.clearPacketType(); precondition(rejected(bad))
        print("Payload ACK and DATA shape tests passed")
    }
    static func main() throws {
        try checkPayloadFrames()
        for mode in ["clean", "early", "error", "cancel", "timeout"] { try runOutgoing(mode) }
        for mode in ["consent", "slow", "stall", "fin"] { try run(mode) }
        print("NWConnection no-preconsent-timeout / slow-progress / idle-stall / half-close PASS")
    }
}
