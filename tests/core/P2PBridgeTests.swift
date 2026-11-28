import Foundation
final class MockP2P: AQP2PTransporting {
    var onDevices: (([RemoteDeviceInfo]) -> Void)?
    var onTransfer: (([String: Any]) -> Void)?
    var onBeginPublication: ((String) -> Bool)?
    var receiveStarts = 0, receiveStops = 0, discoveryStarts = 0, discoveryStops = 0
    var sends = 0, outgoingCancels = 0, incomingCancels = 0, responses = 0
    func startReceiving() { receiveStarts += 1 }
    var identityRefreshes = 0
    func refreshLocalIdentity() { identityRefreshes += 1 }
    func stopReceiving() { receiveStops += 1 }
    func startDiscovery() { discoveryStarts += 1 }
    func stopDiscovery() { discoveryStops += 1 }
    func send(to device: String, content: AQOutgoingContent, identifier: String) { sends += 1 }
    func cancelOutgoing(_ identifier: String) { outgoingCancels += 1 }
    func cancelIncoming(_ identifier: String) { incomingCancels += 1 }
    func respond(to identifier: String, accept: Bool, destination: URL?) { responses += 1 }
}
// Both orders, plus a concurrent race, have exactly one winner.
for _ in 0..<500 {
    let arbiter = AQPublicationArbiter(); arbiter.register("race")
    let done = DispatchGroup(), resultsLock = NSLock()
    var cancellation = false, publication = false
    done.enter(); DispatchQueue.global().async { let value = arbiter.claimCancel("race"); resultsLock.lock(); cancellation = value; resultsLock.unlock(); done.leave() }
    done.enter(); DispatchQueue.global().async { let value = arbiter.beginPublication("race"); resultsLock.lock(); publication = value; resultsLock.unlock(); done.leave() }
    precondition(done.wait(timeout: .now() + 2) == .success)
    precondition(cancellation != publication)
    arbiter.release("race"); precondition(arbiter.claimCancel("race"))
}
let cancelFirst = AQPublicationArbiter(); cancelFirst.register("a")
precondition(cancelFirst.claimCancel("a") && !cancelFirst.beginPublication("a"))
let publishFirst = AQPublicationArbiter(); publishFirst.register("b")
precondition(publishFirst.beginPublication("b") && !publishFirst.claimCancel("b"))
let attached = AQPublicationArbiter()
precondition(attached.register("generation")); attached.attachNative("generation")
precondition(attached.claimCancel("generation")); attached.clearUnlessAttached("generation")
precondition(!attached.register("generation"), "old native UI still owns this ID")
attached.release("generation"); precondition(attached.register("generation"))
let transport = MockP2P(), bridge = AQNearbyBridge(testP2P: transport)
let lan = NearbyConnectionManager.shared
var events: [[AnyHashable: Any]] = []
let observation = NotificationCenter.default.addObserver(forName: .init("AQTransferChanged"), object: bridge, queue: .main) { note in
    if let event = note.userInfo { events.append(event) }
}
func drain() { RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.03)) }
bridge.refreshLocalIdentity(); precondition(transport.identityRefreshes == 0)
bridge.startReceiving(); bridge.startReceiving(); bridge.refreshLocalIdentity(); precondition(transport.identityRefreshes == 1)
bridge.startDiscovery(); bridge.startDiscovery()
precondition(transport.receiveStarts == 1 && transport.discoveryStarts == 1)
precondition(lan.listenStarts == 0 && lan.discoveryStarts == 0)
transport.onDevices?([RemoteDeviceInfo(name: "peer", type: .phone, id: "peer")]); drain()
precondition(bridge.discoveredDevices.count == 1)
bridge.send(to: "peer", text: "hello", identifier: "out")
precondition(transport.sends == 1 && lan.starts == 0)
transport.onTransfer?(["id": "out", "direction": "outgoing", "state": "finished"])
transport.onTransfer?(["id": "out", "direction": "outgoing", "state": "finished"])
transport.onTransfer?(["id": "in", "direction": "incoming", "state": "consent"])
bridge.attachNativeTransfer("in")
precondition(transport.onBeginPublication?("in") == true)
precondition(!bridge.claimNativeCancel("in"))
bridge.respond(to: "in", accept: true, destination: nil)
precondition(transport.responses == 1)
transport.onTransfer?(["id": "in", "direction": "incoming", "state": "finished", "urls": []])
precondition(!bridge.claimNativeCancel("in")) // until native state5/4 completion
bridge.releaseNativeTransfer("in"); precondition(bridge.claimNativeCancel("in"))
transport.onTransfer?(["id": "in", "direction": "incoming", "state": "failed"])
bridge.respond(to: "in", accept: true, destination: nil)
precondition(transport.responses == 1)
drain()
precondition(events.filter { $0["id"] as? String == "out" && $0["state"] as? String == "finished" }.count == 1)
precondition(events.filter { $0["id"] as? String == "in" && $0["state"] as? String == "finished" }.count == 1)
precondition(!events.contains { $0["id"] as? String == "in" && $0["state"] as? String == "failed" })
transport.onTransfer?(["id": "cancel-first", "direction": "incoming", "state": "consent"])
precondition(bridge.claimNativeCancel("cancel-first"))
precondition(transport.onBeginPublication?("cancel-first") == false)
transport.onTransfer?(["id": "cancel-first", "direction": "incoming", "state": "cancelled"])
bridge.releaseNativeTransfer("cancel-first")
bridge.send(to: "peer", text: "hello", identifier: "cancel")
precondition(bridge.cancelOutgoingTransfer("cancel") && transport.outgoingCancels == 1)
transport.onTransfer?(["id": "cancel", "direction": "outgoing", "state": "finished"]); drain()
precondition(!events.contains { $0["id"] as? String == "cancel" && $0["state"] as? String == "finished" })
// Visibility off must not cancel a transfer which already won publication.
transport.onTransfer?(["id": "stop-held", "direction": "incoming", "state": "consent"])
bridge.attachNativeTransfer("stop-held")
precondition(transport.onBeginPublication?("stop-held") == true)
let beforeStopCancels = transport.incomingCancels
bridge.stopReceiving()
precondition(transport.incomingCancels == beforeStopCancels && !bridge.claimNativeCancel("stop-held"))
transport.onTransfer?(["id": "stop-held", "direction": "incoming", "state": "finished", "urls": []]); drain()
precondition(events.filter { $0["id"] as? String == "stop-held" && $0["state"] as? String == "finished" }.count == 1)
bridge.releaseNativeTransfer("stop-held"); bridge.startReceiving()
bridge.stopDiscovery(); precondition(transport.discoveryStops == 0)
bridge.stopDiscovery(); bridge.stopReceiving()
precondition(transport.discoveryStops == 1 && transport.receiveStops == 2)
transport.onDevices?([RemoteDeviceInfo(name: "late", type: .phone, id: "late")])
precondition(bridge.discoveredDevices.isEmpty)
precondition(lan.listenStops == 0 && lan.discoveryStops == 0)
let unavailable = AQNearbyBridge(testP2P: nil)
unavailable.startReceiving(); unavailable.startDiscovery(); unavailable.send(to: "peer", text: "x", identifier: "no-sdk")
precondition(lan.listenStarts == 0 && lan.discoveryStarts == 0 && lan.starts == 0)
NotificationCenter.default.removeObserver(observation)
print("P2P exclusive routing / fail-closed / terminal dedup PASS")
