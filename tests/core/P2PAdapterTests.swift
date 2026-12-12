import Foundation
import NearbyConnections

final class MockGate: AQP2PIngressGate {
    var allow = false, registrations = 0, revocations = 0, completions = 0, stores = 0, urlClaims = 0
    var blockWrite: DispatchSemaphore?, writeEntered: DispatchSemaphore?
    var blockBind: DispatchSemaphore?, bindEntered: DispatchSemaphore?
    var blockAck: DispatchSemaphore?, ackEntered: DispatchSemaphore?
    var allowAck = true, ackIDs: [Int64] = []
    func bind(peer: String, epoch: UInt64) -> Bool { bindEntered?.signal(); blockBind?.wait(); return !peer.isEmpty && epoch != 0 }
    func register(peer: String, epoch: UInt64, items: [AQP2PSession.Item], directory: URL) -> Bool { registrations += 1; return allow }
    func completedFile(peer: String, epoch: UInt64, id: Int64, url: URL, expectedSize: Int64) -> URL? {
        completions += 1; writeEntered?.signal(); blockWrite?.wait()
        return allow && id > 0 && expectedSize >= 0 ? url : nil
    }
    func storeBytes(peer: String, epoch: UInt64, id: Int64, data: Data) -> URL? {
        stores += 1; writeEntered?.signal(); blockWrite?.wait()
        return allow ? URL(fileURLWithPath: "/tmp/text.txt") : nil
    }
    func consumeURL(peer: String, epoch: UInt64, id: Int64, size: Int) -> Bool {
        urlClaims += 1; writeEntered?.signal(); blockWrite?.wait()
        return allow && size > 0
    }
    func acknowledgePublished(peer: String, epoch: UInt64, ids: [Int64]) -> Bool {
        ackIDs = ids; ackEntered?.signal(); blockAck?.wait()
        return allow && allowAck && !ids.isEmpty
    }
    func revoke(peer: String, epoch: UInt64) { revocations += 1 }
}
@main struct AdapterTests {
    #if AIRQUICK_APP_PUBLIC_TRANSPORT
    static func testAppStopBeforeConsent() throws {
        let info = EndpointInfo(name: "fixture", deviceType: .phone).serialize()
        for stage in ["binding", "accepted", "introduction"] {
            let gate = MockGate(), adapter = AQP2PTransport(gate: gate), manager = ConnectionManager.latest!
            let bridge = AQNearbyBridge(testP2P: adapter)
            let entered = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
            if stage == "binding" { gate.bindEntered = entered; gate.blockBind = release }
            bridge.startReceiving()
            var accepted: Bool?
            adapter.advertiser(Advertiser(connectionManager: manager), didReceiveConnectionRequestFrom: "peer", with: info, epoch: 1) { accepted = $0 }
            if stage == "binding" { precondition(entered.wait(timeout: .now() + 2) == .success) }
            else { wait { accepted == true } }
            if stage == "introduction" { try driveHandshake(adapter, manager) }
            bridge.stopReceiving()
            if stage == "binding" { release.signal(); wait { accepted == false }; wait { gate.revocations == 1 }; gate.blockBind = nil }
            for (_, payload) in manager.sent {
                adapter.connectionManager(manager, didReceiveTransferUpdate: .success, from: "peer", forPayload: payload, epoch: 1)
            }
            wait { manager.aqDisconnectEpochs == [1] }
            // An old introduction must not resurrect consent after the tab switch.
            var intro = control(.introduction)
            var file = Sharing_Nearby_FileMetadata(); file.payloadID = 51; file.name = "test.txt"; file.size = 3
            intro.v1.introduction.fileMetadata = [file]
            adapter.connectionManager(manager, didReceive: try intro.serializedData(), withID: 204, from: "peer", epoch: 1)
            bridge.startReceiving()
            wait { manager.advertisingInfos.count == 2 }
            var secondAccepted = false
            adapter.advertiser(Advertiser(connectionManager: manager), didReceiveConnectionRequestFrom: "peer2", with: info, epoch: 2) { secondAccepted = $0 }
            wait { secondAccepted }
            bridge.stopReceiving()
        }
        // A send started while receiving is stopping belongs to the send tab.
        let adapter = AQP2PTransport(gate: MockGate()), manager = ConnectionManager.latest!
        adapter.startReceiving(); adapter.startDiscovery()
        adapter.discoverer(Discoverer(connectionManager: manager), didFind: "peer", with: info)
        adapter.send(to: "peer", content: .text("hello"), identifier: "send")
        adapter.stopReceiving()
        wait { manager.requests == 1 }
        precondition(manager.cancelledRequests.isEmpty && manager.aqDisconnectEpochs.isEmpty)
        adapter.cancelOutgoing("send")
        print("app stop cancels pre-consent only; stale callbacks and outgoing transfer PASS")
    }
    #endif

    static func testDisconnectedFinalization() throws {
        for (kind, outcome) in [(AQP2PSession.Kind.file, "finished"), (.text, "finished"), (.url, "finished"),
                                (.file, "cancelled"), (.file, "timeout"), (.file, "failed"), (.file, "incomplete")] {
            let gate = MockGate(); gate.allow = true
            let entered = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
            if outcome != "incomplete" { gate.writeEntered = entered; gate.blockWrite = release }
            let receiver = AQP2PTransport(gate: gate), manager = ConnectionManager.latest!
            var ended: [String] = []
            let observation = NotificationCenter.default.addObserver(forName: .init("AQP2PTransferEnded"), object: receiver, queue: nil) {
                ended.append($0.userInfo!["id"] as! String)
            }
            defer { NotificationCenter.default.removeObserver(observation) }
            if outcome == "timeout" { receiver.completionTimeoutSeconds = 0.025 }
            var events: [[String: Any]] = []; receiver.onTransfer = { events.append($0) }
            receiver.startReceiving(); var accepted = false
            let info = EndpointInfo(name: "fixture", deviceType: .phone).serialize()
            receiver.advertiser(Advertiser(connectionManager: manager), didReceiveConnectionRequestFrom: "peer", with: info, epoch: 1) { accepted = $0 }
            wait { accepted }; try driveHandshake(receiver, manager)
            let bytes = Data((kind == .url ? "https://example.invalid/path" : "abc").utf8)
            var intro = control(.introduction)
            if kind == .file {
                var file = Sharing_Nearby_FileMetadata(); file.payloadID = 51; file.name = "file.bin"; file.size = Int64(bytes.count)
                intro.v1.introduction.fileMetadata = [file]
            } else {
                var text = Sharing_Nearby_TextMetadata(); text.payloadID = 51; text.size = Int64(bytes.count)
                text.type = kind == .url ? .url : .text; text.textTitle = "fixture"
                intro.v1.introduction.textMetadata = [text]
            }
            receiver.connectionManager(manager, didReceive: try intro.serializedData(), withID: 204, from: "peer", epoch: 1)
            let id = events.last!["id"] as! String
            receiver.respond(to: id, accept: true, destination: URL(fileURLWithPath: "/tmp", isDirectory: true))
            wait { manager.sent.compactMap { try? Sharing_Nearby_Frame(serializedData: $0.0) }.contains { $0.v1.type == .response && $0.v1.connectionResponse.status == .accept } }
            if kind == .file {
                receiver.connectionManager(manager, didStartReceivingResourceWithID: 51, from: "peer", at: URL(fileURLWithPath: "/tmp/file.bin"), withName: "file.bin", cancellationToken: CancellationToken(), epoch: 1)
            } else { receiver.connectionManager(manager, didReceive: bytes, withID: 51, from: "peer", epoch: 1) }
            if outcome != "incomplete" {
                receiver.connectionManager(manager, didReceiveTransferUpdate: .success, from: "peer", forPayload: 51, epoch: 1)
                precondition(entered.wait(timeout: .now() + 2) == .success)
            }
            receiver.connectionManager(manager, didChangeTo: .disconnected, for: "peer", epoch: 1)
            if outcome != "incomplete" { precondition(!events.contains { ["finished", "failed"].contains($0["state"] as? String ?? "") }) }
            if outcome == "cancelled" { receiver.cancelIncoming(id) }
            if outcome == "timeout" { wait { events.contains { $0["state"] as? String == "failed" } } }
            if outcome == "failed" { gate.allow = false }
            release.signal()
            let expected = ["timeout", "incomplete"].contains(outcome) ? "failed" : outcome
            wait { events.contains { $0["state"] as? String == expected } }
            wait { gate.revocations == 1 }
            precondition(events.filter { ["finished", "failed", "cancelled"].contains($0["state"] as? String ?? "") }.count == 1)
            precondition(ended == [id], "receiver completion, failure or cancellation must release its hotspot lease once")
            precondition(gate.ackIDs == (outcome == "finished" && kind != .url ? [51] : []))
            precondition(manager.aqDisconnectEpochs.isEmpty)
        }
        print("receiver disconnect waits for local FILE/text/URL finalization; cancel, timeout, failed save and incomplete payload reject PASS")
    }
    static func wait(_ ready: () -> Bool) {
        let deadline = Date(timeIntervalSinceNow: 3)
        while !ready() && Date() < deadline { RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.005)) }
        precondition(ready(), "timed out waiting for gate")
    }
    static func control(_ type: Sharing_Nearby_V1Frame.FrameType) -> Sharing_Nearby_Frame {
        var f = Sharing_Nearby_Frame(); f.version = .v1; f.v1.type = type; return f
    }
    static func driveHandshake(_ adapter: AQP2PTransport, _ manager: ConnectionManager, epoch: UInt64 = 1) throws {
        adapter.onBeginPublication = { _ in true }
        var accepted = false
        adapter.connectionManager(manager, didReceive: "0000", rawAuthenticationToken: Data(repeating: 1, count: 32), from: "peer", epoch: epoch) { accepted = $0 }
        wait { accepted }
        adapter.connectionManager(manager, didChangeTo: .connected, for: "peer", epoch: epoch)
        var frame = control(.pairedKeyEncryption); frame.v1.pairedKeyEncryption.secretIDHash = Data(repeating: 1, count: 6)
        adapter.connectionManager(manager, didReceive: try frame.serializedData(), withID: 201, from: "peer", epoch: epoch)
        frame = control(.pairedKeyResult); frame.v1.pairedKeyResult.status = .unable
        adapter.connectionManager(manager, didReceive: try frame.serializedData(), withID: 202, from: "peer", epoch: epoch)
    }
    static func testQRPairing() throws {
        let sender = AQP2PTransport(gate: MockGate()), tx = ConnectionManager.latest!
        let bridge = AQNearbyBridge(testP2P: sender)
        let discovery = Discoverer(connectionManager: tx)
        let ordinary = EndpointInfo(name: "Nearby", deviceType: .phone).serialize()
        bridge.startDiscovery()
        sender.discoverer(discovery, didFind: "other", with: ordinary)
        precondition(bridge.discoveredDevices.count == 1)
        let url = bridge.qr!.beginQRSend()!
        precondition(bridge.discoveredDevices.isEmpty)
        let receiver = AQP2PTransport(gate: MockGate(), localNameProvider: { "Scanned" })
        let rx = ConnectionManager.latest!
        receiver.startReceiving()
        precondition(!receiver.beginQRReceive("not a QR"))
        precondition(receiver.beginQRReceive(url))
        wait { rx.advertisingInfos.count == 2 }
        precondition(rx.advertisingStops == 1)
        precondition(rx.freshAdvertisingIDs == [false, true] && rx.advertisingMediums[1] == [.wifiLAN])
        let ad = rx.advertisingInfos[1]
        precondition(EndpointInfo(data: ad)!.qrValues.count == 1)
        sender.discoverer(discovery, didFind: "peer", with: ad)
        precondition(bridge.discoveredDevices.compactMap { $0["name"] as? String } == ["Scanned"])
        sender.discoverer(discovery, didFind: "peer", with: ordinary)
        precondition(bridge.discoveredDevices.isEmpty)
        bridge.send(to: "peer", text: "not paired", identifier: "stale")
        sender.discoverer(discovery, didFind: "peer", with: ad)
        bridge.send(to: "peer", text: "paired", identifier: "send")
        bridge.qr!.stopQR()
        precondition(bridge.discoveredDevices.count == 2)
        wait { tx.requests == 1 }
        // Dismissing the code before the SDK has connected must not downgrade the send.
        var accepted = false
        receiver.advertiser(Advertiser(connectionManager: rx), didReceiveConnectionRequestFrom: "peer",
                            with: tx.requestInfos[0], epoch: 1) { accepted = $0 }
        wait { accepted }
        for (adapter, manager) in [(sender, tx), (receiver, rx)] {
            var verified = false
            adapter.connectionManager(manager, didReceive: "0000", rawAuthenticationToken: Data(repeating: 1, count: 32),
                                      from: "peer", epoch: 1) { verified = $0 }
            wait { verified }
            adapter.connectionManager(manager, didChangeTo: .connected, for: "peer", epoch: 1)
        }
        var events: [[String: Any]] = []
        receiver.onTransfer = { events.append($0) }
        for i in 0...1 {
            sender.connectionManager(tx, didReceive: rx.sent[i].0, withID: rx.sent[i].1, from: "peer", epoch: 1)
            receiver.connectionManager(rx, didReceive: tx.sent[i].0, withID: tx.sent[i].1, from: "peer", epoch: 1)
        }
        receiver.connectionManager(rx, didReceive: tx.sent[2].0, withID: tx.sent[2].1, from: "peer", epoch: 1)
        precondition(events.last?["state"] as? String == "consent" && events.last?["pin"] as? String == "")
        receiver.stopQR()
        precondition(events.count == 1 && rx.sent.count == 2)
        receiver.respond(to: events[0]["id"] as! String, accept: false, destination: nil)
        for (_, id) in rx.sent { receiver.connectionManager(rx, didReceiveTransferUpdate: .success, from: "peer", forPayload: id, epoch: 1) }
        wait { rx.advertisingInfos.count == 3 }
        precondition(EndpointInfo(data: rx.advertisingInfos[2])!.qrValues.isEmpty)
        precondition(rx.freshAdvertisingIDs.last == true && rx.advertisingMediums[2] == rx.advertisingMediums[0])
        receiver.qrLANPreferenceSeconds = 0.05
        precondition(receiver.beginQRReceive(url))
        wait { rx.advertisingInfos.count == 5 }
        precondition(rx.advertisingMediums[3] == [.wifiLAN] && rx.advertisingMediums[4] == rx.advertisingMediums[0])
        precondition(EndpointInfo(data: rx.advertisingInfos[4])!.qrValues == EndpointInfo(data: ad)!.qrValues)
        receiver.stopQR()
        wait { rx.advertisingInfos.count == 6 }
        precondition(EndpointInfo(data: rx.advertisingInfos[5])!.qrValues.isEmpty)
        // An in-flight connection must defer, not lose, the scheduled expansion beyond LAN.
        receiver.qrLANPreferenceSeconds = 0.15
        precondition(receiver.beginQRReceive(url))
        wait { rx.advertisingInfos.count == 7 }
        accepted = false
        receiver.advertiser(Advertiser(connectionManager: rx), didReceiveConnectionRequestFrom: "retry",
                            with: ordinary, epoch: 2) { accepted = $0 }
        wait { accepted }
        RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.20))
        precondition(rx.advertisingInfos.count == 7 && rx.advertisingMediums[6] == [.wifiLAN])
        receiver.connectionManager(rx, didChangeTo: .disconnected, for: "retry", epoch: 2)
        wait { rx.advertisingInfos.count == 8 }
        precondition(rx.advertisingMediums[7] == rx.advertisingMediums[0])
        precondition(EndpointInfo(data: rx.advertisingInfos[7])!.qrValues == EndpointInfo(data: ad)!.qrValues)
        receiver.stopReceiving()

        // Switching to Receive before an outgoing request ends must not leave a silent receiver.
        bridge.stopDiscovery()
        bridge.startReceiving()
        precondition(tx.advertisingInfos.isEmpty)
        sender.connectionManager(tx, didChangeTo: .disconnected, for: "peer", epoch: 1)
        tx.terminateRequest(tx.requestIDs[0])
        wait { tx.advertisingInfos.count == 1 }
        precondition(EndpointInfo(data: tx.advertisingInfos[0])!.qrValues.isEmpty)
        print("QR discovery, pairing snapshot, two adapters, consent and advertising reset PASS")
    }
    static func testMultipleDiscoveredPeers() {
        for names in [["Android A", "Android B"], ["Android", "Android"]] {
            let adapter = AQP2PTransport(gate: MockGate()), manager = ConnectionManager.latest!
            let discoverer = Discoverer(connectionManager: manager), bridge = AQNearbyBridge(testP2P: adapter)
            var snapshots: [[String: String]] = []
            let observation = NotificationCenter.default.addObserver(forName: .init("AQDevicesChanged"), object: bridge, queue: .main) { notification in
                let devices = notification.userInfo!["devices"] as! [[String: Any]]
                snapshots.append(Dictionary(uniqueKeysWithValues: devices.map { ($0["id"] as! String, $0["name"] as! String) }))
            }
            defer { NotificationCenter.default.removeObserver(observation) }
            let infoA = EndpointInfo(name: names[0], deviceType: .phone).serialize()
            let infoB = EndpointInfo(name: names[1], deviceType: .phone).serialize()
            let both = ["A": names[0], "B": names[1]]
            bridge.startDiscovery()
            adapter.discoverer(discoverer, didFind: "A", with: infoA)
            adapter.discoverer(discoverer, didFind: "B", with: infoB)
            adapter.discoverer(discoverer, didLose: "A")
            adapter.discoverer(discoverer, didFind: "A", with: infoA)
            adapter.discoverer(discoverer, didFind: "B", with: infoB)
            bridge.stopDiscovery()
            wait { snapshots.count >= 6 }
            precondition(snapshots == [["A": names[0]], both, ["B": names[1]], both, both, [:]], "distinct endpoint IDs must survive same-name discovery, loss, rediscovery and duplicate callbacks")
            precondition(bridge.discoveredDevices.isEmpty && manager.discoveryStarts == 1 && manager.discoveryStops == 1)
        }
        print("P2P adapter -> bridge distinct/same-name peers 1 -> 2 -> 1 -> 2 -> 2 -> 0 PASS")
    }
    static func testHotspotLeaseTermination() {
        let adapter = AQP2PTransport(gate: MockGate()), manager = ConnectionManager.latest!
        let bridge = AQNearbyBridge(testP2P: adapter)
        var ended: [String] = []
        let observation = NotificationCenter.default.addObserver(forName: .init("AQP2PTransferEnded"), object: adapter, queue: nil) {
            ended.append($0.userInfo!["id"] as! String)
        }
        defer { NotificationCenter.default.removeObserver(observation) }
        bridge.startDiscovery()
        let info = EndpointInfo(name: "peer", deviceType: .phone).serialize()
        adapter.discoverer(Discoverer(connectionManager: manager), didFind: "peer", with: info)
        bridge.send(to: "peer", text: "active", identifier: "active")
        wait { manager.requests == 1 }
        bridge.send(to: "peer", text: "duplicate", identifier: "duplicate")
        bridge.send(to: "missing", text: "missing", identifier: "missing")
        bridge.send(to: "peer", text: "", identifier: "invalid")
        adapter.send(to: "peer", content: .text("busy"), identifier: "busy")
        RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.01))
        precondition(ended.isEmpty, "rejected attempts must not end the active hotspot lease")
        precondition(bridge.cancelOutgoingTransfer("active"))
        precondition(ended == ["active"], "active cancellation must end the lease synchronously")
        bridge.send(to: "peer", text: "next", identifier: "next")
        RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.01))
        precondition(ended == ["active"], "queued UI terminal events must not end the next lease")
        precondition(bridge.cancelOutgoingTransfer("next"))
        precondition(ended == ["active", "next"])
        manager.terminateRequest(manager.requestIDs[0])
        print("hotspot lease ends synchronously for its active transfer, not rejected attempts or queued UI events PASS")
    }
    static func testStopRetry() {
        let error = NSError(domain: "stop", code: 1)
        let off = AQP2PTransport(gate: MockGate(), localNameProvider: { "off" })
        let offManager = ConnectionManager.latest!
        offManager.deferAdvertisingStop = true; off.advertisingStopRetrySeconds = 0.02
        off.startReceiving(); off.stopReceiving()
        offManager.advertisingStopCallbacks.removeFirst()(error)
        wait { offManager.advertisingStops == 2 }
        offManager.advertisingStopCallbacks.removeFirst()(nil)
        RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.05))
        precondition(offManager.advertisingInfos.count == 1 && offManager.advertisingStops == 2)

        let on = AQP2PTransport(gate: MockGate(), localNameProvider: { "on" })
        let onManager = ConnectionManager.latest!
        onManager.deferAdvertisingStop = true; on.advertisingStopRetrySeconds = 0.02
        on.startReceiving(); on.stopReceiving()
        onManager.advertisingStopCallbacks.removeFirst()(error)
        RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.005))
        on.startReceiving(); precondition(onManager.advertisingStops == 2)
        onManager.advertisingStopCallbacks.removeFirst()(nil)
        wait { onManager.advertisingInfos.count == 2 }
        RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.05))
        precondition(onManager.advertisingInfos.count == 2 && onManager.advertisingStops == 2)

        var name = "before"
        let busy = AQP2PTransport(gate: MockGate(), localNameProvider: { name })
        let busyManager = ConnectionManager.latest!
        busyManager.deferAdvertisingStop = true; busy.advertisingStopRetrySeconds = 0.02
        busy.startReceiving(); busy.startDiscovery()
        let info = EndpointInfo(name: "peer", deviceType: .phone).serialize()
        busy.discoverer(Discoverer(connectionManager: busyManager), didFind: "peer", with: info)
        name = "after"; busy.refreshLocalIdentity()
        busyManager.advertisingStopCallbacks.removeFirst()(error)
        busy.send(to: "peer", content: .text("hello"), identifier: "busy-retry")
        wait { busyManager.requests == 1 }
        RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.05))
        precondition(busyManager.advertisingStops == 1 && busyManager.aqDisconnectEpochs.isEmpty)
        busy.cancelOutgoing("busy-retry")
        busyManager.terminateRequest(busyManager.requestIDs[0])
        RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.01))
        busy.refreshLocalIdentity(); precondition(busyManager.advertisingStops == 2)
        busyManager.advertisingStopCallbacks.removeFirst()(nil)
        wait { busyManager.advertisingInfos.count == 2 }
        precondition(EndpointInfo(data: busyManager.advertisingInfos[1])?.name == "after")
    }
    static func testIdentityRefresh() {
        let expectedMediums: Set<Medium> = [.ble, .wifiLAN, .wifiHotspot]
        let flagCount = ConnectionManager.experimentalL2capEnableCount
        var name = "old"
        let adapter = AQP2PTransport(gate: MockGate(), localNameProvider: { name })
        precondition(ConnectionManager.experimentalL2capEnableCount == flagCount + 1)
        let manager = ConnectionManager.latest!
        manager.deferAdvertisingStop = true
        adapter.refreshLocalIdentity(); precondition(manager.advertisingInfos.isEmpty)
        adapter.startReceiving(); adapter.refreshLocalIdentity()
        precondition(manager.advertisingInfos.count == 1 && EndpointInfo(data: manager.advertisingInfos[0])?.name == "old")
        precondition(manager.advertisingMediums == [expectedMediums])
        name = "middle"; adapter.refreshLocalIdentity(); adapter.refreshLocalIdentity()
        precondition(manager.advertisingStops == 1 && manager.advertisingInfos.count == 1)
        name = "new"
        let oldStop = manager.advertisingStopCallbacks.removeFirst(); oldStop(nil)
        wait { manager.advertisingInfos.count == 2 }
        precondition(EndpointInfo(data: manager.advertisingInfos[1])?.name == "new")
        manager.advertisingStartCallbacks[0](NSError(domain: "stale", code: 1))
        RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.01))
        adapter.refreshLocalIdentity(); precondition(manager.advertisingInfos.count == 2 && manager.advertisingStops == 1)

        adapter.startDiscovery()
        precondition(manager.discoveryMediums == [expectedMediums])
        let peerInfo = EndpointInfo(name: "peer", deviceType: .phone).serialize()
        adapter.discoverer(Discoverer(connectionManager: manager), didFind: "peer", with: peerInfo)
        name = "later"
        adapter.send(to: "peer", content: .text("hello"), identifier: "busy")
        adapter.refreshLocalIdentity(); precondition(manager.advertisingStops == 1)
        wait { manager.requests == 1 }
        precondition(manager.requestInfos[0] == manager.advertisingInfos[1])
        #if AIRQUICK_APP_EXTENSION
        precondition(manager.requestMediums == [[.wifiLAN]])
        #else
        precondition(manager.requestMediums == [expectedMediums])
        #endif
        adapter.cancelOutgoing("busy")
        adapter.refreshLocalIdentity(); precondition(manager.advertisingStops == 1) // SDK request still in flight.
        manager.terminateRequest(manager.requestIDs[0]); wait { manager.requestTerminators.isEmpty }
        RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.01))
        adapter.refreshLocalIdentity(); precondition(manager.advertisingStops == 2)
        manager.advertisingStopCallbacks.removeFirst()(NSError(domain: "stop", code: 1))
        RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.01))
        precondition(manager.advertisingInfos.count == 2)
        var stopFailedAccepted = true
        adapter.advertiser(Advertiser(connectionManager: manager), didReceiveConnectionRequestFrom: "peer", with: peerInfo, epoch: 2) { stopFailedAccepted = $0 }
        precondition(!stopFailedAccepted)
        adapter.refreshLocalIdentity(); precondition(manager.advertisingStops == 3)
        adapter.stopReceiving()
        var offWhileStoppingAccepted = true
        adapter.advertiser(Advertiser(connectionManager: manager), didReceiveConnectionRequestFrom: "peer", with: peerInfo, epoch: 3) { offWhileStoppingAccepted = $0 }
        precondition(!offWhileStoppingAccepted)
        manager.advertisingStopCallbacks.removeFirst()(nil)
        RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.01))
        precondition(manager.advertisingInfos.count == 2)
        var offAccepted = true
        adapter.advertiser(Advertiser(connectionManager: manager), didReceiveConnectionRequestFrom: "peer", with: peerInfo, epoch: 3) { offAccepted = $0 }
        precondition(!offAccepted)
        oldStop(nil) // An old completion must not restart or alter the new generation.
        RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.01))
        adapter.refreshLocalIdentity(); precondition(manager.advertisingInfos.count == 2)

        var noAdvertisedName = "send-start"
        let sender = AQP2PTransport(gate: MockGate(), localNameProvider: { noAdvertisedName })
        let sendManager = ConnectionManager.latest!
        sender.startDiscovery()
        sender.discoverer(Discoverer(connectionManager: sendManager), didFind: "peer", with: peerInfo)
        sender.send(to: "peer", content: .text("hello"), identifier: "snapshot")
        noAdvertisedName = "send-later"
        wait { sendManager.requests == 1 }
        precondition(EndpointInfo(data: sendManager.requestInfos[0])?.name == "send-start")
        sender.cancelOutgoing("snapshot")
        sendManager.terminateRequest(sendManager.requestIDs[0])

        var raceName = "first"
        let racing = AQP2PTransport(gate: MockGate(), localNameProvider: { raceName })
        let raceManager = ConnectionManager.latest!
        raceManager.deferAdvertisingStop = true
        racing.startReceiving(); racing.startDiscovery()
        racing.discoverer(Discoverer(connectionManager: raceManager), didFind: "peer", with: peerInfo)
        raceName = "second"; racing.refreshLocalIdentity()
        var accepted = true
        racing.advertiser(Advertiser(connectionManager: raceManager), didReceiveConnectionRequestFrom: "peer", with: peerInfo, epoch: 1) { accepted = $0 }
        precondition(!accepted)
        racing.send(to: "peer", content: .text("hello"), identifier: "race")
        raceManager.advertisingStopCallbacks.removeFirst()(nil)
        wait { raceManager.requests == 1 }
        RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.01))
        precondition(raceManager.advertisingInfos.count == 1 && raceManager.requestInfos[0] == raceManager.advertisingInfos[0])
        racing.cancelOutgoing("race")
        raceManager.terminateRequest(raceManager.requestIDs[0])
        RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.01))
        racing.refreshLocalIdentity()
        precondition(raceManager.advertisingInfos.count == 2 && EndpointInfo(data: raceManager.advertisingInfos[1])?.name == "second")
        raceManager.advertisingStartCallbacks[1](NSError(domain: "start", code: 1))
        RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.01))
        racing.refreshLocalIdentity()
        precondition(raceManager.advertisingInfos.count == 3)
        racing.stopReceiving()

        var receiverName = "before"
        let receiver = AQP2PTransport(gate: MockGate(), localNameProvider: { receiverName })
        let receiveManager = ConnectionManager.latest!
        receiver.startReceiving()
        var incomingAccepted = false
        receiver.advertiser(Advertiser(connectionManager: receiveManager), didReceiveConnectionRequestFrom: "peer", with: peerInfo, epoch: 4) { incomingAccepted = $0 }
        wait { incomingAccepted }
        receiverName = "after"; receiver.refreshLocalIdentity()
        precondition(receiveManager.advertisingStops == 0 && receiveManager.aqDisconnectEpochs.isEmpty)
        receiver.connectionManager(receiveManager, didChangeTo: .rejected, for: "peer", epoch: 4)
        receiver.refreshLocalIdentity()
        precondition(receiveManager.advertisingStops == 1)
    }

    static func testDiscoveryStartRecovery() {
        let adapter = AQP2PTransport(gate: MockGate()), manager = ConnectionManager.latest!
        manager.deferDiscoveryStart = true; adapter.discoveryRetrySeconds = 0.025
        let error = NSError(domain: "fixture", code: 1)
        adapter.startDiscovery(); adapter.startDiscovery()
        precondition(manager.discoveryStarts == 1)
        let oldStart = manager.discoveryStartCallbacks.removeFirst()
        oldStart(error)
        wait { manager.discoveryStarts == 2 }
        oldStart(error) // A delayed result must not reset the newer scan.
        RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.05))
        precondition(manager.discoveryStarts == 2)
        manager.discoveryStartCallbacks.removeFirst()(error)
        adapter.stopDiscovery()
        RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.05))
        precondition(manager.discoveryStarts == 2, "stopping cancels a pending retry")
        adapter.startDiscovery()
        precondition(manager.discoveryStarts == 3)
        manager.discoveryStartCallbacks.removeFirst()(nil)
        adapter.stopDiscovery()

        let receiver = AQP2PTransport(gate: MockGate()), receiveManager = ConnectionManager.latest!
        receiver.advertisingStopRetrySeconds = 0.025
        receiver.startReceiving()
        receiveManager.advertisingStartCallbacks[0](error)
        wait { receiveManager.advertisingInfos.count == 2 }
        receiver.stopReceiving()
        receiveManager.advertisingStartCallbacks[1](error)
        RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.05))
        precondition(receiveManager.advertisingInfos.count == 2)
        print("discovery/advertising start failure retries; stale results and stopped retries ignored PASS")
    }
    final class MockFastInit: AQFastInitControlling {
        var starts = 0, stops = 0, active = false
        func start() { starts += 1; active = true }
        func stop() { stops += 1; active = false }
    }
    static func testFastInit() {
        precondition(AQFastInit.serviceUUID == "FE2C")
        precondition(AQFastInit.defaultMeasuredPower == -66)
        precondition(AQFastInit.packet() == Data([0xFC, 0x12, 0x8E, 0x04, 66]))
        precondition(AQFastInit.packet(measuredPower: -1) == Data([0xFC, 0x12, 0x8E, 0x04, 1]))
        precondition(AQFastInit.packet(measuredPower: -127) == Data([0xFC, 0x12, 0x8E, 0x04, 127]))
        for invalid in [0, 1, -128] {
            precondition(AQFastInit.packet(measuredPower: invalid) == nil)
            precondition(AQFastInit.localName(measuredPower: invalid) == nil)
        }
        let name = AQFastInit.localName()!
        precondition(name.count == 23)
        precondition(!name.contains("+") && !name.contains("/") && !name.contains("="))
        let padded = name.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/") + "="
        let decoded = Data(base64Encoded: padded)!
        precondition(decoded == Data([0xFC, 0x12, 0x8E, 0x04, 66]) + Data(repeating: 0, count: 12))
        let realBeacon = AQFastInit()
        realBeacon.start(); realBeacon.start(); realBeacon.stop(); realBeacon.stop()

        // Discovery failure retry backoff keeps FastInit stopped even across refreshLocalIdentity().
        let mock = MockFastInit()
        let manager = ConnectionManager(serviceID: "NearbySharing", strategy: .pointToPoint, queue: .main)
        manager.deferDiscoveryStart = true
        manager.deferAdvertisingStop = true
        let transport = AQP2PTransport(gate: MockGate(), manager: manager, fastInit: mock)
        transport.discoveryRetrySeconds = 0.02
        transport.startDiscovery()
        precondition(mock.active && mock.starts == 1)
        manager.discoveryStartCallbacks[0](NSError(domain: "mock", code: 1))
        wait { !mock.active }
        let startsAfterFail = mock.starts
        transport.refreshLocalIdentity()
        precondition(!mock.active && mock.starts == startsAfterFail)
        wait { manager.discoveryStarts == 2 }
        manager.discoveryStartCallbacks[1](nil)
        precondition(mock.active)

        // send() stops FastInit, and reset() waits for inFlightRequests termination before restarting it.
        let info = EndpointInfo(name: "Galaxy", deviceType: .phone).serialize()
        transport.discoverer(Discoverer(connectionManager: manager), didFind: "galaxy", with: info)
        transport.send(to: "galaxy", content: .text("hello"), identifier: "out-1")
        wait { manager.requests == 1 }
        precondition(!mock.active)
        let reqID = manager.requestIDs[0]
        transport.cancelOutgoing("out-1")
        precondition(!mock.active)
        let startsBeforeTerminate = mock.starts
        manager.terminateRequest(reqID)
        wait { mock.active && mock.starts == startsBeforeTerminate + 1 }

        // Advertising suppresses FastInit symmetrically until stopAdvertising completes.
        transport.startReceiving()
        precondition(!mock.active && manager.advertisingInfos.count == 1)
        let startsWhileAdvertising = mock.starts
        transport.refreshLocalIdentity()
        precondition(!mock.active && mock.starts == startsWhileAdvertising)
        transport.stopReceiving()
        precondition(!mock.active)
        manager.advertisingStopCallbacks[0](nil)
        wait { mock.active }

        // Incoming connection request stops FastInit even if advertisingStopping/stopAdvertising was bypassed.
        transport.stopDiscovery()
        precondition(!mock.active)
        transport.startDiscovery()
        precondition(mock.active)
        transport.startReceiving()
        precondition(!mock.active)
        transport.stopReceiving()
        manager.advertisingStopCallbacks[1](nil)
        wait { mock.active }

        // Simulate incoming consent callback only when receiving + discovery overlap cleanly in an isolated instance.
        let overlapMock = MockFastInit()
        let overlapManager = ConnectionManager(serviceID: "NearbySharing", strategy: .pointToPoint, queue: .main)
        let overlap = AQP2PTransport(gate: MockGate(), manager: overlapManager, fastInit: overlapMock)
        overlap.startReceiving()
        overlap.advertiser(Advertiser(connectionManager: overlapManager), didReceiveConnectionRequestFrom: "peer", with: info, epoch: 1) { _ in }
        precondition(!overlapMock.active)

        print("FastInit packet/localName/lifecycle/state-transitions PASS")
    }
    static func main() throws {
        #if AIRQUICK_APP_PUBLIC_TRANSPORT
        if CommandLine.arguments.contains("--app-stop-receiving-test") { try testAppStopBeforeConsent(); return }
        #endif
        if CommandLine.arguments.contains("--factory-unavailable") {
            ConnectionManager.gateEnabledDefault = false
            let bridge = AQNearbyBridge.shared
            let manager = ConnectionManager.latest!
            bridge.startReceiving(); bridge.startDiscovery()
            precondition(manager.discoveryStarts == 0, "missing capability must not start SDK discovery")
            precondition(bridge.discoveredDevices.isEmpty)
            print("P2P compiled backend unavailable -> fail-closed PASS")
            return
        }
        precondition(AQP2PTransport.make() == nil, "SDK capability false must be fail-closed")
        ConnectionManager.gateEnabledDefault = true
        precondition(AQP2PTransport.make() != nil, "all flags plus SDK capability must enable factory")
        let productBridge = AQNearbyBridge.shared
        let productManager = ConnectionManager.latest!
        productBridge.startDiscovery()
        precondition(productManager.discoveryStarts == 1, "P2P build must select SDK without a preference")
        productBridge.stopDiscovery()
        ConnectionManager.gateEnabledDefault = false
        try testQRPairing()
        testMultipleDiscoveredPeers()
        testHotspotLeaseTermination()
        try testDisconnectedFinalization()
        testStopRetry()
        testIdentityRefresh()
        testDiscoveryStartRecovery()
        testFastInit()
        // Process-wide retained data lease is bounded, idempotent and reusable.
        let budget = AQP2PDataBudget(maxCost: 12, maxItems: 2)
        let lease1 = budget.acquire(2)!, lease2 = budget.acquire(2)!
        precondition(budget.snapshot.cost == 12 && budget.snapshot.items == 2 && budget.acquire(1) == nil)
        lease1.release(); lease1.release()
        precondition(budget.snapshot.cost == 6 && budget.snapshot.items == 1)
        let lease3 = budget.acquire(2)!
        lease2.release(); lease3.release()
        precondition(budget.snapshot.cost == 0 && budget.snapshot.items == 0)
        precondition(budget.acquire(4 * 1024 * 1024 + 1) == nil)
        let realistic = AQP2PDataBudget(maxCost: 16 * 1024 * 1024, maxItems: 16)
        let oneFourMiB = realistic.acquire(4 * 1024 * 1024)!
        precondition(realistic.acquire(4 * 1024 * 1024) == nil) // bounded, not backpressure
        oneFourMiB.release(); precondition(realistic.snapshot.cost == 0)
        // Exercise the Swift-to-SDK registry wrapper without filesystem writes.
        let manager0 = ConnectionManager(serviceID: "fixture", strategy: .pointToPoint, queue: .main)
        let wrapped = AQP2PSDKIngressGate(manager: manager0)
        precondition(!wrapped.bind(peer: "peer", epoch: 0) && wrapped.bind(peer: "peer", epoch: 42))
        let directory = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: directory) }
        let wrappedItems = [AQP2PSession.Item(id: 11, kind: .text, name: "ignored", size: 3, mimeType: "text/plain", url: nil, bytes: nil)]
        precondition(!wrapped.register(peer: "peer", epoch: 42, items: wrappedItems, directory: directory))
        manager0.aqRegisterResult = true; manager0.aqWriteResult = true; manager0.aqVerifyResult = true
        manager0.aqRetainResult = false
        precondition(!wrapped.register(peer: "peer", epoch: 42, items: wrappedItems, directory: directory) && manager0.aqRevocations == 1)
        manager0.aqRetainResult = true
        precondition(wrapped.register(peer: "peer", epoch: 42, items: wrappedItems, directory: directory))
        precondition(manager0.aqRegisteredItems.first?["kind"] as? String == "text")
        precondition(wrapped.storeBytes(peer: "other", epoch: 42, id: 11, data: Data("abc".utf8)) == nil)
        precondition(wrapped.storeBytes(peer: "peer", epoch: 42, id: 11, data: Data("abc".utf8)) == directory.appendingPathComponent("Shared Text.txt"))
        precondition(!wrapped.acknowledgePublished(peer: "peer", epoch: 42, ids: [11]))
        manager0.aqPublishResult = true
        precondition(wrapped.acknowledgePublished(peer: "peer", epoch: 42, ids: [11]))
        wrapped.revoke(peer: "other", epoch: 42); precondition(manager0.aqRevocations == 1)
        wrapped.revoke(peer: "peer", epoch: 42); precondition(manager0.aqRevocations == 2)
        let gate = MockGate(), adapter = AQP2PTransport(gate: gate), manager = ConnectionManager.latest!
        var events: [[String: Any]] = []
        adapter.onTransfer = { events.append($0) }
        adapter.startDiscovery()
        let info = EndpointInfo(name: "fixture", deviceType: .phone).serialize()
        adapter.discoverer(Discoverer(connectionManager: manager), didFind: "peer", with: info)
        adapter.send(to: "peer", content: .text("hello"), identifier: "out")
        adapter.stopDiscovery(); precondition(manager.discoveryStops == 0)
        adapter.startDiscovery(); precondition(manager.discoveryStarts == 1)
        adapter.stopDiscovery(); precondition(manager.discoveryStops == 0)
        wait { manager.requests == 1 }
        try driveHandshake(adapter, manager)
        var response = control(.response); response.v1.connectionResponse.status = .accept
        adapter.connectionManager(manager, didReceive: try response.serializedData(), withID: 203, from: "peer", epoch: 1)
        guard let payload = manager.sent.last else { preconditionFailure() }
        precondition(payload.0 == Data("hello".utf8) && manager.aqSentEpochs.allSatisfy { $0 == 1 })
        let staleToken = CancellationToken()
        adapter.connectionManager(manager, didStartReceivingResourceWithID: 51, from: "peer", at: URL(fileURLWithPath: "/tmp/stale"), withName: "stale", cancellationToken: staleToken, epoch: 2)
        precondition(staleToken.cancellations == 0) // stale token has no epoch-safe cancel API
        adapter.connectionManager(manager, didReceiveTransferUpdate: .success, from: "peer", forPayload: payload.1, epoch: 2)
        adapter.connectionManager(manager, didChangeTo: .disconnected, for: "peer", epoch: 2)
        precondition(!events.contains { $0["state"] as? String == "finished" || $0["state"] as? String == "failed" })
        precondition(!events.contains { $0["state"] as? String == "finished" })
        adapter.connectionManager(manager, didReceiveTransferUpdate: .success, from: "peer", forPayload: payload.1, epoch: 1)
        precondition(!events.contains { $0["state"] as? String == "finished" })
        adapter.connectionManager(manager, didChangeTo: .disconnected, for: "peer", epoch: 1)
        precondition(events.filter { $0["state"] as? String == "finished" }.count == 1)
        precondition(manager.discoveryStops == 0) // Keep discovery until SDK terminates the attempt.
        manager.terminateRequest(manager.requestIDs[0]); wait { manager.discoveryStops == 1 }
        adapter.startDiscovery()
        adapter.discoverer(Discoverer(connectionManager: manager), didFind: "peer", with: info)
        // Reuse the same peer ID on a newer connection; stale callbacks must not
        // terminate it or attribute old payloads to the new epoch.
        adapter.send(to: "peer", content: .text("again"), identifier: "out2")
        wait { manager.requests == 2 }
        try driveHandshake(adapter, manager, epoch: 2)
        adapter.connectionManager(manager, didChangeTo: .disconnected, for: "peer", epoch: 1)
        adapter.connectionManager(manager, didReceiveTransferUpdate: .success, from: "peer", forPayload: payload.1, epoch: 1)
        precondition(!events.contains { $0["id"] as? String == "out2" && ($0["state"] as? String == "finished" || $0["state"] as? String == "failed") })
        // A dropped connection after partial progress must not poison the next send to that peer.
        let loss = AQP2PTransport(gate: MockGate()), lossManager = ConnectionManager.latest!
        var lossEvents: [[String: Any]] = []; loss.onTransfer = { lossEvents.append($0) }
        loss.startDiscovery(); loss.discoverer(Discoverer(connectionManager: lossManager), didFind: "peer", with: info)
        loss.send(to: "peer", content: .text("hello"), identifier: "partial-loss")
        wait { lossManager.requests == 1 }; try driveHandshake(loss, lossManager)
        loss.connectionManager(lossManager, didReceive: try response.serializedData(), withID: 203, from: "peer", epoch: 1)
        let lostPayload = lossManager.sent.last!.1, lostRequest = lossManager.requestIDs[0]
        let partial = Progress(totalUnitCount: 5); partial.completedUnitCount = 2
        loss.connectionManager(lossManager, didReceiveTransferUpdate: .progress(partial), from: "peer", forPayload: lostPayload, epoch: 1)
        loss.connectionManager(lossManager, didChangeTo: .disconnected, for: "peer", epoch: 1)
        precondition(lossEvents.filter { $0["id"] as? String == "partial-loss" && $0["state"] as? String == "failed" }.count == 1)
        loss.send(to: "peer", content: .text("again"), identifier: "after-loss")
        precondition(lossManager.requests == 1) // Old SDK request owns its slot until termination.
        lossManager.terminateRequest(lostRequest); wait { lossManager.requests == 2 }
        try driveHandshake(loss, lossManager, epoch: 2)
        loss.connectionManager(lossManager, didReceive: try response.serializedData(), withID: 204, from: "peer", epoch: 2)
        let newPayload = lossManager.sent.last!.1
        loss.connectionManager(lossManager, didReceiveTransferUpdate: .failure, from: "peer", forPayload: lostPayload, epoch: 1)
        loss.connectionManager(lossManager, didChangeTo: .disconnected, for: "peer", epoch: 1)
        loss.connectionManager(lossManager, didReceiveTransferUpdate: .success, from: "peer", forPayload: newPayload, epoch: 2)
        loss.connectionManager(lossManager, didChangeTo: .disconnected, for: "peer", epoch: 2)
        precondition(lossEvents.filter { $0["id"] as? String == "after-loss" && $0["state"] as? String == "finished" }.count == 1)
        precondition(!lossEvents.contains { $0["id"] as? String == "after-loss" && $0["state"] as? String == "failed" })
        // Cancel a pending outgoing payload with the bound epoch and ID only.
        let cancelSender = AQP2PTransport(gate: MockGate()), cancelManager0 = ConnectionManager.latest!
        var outgoingEvents: [[String: Any]] = []; cancelSender.onTransfer = { outgoingEvents.append($0) }
        cancelSender.startDiscovery(); cancelSender.discoverer(Discoverer(connectionManager: cancelManager0), didFind: "peer", with: info)
        cancelSender.send(to: "peer", content: .text("pending"), identifier: "pending-out")
        wait { cancelManager0.requests == 1 }; try driveHandshake(cancelSender, cancelManager0)
        cancelSender.connectionManager(cancelManager0, didReceive: try response.serializedData(), withID: 203, from: "peer", epoch: 1)
        let pendingID = cancelManager0.sent.last!.1
        cancelSender.cancelOutgoing("pending-out")
        precondition(cancelManager0.aqCancelled.contains { $0.0 == 1 && $0.1 == pendingID })
        precondition(outgoingEvents.filter { $0["state"] as? String == "cancelled" }.count == 1)
        // A canceled pre-epoch request remains reserved until its own terminated
        // callback; the next request to the same endpoint is held, not overlapped.
        let retry = AQP2PTransport(gate: MockGate()), retryManager = ConnectionManager.latest!
        retry.startDiscovery(); retry.discoverer(Discoverer(connectionManager: retryManager), didFind: "peer", with: info)
        retry.send(to: "peer", content: .text("old"), identifier: "request-old")
        wait { retryManager.requests == 1 }
        let oldRequest = retryManager.requestIDs[0]
        retry.cancelOutgoing("request-old")
        precondition(retryManager.cancelledRequests == [oldRequest])
        retry.send(to: "peer", content: .text("new"), identifier: "request-new")
        RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.05))
        precondition(retryManager.requests == 1)
        retryManager.terminateRequest(oldRequest); wait { retryManager.requests == 2 }
        precondition(retryManager.requestIDs[1] != oldRequest)
        // A silent request times out; a received PIN ends this timer before
        // any user-consent wait, so it cannot expire while the user decides.
        let silent = AQP2PTransport(gate: MockGate()), silentManager = ConnectionManager.latest!
        silent.requestTimeoutSeconds = 0.15
        var silentEvents: [[String: Any]] = []; silent.onTransfer = { silentEvents.append($0) }
        silent.startDiscovery(); silent.discoverer(Discoverer(connectionManager: silentManager), didFind: "peer", with: info)
        silent.send(to: "peer", content: .text("silent"), identifier: "silent")
        wait { silentManager.requests == 1 }
        wait { silentEvents.contains { $0["id"] as? String == "silent" && $0["state"] as? String == "failed" } }
        precondition(silentManager.cancelledRequests == [silentManager.requestIDs[0]])
        let pinWait = AQP2PTransport(gate: MockGate()), pinManager = ConnectionManager.latest!
        pinWait.requestTimeoutSeconds = 0.15
        var pinEvents: [[String: Any]] = []; pinWait.onTransfer = { pinEvents.append($0) }
        pinWait.startDiscovery(); pinWait.discoverer(Discoverer(connectionManager: pinManager), didFind: "peer", with: info)
        pinWait.send(to: "peer", content: .text("wait"), identifier: "pin-wait")
        wait { pinManager.requests == 1 }
        var pinAccepted = false
        pinWait.connectionManager(pinManager, didReceive: "0000", rawAuthenticationToken: Data(repeating: 1, count: 32), from: "peer", epoch: 1) { pinAccepted = $0 }
        wait { pinAccepted }
        RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.3))
        precondition(!pinEvents.contains { $0["state"] as? String == "failed" })
        // Immediate SDK slot rejection also terminates its new request ID, so
        // the retained discovery is eventually released without an inFlight leak.
        let immediate = AQP2PTransport(gate: MockGate()), immediateManager = ConnectionManager.latest!
        immediateManager.rejectRequestImmediately = true
        var immediateEvents: [[String: Any]] = []; immediate.onTransfer = { immediateEvents.append($0) }
        immediate.startDiscovery(); immediate.discoverer(Discoverer(connectionManager: immediateManager), didFind: "peer", with: info)
        immediate.send(to: "peer", content: .text("reject"), identifier: "immediate")
        immediate.stopDiscovery()
        wait { immediateEvents.contains { $0["id"] as? String == "immediate" && $0["state"] as? String == "failed" } && immediateManager.discoveryStops == 1 }
        precondition(immediateManager.requests == 2) // Bounded pre-epoch retry, then terminal failure.
        #if AIRQUICK_APP_EXTENSION
        precondition(immediateManager.requestMediums == [[.wifiLAN], [.wifiLAN]])
        #elseif AIRQUICK_APP_PUBLIC_TRANSPORT
        precondition(immediateManager.requestMediums == [[.ble, .wifiLAN, .wifiHotspot], [.ble, .wifiHotspot]])
        #else
        precondition(immediateManager.requestMediums == [[.ble, .wifiLAN, .wifiHotspot], [.ble, .wifiLAN, .wifiHotspot]])
        #endif
        #if AIRQUICK_APP_PUBLIC_TRANSPORT
        let lost = AQP2PTransport(gate: MockGate()), lostManager = ConnectionManager.latest!
        var lostEvents: [[String: Any]] = []; lost.onTransfer = { lostEvents.append($0) }
        lost.startDiscovery(); lost.discoverer(Discoverer(connectionManager: lostManager), didFind: "peer", with: info)
        lost.send(to: "peer", content: .text("lost"), identifier: "lost-before-request")
        wait { lostManager.requests == 1 }
        let lostPendingRequest = lostManager.requestIDs[0]
        lostManager.requestCompletions[lostPendingRequest]?(NSError(domain: "AirQuickP2P", code: 2))
        wait { lostEvents.contains { $0["id"] as? String == "lost-before-request" && $0["state"] as? String == "failed" } }
        lostManager.terminateRequest(lostPendingRequest)
        RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.05))
        precondition(lostManager.requests == 1) // A lost/re-found endpoint is not the original selection.
        #endif
        let transient = AQP2PTransport(gate: MockGate()), transientManager = ConnectionManager.latest!
        var transientEvents: [[String: Any]] = []; transient.onTransfer = { transientEvents.append($0) }
        transient.startDiscovery(); transient.discoverer(Discoverer(connectionManager: transientManager), didFind: "peer", with: info)
        transient.send(to: "peer", content: .text("hello"), identifier: "transient")
        wait { transientManager.requests == 1 }
        let firstAttempt = transientManager.requestIDs[0], temporaryError = NSError(domain: "mock", code: 1)
        transientManager.requestCompletions[firstAttempt]?(temporaryError)
        RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.02))
        precondition(transientManager.requests == 1 && !transientEvents.contains { $0["state"] as? String == "failed" })
        transientManager.terminateRequest(firstAttempt); wait { transientManager.requests == 2 }
        precondition(transientManager.requestIDs[1] != firstAttempt)
        transientManager.requestCompletions[firstAttempt]?(temporaryError) // Late error belongs only to attempt 1.
        try driveHandshake(transient, transientManager)
        transient.connectionManager(transientManager, didReceive: try response.serializedData(), withID: 203, from: "peer", epoch: 1)
        let transientPayload = transientManager.sent.last!.1
        transient.connectionManager(transientManager, didReceiveTransferUpdate: .success, from: "peer", forPayload: transientPayload, epoch: 1)
        transient.connectionManager(transientManager, didChangeTo: .disconnected, for: "peer", epoch: 1)
        precondition(transientEvents.filter { $0["state"] as? String == "finished" }.count == 1)
        precondition(!transientEvents.contains { $0["state"] as? String == "failed" })
        // Fresh receiver: deny file grant before any Sharing ACCEPT is generated.
        let gate2 = MockGate(), receiver = AQP2PTransport(gate: gate2), manager2 = ConnectionManager.latest!
        var incoming: [[String: Any]] = []; receiver.onTransfer = { incoming.append($0) }
        receiver.startReceiving(); var requestAccepted = false
        var legacyAccepted = true
        receiver.advertiser(Advertiser(connectionManager: manager2), didReceiveConnectionRequestFrom: "peer", with: info) { legacyAccepted = $0 }
        precondition(!legacyAccepted)
        var zeroEpochAccepted = true
        receiver.advertiser(Advertiser(connectionManager: manager2), didReceiveConnectionRequestFrom: "peer", with: info, epoch: 0) { zeroEpochAccepted = $0 }
        precondition(!zeroEpochAccepted)
        receiver.advertiser(Advertiser(connectionManager: manager2), didReceiveConnectionRequestFrom: "peer", with: info, epoch: 1) { requestAccepted = $0 }
        wait { requestAccepted }; try driveHandshake(receiver, manager2)
        var intro = control(.introduction), file = Sharing_Nearby_FileMetadata()
        file.payloadID = 51; file.name = "file.bin"; file.size = 3; file.mimeType = "application/octet-stream"
        intro.v1.introduction.fileMetadata = [file]
        receiver.connectionManager(manager2, didReceive: try intro.serializedData(), withID: 204, from: "peer", epoch: 1)
        guard let id = incoming.last?["id"] as? String else { preconditionFailure() }
        receiver.respond(to: id, accept: true, destination: URL(fileURLWithPath: "/tmp", isDirectory: true))
        wait { incoming.contains { $0["state"] as? String == "failed" || $0["state"] as? String == "cancelled" } }
        precondition(gate2.registrations == 1)
        let controls = manager2.sent.compactMap { try? Sharing_Nearby_Frame(serializedData: $0.0) }
        precondition(!controls.contains { $0.v1.type == .response && $0.v1.connectionResponse.status == .accept })
        precondition(controls.contains { $0.v1.type == .response && $0.v1.connectionResponse.status == .reject })
        precondition(incoming.filter { $0["state"] as? String == "failed" || $0["state"] as? String == "cancelled" }.count == 1)
        // Accepted FILE: completion is published only after the gate verifies it
        // and the SDK reports payload success; duplicate callbacks cannot repeat it.
        let gate3 = MockGate(), receiver3 = AQP2PTransport(gate: gate3), manager3 = ConnectionManager.latest!
        gate3.allow = true
        var third: [[String: Any]] = []; receiver3.onTransfer = { third.append($0) }
        receiver3.startReceiving(); var accepted3 = false
        receiver3.advertiser(Advertiser(connectionManager: manager3), didReceiveConnectionRequestFrom: "peer", with: info, epoch: 1) { accepted3 = $0 }
        wait { accepted3 }; try driveHandshake(receiver3, manager3)
        receiver3.connectionManager(manager3, didReceive: try intro.serializedData(), withID: 204, from: "peer", epoch: 1)
        guard let id3 = third.last?["id"] as? String else { preconditionFailure() }
        receiver3.respond(to: id3, accept: true, destination: URL(fileURLWithPath: "/tmp", isDirectory: true))
        wait { manager3.sent.compactMap { try? Sharing_Nearby_Frame(serializedData: $0.0) }.contains { $0.v1.type == .response && $0.v1.connectionResponse.status == .accept } }
        precondition(gate3.registrations == 1)
        precondition(manager3.sent.compactMap { try? Sharing_Nearby_Frame(serializedData: $0.0) }.contains { $0.v1.type == .response && $0.v1.connectionResponse.status == .accept })
        let fakeFile = URL(fileURLWithPath: "/tmp/file.bin")
        receiver3.connectionManager(manager3, didStartReceivingResourceWithID: 51, from: "peer", at: fakeFile, withName: "file.bin", cancellationToken: CancellationToken(), epoch: 1)
        precondition(gate3.completions == 0 && !third.contains { $0["state"] as? String == "finished" })
        receiver3.connectionManager(manager3, didReceiveTransferUpdate: .success, from: "peer", forPayload: 51, epoch: 1)
        wait { third.contains { $0["state"] as? String == "finished" } }
        precondition(gate3.completions == 1 && third.filter { $0["state"] as? String == "finished" }.count == 1)
        receiver3.connectionManager(manager3, didReceiveTransferUpdate: .success, from: "peer", forPayload: 51, epoch: 1)
        precondition(third.filter { $0["state"] as? String == "finished" }.count == 1)
        // All prior control payloads must drain before disconnect; they may finish out of order.
        for (_, controlID) in manager3.sent { receiver3.connectionManager(manager3, didReceiveTransferUpdate: .success, from: "peer", forPayload: controlID, epoch: 1) }
        wait { gate3.revocations == 1 }
        precondition(manager3.disconnected == 1 && manager3.aqDisconnectEpochs == [1] && gate3.revocations == 1)
        // SDK success and resource-start callbacks may be delivered in either order.
        let gate4 = MockGate(), receiver4 = AQP2PTransport(gate: gate4), manager4 = ConnectionManager.latest!
        gate4.allow = true
        var fourth: [[String: Any]] = []; receiver4.onTransfer = { fourth.append($0) }
        receiver4.startReceiving(); var accepted4 = false
        receiver4.advertiser(Advertiser(connectionManager: manager4), didReceiveConnectionRequestFrom: "peer", with: info, epoch: 1) { accepted4 = $0 }
        wait { accepted4 }; try driveHandshake(receiver4, manager4)
        receiver4.connectionManager(manager4, didReceive: try intro.serializedData(), withID: 204, from: "peer", epoch: 1)
        guard let id4 = fourth.last?["id"] as? String else { preconditionFailure() }
        receiver4.respond(to: id4, accept: true, destination: URL(fileURLWithPath: "/tmp", isDirectory: true))
        wait { manager4.sent.compactMap { try? Sharing_Nearby_Frame(serializedData: $0.0) }.contains { $0.v1.type == .response && $0.v1.connectionResponse.status == .accept } }
        receiver4.connectionManager(manager4, didReceiveTransferUpdate: .success, from: "peer", forPayload: 51, epoch: 1)
        precondition(!fourth.contains { $0["state"] as? String == "finished" })
        receiver4.connectionManager(manager4, didStartReceivingResourceWithID: 51, from: "peer", at: fakeFile, withName: "file.bin", cancellationToken: CancellationToken(), epoch: 1)
        wait { fourth.contains { $0["state"] as? String == "finished" } }
        precondition(gate4.completions == 1 && fourth.filter { $0["state"] as? String == "finished" }.count == 1)
        // The SDK BYTES cap must reject oversize before showing consent.
        let receiver5 = AQP2PTransport(gate: MockGate()), manager5 = ConnectionManager.latest!
        var fifth: [[String: Any]] = []; receiver5.onTransfer = { fifth.append($0) }
        receiver5.startReceiving(); var accepted5 = false
        receiver5.advertiser(Advertiser(connectionManager: manager5), didReceiveConnectionRequestFrom: "peer", with: info, epoch: 1) { accepted5 = $0 }
        wait { accepted5 }; try driveHandshake(receiver5, manager5)
        var textIntro = control(.introduction), textMeta = Sharing_Nearby_TextMetadata()
        textMeta.payloadID = 52; textMeta.type = .text; textMeta.size = 4 * 1024 * 1024 + 1
        textIntro.v1.introduction.textMetadata = [textMeta]
        receiver5.connectionManager(manager5, didReceive: try textIntro.serializedData(), withID: 204, from: "peer", epoch: 1)
        precondition(!fifth.contains { $0["state"] as? String == "consent" })
        precondition(!fifth.contains { $0["state"] as? String == "finished" })
        // URL and text must also be registered before ACCEPT, then consume the
        // appropriate one-shot grant before being published to native UI.
        for isURL in [true, false] {
            let gate = MockGate(); gate.allow = true
            let receiver = AQP2PTransport(gate: gate), manager = ConnectionManager.latest!
            var observed: [[String: Any]] = []; receiver.onTransfer = { observed.append($0) }
            receiver.startReceiving(); var accepted = false
            receiver.advertiser(Advertiser(connectionManager: manager), didReceiveConnectionRequestFrom: "peer", with: info, epoch: 1) { accepted = $0 }
            wait { accepted }; try driveHandshake(receiver, manager)
            let value = isURL ? "https://example.invalid/path" : "hello"
            let bytes = Data(value.utf8)
            var message = control(.introduction), metadata = Sharing_Nearby_TextMetadata()
            metadata.payloadID = 53; metadata.type = isURL ? .url : .text; metadata.size = Int64(bytes.count); metadata.textTitle = "fixture"
            message.v1.introduction.textMetadata = [metadata]
            receiver.connectionManager(manager, didReceive: try message.serializedData(), withID: 204, from: "peer", epoch: 1)
            guard let incomingID = observed.last?["id"] as? String else { preconditionFailure() }
            receiver.respond(to: incomingID, accept: true, destination: URL(fileURLWithPath: "/tmp", isDirectory: true))
            wait { manager.sent.compactMap { try? Sharing_Nearby_Frame(serializedData: $0.0) }.contains { $0.v1.type == .response && $0.v1.connectionResponse.status == .accept } }
            precondition(gate.registrations == 1)
            receiver.connectionManager(manager, didReceive: bytes, withID: 53, from: "peer", epoch: 1)
            precondition(!observed.contains { $0["state"] as? String == "finished" })
            receiver.connectionManager(manager, didReceiveTransferUpdate: .success, from: "peer", forPayload: 53, epoch: 1)
            wait { observed.contains { $0["state"] as? String == "finished" } }
            precondition(observed.filter { $0["state"] as? String == "finished" }.count == 1)
            precondition(isURL ? gate.urlClaims == 1 && gate.stores == 0 : gate.urlClaims == 0 && gate.stores == 1)
        }
        // All FILE IDs must be acknowledged together after every payload succeeds.
        let batchGate = MockGate(); batchGate.allow = true
        let batch = AQP2PTransport(gate: batchGate), batchManager = ConnectionManager.latest!
        var batchEvents: [[String: Any]] = []; batch.onTransfer = { batchEvents.append($0) }
        batch.startReceiving(); var batchAccepted = false
        batch.advertiser(Advertiser(connectionManager: batchManager), didReceiveConnectionRequestFrom: "peer", with: info, epoch: 1) { batchAccepted = $0 }
        wait { batchAccepted }; try driveHandshake(batch, batchManager)
        var multiIntro = control(.introduction), secondFile = file
        secondFile.payloadID = 52; secondFile.name = "other.bin"
        multiIntro.v1.introduction.fileMetadata = [file, secondFile]
        batch.connectionManager(batchManager, didReceive: try multiIntro.serializedData(), withID: 204, from: "peer", epoch: 1)
        guard let batchID = batchEvents.last?["id"] as? String else { preconditionFailure() }
        batch.respond(to: batchID, accept: true, destination: URL(fileURLWithPath: "/tmp", isDirectory: true))
        wait { batchManager.sent.compactMap { try? Sharing_Nearby_Frame(serializedData: $0.0) }.contains { $0.v1.type == .response && $0.v1.connectionResponse.status == .accept } }
        batch.connectionManager(batchManager, didStartReceivingResourceWithID: 51, from: "peer", at: fakeFile, withName: "file.bin", cancellationToken: CancellationToken(), epoch: 1)
        batch.connectionManager(batchManager, didStartReceivingResourceWithID: 52, from: "peer", at: URL(fileURLWithPath: "/tmp/other.bin"), withName: "other.bin", cancellationToken: CancellationToken(), epoch: 1)
        batch.connectionManager(batchManager, didReceiveTransferUpdate: .success, from: "peer", forPayload: 52, epoch: 1)
        precondition(!batchEvents.contains { $0["state"] as? String == "finished" })
        batch.connectionManager(batchManager, didReceiveTransferUpdate: .success, from: "peer", forPayload: 51, epoch: 1)
        wait { batchEvents.contains { $0["state"] as? String == "finished" } }
        precondition(Set(batchGate.ackIDs) == Set([51, 52]))
        // A native cancel winning the shared arbiter must prohibit batch publication.
        let cancelGate = MockGate(); cancelGate.allow = true
        let cancelReceiver = AQP2PTransport(gate: cancelGate), cancelManager = ConnectionManager.latest!
        var cancelEvents: [[String: Any]] = []; cancelReceiver.onTransfer = { cancelEvents.append($0) }
        cancelReceiver.startReceiving(); var connectedForCancel = false
        cancelReceiver.advertiser(Advertiser(connectionManager: cancelManager), didReceiveConnectionRequestFrom: "peer", with: info, epoch: 1) { connectedForCancel = $0 }
        wait { connectedForCancel }; try driveHandshake(cancelReceiver, cancelManager)
        cancelReceiver.connectionManager(cancelManager, didReceive: try intro.serializedData(), withID: 204, from: "peer", epoch: 1)
        guard let cancelID = cancelEvents.last?["id"] as? String else { preconditionFailure() }
        cancelReceiver.respond(to: cancelID, accept: true, destination: URL(fileURLWithPath: "/tmp", isDirectory: true))
        wait { cancelManager.sent.compactMap { try? Sharing_Nearby_Frame(serializedData: $0.0) }.contains { $0.v1.type == .response && $0.v1.connectionResponse.status == .accept } }
        cancelReceiver.onBeginPublication = { _ in false }
        cancelReceiver.connectionManager(cancelManager, didStartReceivingResourceWithID: 51, from: "peer", at: fakeFile, withName: "file.bin", cancellationToken: CancellationToken(), epoch: 1)
        cancelReceiver.connectionManager(cancelManager, didReceiveTransferUpdate: .success, from: "peer", forPayload: 51, epoch: 1)
        wait { cancelEvents.contains { $0["state"] as? String == "cancelled" } }
        precondition(cancelGate.ackIDs.isEmpty && !cancelEvents.contains { $0["state"] as? String == "finished" })
        // Delayed I/O must not stall main or publish an old result into a newer epoch.
        let slowGate = MockGate(); slowGate.allow = true
        let entered = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
        slowGate.writeEntered = entered; slowGate.blockWrite = release
        let slow = AQP2PTransport(gate: slowGate), slowManager = ConnectionManager.latest!
        var slowEvents: [[String: Any]] = []; slow.onTransfer = { slowEvents.append($0) }
        slow.startReceiving(); var firstAccepted = false
        slow.advertiser(Advertiser(connectionManager: slowManager), didReceiveConnectionRequestFrom: "peer", with: info, epoch: 1) { firstAccepted = $0 }
        wait { firstAccepted }; try driveHandshake(slow, slowManager)
        var slowIntro = control(.introduction), slowMeta = Sharing_Nearby_TextMetadata()
        slowMeta.payloadID = 54; slowMeta.type = .text; slowMeta.size = 5; slowMeta.textTitle = "fixture"
        slowIntro.v1.introduction.textMetadata = [slowMeta]
        slow.connectionManager(slowManager, didReceive: try slowIntro.serializedData(), withID: 204, from: "peer", epoch: 1)
        guard let oldID = slowEvents.last?["id"] as? String else { preconditionFailure() }
        slow.respond(to: oldID, accept: true, destination: URL(fileURLWithPath: "/tmp", isDirectory: true))
        wait { slowManager.sent.compactMap { try? Sharing_Nearby_Frame(serializedData: $0.0) }.contains { $0.v1.type == .response && $0.v1.connectionResponse.status == .accept } }
        let oldBudgetItems = AQP2PDataBudget.shared.snapshot.items
        slow.connectionManager(slowManager, didReceive: Data("hello".utf8), withID: 54, from: "peer", epoch: 1)
        precondition(entered.wait(timeout: .now() + 2) == .success)
        precondition(AQP2PDataBudget.shared.snapshot.items == oldBudgetItems + 1)
        slow.cancelIncoming(oldID) // returns while storeBytes remains blocked off main
        slow.connectionManager(slowManager, didChangeTo: .disconnected, for: "peer", epoch: 1)
        // Outgoing metadata queued behind blocked I/O must not request a connection after cancel.
        slow.startDiscovery(); slow.discoverer(Discoverer(connectionManager: slowManager), didFind: "peer", with: info)
        slow.send(to: "peer", content: .text("queued"), identifier: "queued-out")
        slow.cancelOutgoing("queued-out")
        precondition(slowEvents.filter { $0["id"] as? String == "queued-out" && $0["state"] as? String == "cancelled" }.count == 1)
        var secondAccepted = false
        slow.advertiser(Advertiser(connectionManager: slowManager), didReceiveConnectionRequestFrom: "peer", with: info, epoch: 2) { secondAccepted = $0 }
        release.signal(); wait { secondAccepted }
        wait { AQP2PDataBudget.shared.snapshot.items == oldBudgetItems }
        precondition(slowManager.requests == 0)
        RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.05))
        precondition(!slowEvents.contains { $0["state"] as? String == "finished" })
        precondition(slowEvents.filter { $0["id"] as? String == oldID && $0["state"] as? String == "cancelled" }.count == 1)
        // Once publication is decided, cancellation cannot produce partial
        // publication; native finished is emitted only after batch ack success.
        for shouldAck in [true, false] {
            let ackGate = MockGate(); ackGate.allow = true; ackGate.allowAck = shouldAck
            let ackEntered = DispatchSemaphore(value: 0), ackRelease = DispatchSemaphore(value: 0)
            ackGate.ackEntered = ackEntered; ackGate.blockAck = ackRelease
            let receiver = AQP2PTransport(gate: ackGate), manager = ConnectionManager.latest!
            var observed: [[String: Any]] = []; receiver.onTransfer = { observed.append($0) }
            receiver.startReceiving(); var accepted = false
            receiver.advertiser(Advertiser(connectionManager: manager), didReceiveConnectionRequestFrom: "peer", with: info, epoch: 1) { accepted = $0 }
            wait { accepted }; try driveHandshake(receiver, manager)
            receiver.connectionManager(manager, didReceive: try intro.serializedData(), withID: 204, from: "peer", epoch: 1)
            guard let transferID = observed.last?["id"] as? String else { preconditionFailure() }
            receiver.respond(to: transferID, accept: true, destination: URL(fileURLWithPath: "/tmp", isDirectory: true))
            wait { manager.sent.compactMap { try? Sharing_Nearby_Frame(serializedData: $0.0) }.contains { $0.v1.type == .response && $0.v1.connectionResponse.status == .accept } }
            receiver.connectionManager(manager, didStartReceivingResourceWithID: 51, from: "peer", at: fakeFile, withName: "file.bin", cancellationToken: CancellationToken(), epoch: 1)
            receiver.connectionManager(manager, didReceiveTransferUpdate: .success, from: "peer", forPayload: 51, epoch: 1)
            var ackStarted = false
            wait { if !ackStarted { ackStarted = ackEntered.wait(timeout: .now()) == .success }; return ackStarted }
            precondition(!observed.contains { $0["state"] as? String == "finished" })
            receiver.cancelIncoming(transferID)
            receiver.connectionManager(manager, didChangeTo: .disconnected, for: "peer", epoch: 1)
            ackRelease.signal()
            wait { observed.contains { ["finished", "failed"].contains($0["state"] as? String ?? "") } }
            precondition(observed.filter { $0["state"] as? String == (shouldAck ? "finished" : "failed") }.count == 1)
            precondition(!observed.contains { $0["state"] as? String == "cancelled" })
        }
        print("P2P SDK adapter sender / epoch / grant / async I/O / cancellation / batch publish PASS")
    }
}
