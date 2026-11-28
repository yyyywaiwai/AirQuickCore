import Foundation
import NearbyCoreAdapter
public enum Strategy { case pointToPoint; var objc:Int { 0 } }
public enum ConnectionState { case connecting, connected, rejected, disconnected }
final class Sink: ConnectionManagerDelegate {
 var byteEpochs:[UInt64]=[], progressEpochs:[UInt64]=[]
 func connectionManager(_ m:ConnectionManager,didReceive data:Data,withID id:PayloadID,from e:EndpointID) { fatalError("old callback unexpectedly called") }
 func connectionManager(_ m:ConnectionManager,didReceive data:Data,withID id:PayloadID,from e:EndpointID,epoch:UInt64) { byteEpochs.append(epoch) }
 func connectionManager(_ m:ConnectionManager,didReceive stream:InputStream,withID id:PayloadID,from e:EndpointID,cancellationToken:CancellationToken) {}
 func connectionManager(_ m:ConnectionManager,didStartReceivingResourceWithID id:PayloadID,from e:EndpointID,at:URL,withName:String,cancellationToken:CancellationToken) {}
 func connectionManager(_ m:ConnectionManager,didReceiveTransferUpdate update:TransferUpdate,from e:EndpointID,forPayload id:PayloadID) { fatalError("old progress unexpectedly called") }
 func connectionManager(_ m:ConnectionManager,didReceiveTransferUpdate update:TransferUpdate,from e:EndpointID,forPayload id:PayloadID,epoch:UInt64) { progressEpochs.append(epoch) }
 func connectionManager(_ m:ConnectionManager,didChangeTo state:ConnectionState,for e:EndpointID) {}
}
let q=DispatchQueue(label:"epoch-fixture"), manager=ConnectionManager(serviceID:"test",strategy:.pointToPoint,queue:q), sink=Sink()
manager.delegate=sink
manager.noteEpoch(11,endpoint:"peer")
manager.receivedPayload(GNCBytesPayload(data:Data([1]),identifier:5),fromEndpoint:"peer",epoch:11)
q.sync {}
manager.noteEpoch(22,endpoint:"peer")
manager.receivedPayload(GNCBytesPayload(data:Data([2]),identifier:5),fromEndpoint:"peer",epoch:11)
manager.receivedProgressUpdate(forPayload:5,with:.success,fromEndpoint:"peer",bytesTransfered:1,totalBytes:1,epoch:11)
manager.receivedPayload(GNCBytesPayload(data:Data([3]),identifier:5),fromEndpoint:"peer",epoch:22)
manager.receivedProgressUpdate(forPayload:5,with:.success,fromEndpoint:"peer",bytesTransfered:1,totalBytes:1,epoch:11)
manager.receivedProgressUpdate(forPayload:5,with:.success,fromEndpoint:"peer",bytesTransfered:1,totalBytes:1,epoch:22)
q.sync {}
precondition(sink.byteEpochs == [11,22] && sink.progressEpochs == [22])
precondition(!manager.noteEpoch(11,endpoint:"peer"))
manager.forgetEpoch(11,endpoint:"peer")
precondition(manager.isCurrentEpoch(22,endpoint:"peer"))
manager.forgetEpoch(22,endpoint:"peer")
precondition(!manager.isCurrentEpoch(22,endpoint:"peer") && !manager.noteEpoch(11,endpoint:"peer") && !manager.aqIngressGateEnabled)
print("real ConnectionManager stale epoch + payload reuse + progress + fail-closed wrapper PASS (mock SDK)")
final class LegacySink: ConnectionManagerDelegate {
 var count = 0
 func connectionManager(_ m:ConnectionManager,didReceive data:Data,withID id:PayloadID,from e:EndpointID) { count += 1 }
 func connectionManager(_ m:ConnectionManager,didReceive stream:InputStream,withID id:PayloadID,from e:EndpointID,cancellationToken:CancellationToken) {}
 func connectionManager(_ m:ConnectionManager,didStartReceivingResourceWithID id:PayloadID,from e:EndpointID,at:URL,withName:String,cancellationToken:CancellationToken) {}
 func connectionManager(_ m:ConnectionManager,didReceiveTransferUpdate update:TransferUpdate,from e:EndpointID,forPayload id:PayloadID) { count += 1 }
 func connectionManager(_ m:ConnectionManager,didChangeTo state:ConnectionState,for e:EndpointID) {}
}
let q2=DispatchQueue(label:"legacy-fixture"), oldManager=ConnectionManager(serviceID:"test",strategy:.pointToPoint,queue:q2), legacy=LegacySink()
oldManager.delegate=legacy
oldManager.noteEpoch(0,endpoint:"old-peer")
oldManager.receivedPayload(GNCBytesPayload(data:Data([1]),identifier:10),fromEndpoint:"old-peer",epoch:0)
oldManager.receivedProgressUpdate(forPayload:10,with:.success,fromEndpoint:"old-peer",bytesTransfered:1,totalBytes:1,epoch:0)
q2.sync {}
precondition(legacy.count == 2)
oldManager.noteEpoch(7,endpoint:"new-peer")
_ = oldManager.send(Data([9]),to:["new-peer"],id:19)
oldManager.receivedProgressUpdate(forPayload:19,with:.success,fromEndpoint:"new-peer",bytesTransfered:1,totalBytes:1,epoch:7)
q2.sync {}
precondition(legacy.count == 3)
print("legacy delegate fallback + sender origin progress PASS (mock SDK)")

oldManager.experimentalQuickShare = true
oldManager.respondToConnection(endpoint:"new-peer",epoch:7,accept:true)
oldManager.respondToConnection(endpoint:"new-peer",epoch:7,accept:false)
oldManager.aqDisconnect(endpoint:"new-peer",epoch:7)
precondition(GNCCoreAdapter.shared.controls.map(\.0) == ["accept","reject","disconnect"])
precondition(GNCCoreAdapter.shared.controls.map(\.1) == [7,7,7])
print("epoch-bound control Swift routing PASS (mock SDK; C++ leaf separately tested)")

oldManager.aqSend(Data([1]),endpoint:"new-peer",epoch:7,id:42)
oldManager.aqCancelOutgoing(endpoint:"new-peer",epoch:7,payloadID:42)
precondition(GNCCoreAdapter.shared.controls.suffix(2).map(\.0) == ["send","cancel"])
precondition(GNCCoreAdapter.shared.controls.suffix(2).map(\.1) == [7,7])
print("epoch-bound send/cancel Swift routing PASS (mock SDK)")

final class RequestSink: ConnectionManagerDelegate {
 var connecting = 0
 func connectionManager(_ m:ConnectionManager,didReceive data:Data,withID id:PayloadID,from e:EndpointID) {}
 func connectionManager(_ m:ConnectionManager,didReceive stream:InputStream,withID id:PayloadID,from e:EndpointID,cancellationToken:CancellationToken) {}
 func connectionManager(_ m:ConnectionManager,didStartReceivingResourceWithID id:PayloadID,from e:EndpointID,at:URL,withName:String,cancellationToken:CancellationToken) {}
 func connectionManager(_ m:ConnectionManager,didReceiveTransferUpdate update:TransferUpdate,from e:EndpointID,forPayload id:PayloadID) {}
 func connectionManager(_ m:ConnectionManager,didChangeTo state:ConnectionState,for e:EndpointID) {}
 func connectionManager(_ m:ConnectionManager,didChangeTo state:ConnectionState,for e:EndpointID,epoch:UInt64) { if state == .connecting { connecting += 1 } }
 func connectionManager(_ m:ConnectionManager,didReceive code:String,rawAuthenticationToken:Data,from e:EndpointID,epoch:UInt64,verificationHandler:@escaping (Bool)->Void) { verificationHandler(true) }
}
let q3=DispatchQueue(label:"request-fixture"), requestManager=ConnectionManager(serviceID:"test",strategy:.pointToPoint,queue:q3)
let requestSink=RequestSink(), discoverer=Discoverer(connectionManager:requestManager), id1=UUID(), id2=UUID()
requestManager.delegate=requestSink; requestManager.experimentalQuickShare=true
var terminated:[UUID]=[], overlapErrors=0
discoverer.aqRequestConnection(to:"r",using:Data(),mediums:[.ble],requestID:id1,onTerminated:{terminated.append($0)})
q3.sync {}
let oldListener = GNCCoreAdapter.shared.requestDelegates.last as! InternalConnection
discoverer.aqCancelRequest(endpoint:"r",requestID:id1)
discoverer.aqRequestConnection(to:"r",using:Data(),mediums:[.ble],requestID:id2,onTerminated:{terminated.append($0)},completion:{ if $0 != nil { overlapErrors += 1 } })
q3.sync {}
precondition(overlapErrors==1 && terminated == [id2])
oldListener.connected(toEndpoint:"r",withEndpointInfo:Data(),authenticationToken:"",rawAuthenticationToken:Data(repeating:0,count:32),epoch:10)
q3.sync {}; q3.sync {}
precondition(terminated == [id2,id1] && requestSink.connecting==0)
discoverer.aqRequestConnection(to:"r",using:Data(),mediums:[.ble],requestID:id2,onTerminated:{terminated.append($0)})
q3.sync {}
let newListener = GNCCoreAdapter.shared.requestDelegates.last as! InternalConnection
precondition(oldListener !== newListener)
oldListener.connected(toEndpoint:"r",withEndpointInfo:Data(),authenticationToken:"",rawAuthenticationToken:Data(repeating:0,count:32),epoch:11)
newListener.connected(toEndpoint:"r",withEndpointInfo:Data(),authenticationToken:"",rawAuthenticationToken:Data(repeating:0,count:32),epoch:12)
q3.sync {}; q3.sync {}; q3.sync {}
precondition(requestSink.connecting==1 && requestManager.isCurrentEpoch(12,endpoint:"r") && terminated == [id2,id1])
discoverer.aqCancelRequest(endpoint:"r",requestID:id2)
q3.sync {}; q3.sync {}
precondition(terminated == [id2,id1,id2])
print("actual Discoverer per-request listener, stale initiation and cancel serialization PASS (mock SDK)")
let q4=DispatchQueue(label:"request-timeout-fixture"), timeoutManager=ConnectionManager(serviceID:"test",strategy:.pointToPoint,queue:q4)
var orphan: Discoverer? = Discoverer(connectionManager:timeoutManager)
orphan!.aqCancelDeadline = 0.02
let id3=UUID()
var timeoutTerminated:[UUID]=[]
orphan!.aqRequestConnection(to:"orphan",using:Data(),mediums:[.ble],requestID:id3,onTerminated:{timeoutTerminated.append($0)})
q4.sync {}
let orphanListener = GNCCoreAdapter.shared.requestDelegates.last as! InternalConnection
orphan!.aqCancelRequest(endpoint:"orphan",requestID:id3)
q4.sync {}
Thread.sleep(forTimeInterval:0.08)
q4.sync {}
precondition(timeoutTerminated == [id3])
orphan = nil
let beforeReject = GNCCoreAdapter.shared.controls.count
orphanListener.connected(toEndpoint:"orphan",withEndpointInfo:Data(),authenticationToken:"",rawAuthenticationToken:Data(repeating:0,count:32),epoch:90)
precondition(GNCCoreAdapter.shared.controls.count == beforeReject+1 && GNCCoreAdapter.shared.controls.last!.0 == "reject" && GNCCoreAdapter.shared.controls.last!.1 == 90)
print("abandoned request deadline and owner-deallocated late epoch rejection PASS (mock SDK)")

let q5=DispatchQueue(label:"bound-cancel-timeout"), boundManager=ConnectionManager(serviceID:"test",strategy:.pointToPoint,queue:q5)
let boundDiscoverer=Discoverer(connectionManager:boundManager), boundID=UUID()
boundDiscoverer.aqCancelDeadline=0.02
var boundEnded:[UUID]=[]
boundDiscoverer.aqRequestConnection(to:"bound",using:Data(),mediums:[.ble],requestID:boundID,onTerminated:{boundEnded.append($0)})
q5.sync {}
let boundListener=GNCCoreAdapter.shared.requestDelegates.last as! InternalConnection
boundListener.connected(toEndpoint:"bound",withEndpointInfo:Data(),authenticationToken:"",rawAuthenticationToken:Data(repeating:0,count:32),epoch:110)
q5.sync {}; q5.sync {}
precondition(boundManager.isCurrentEpoch(110,endpoint:"bound"))
GNCCoreAdapter.shared.dropRejectCompletion=true
boundDiscoverer.aqCancelRequest(endpoint:"bound",requestID:boundID)
q5.sync {}; Thread.sleep(forTimeInterval:0.08); q5.sync {}
GNCCoreAdapter.shared.dropRejectCompletion=false
precondition(boundEnded == [boundID] && !boundManager.isCurrentEpoch(110,endpoint:"bound"))
let nextID=UUID()
boundDiscoverer.aqRequestConnection(to:"bound",using:Data(),mediums:[.ble],requestID:nextID,onTerminated:{boundEnded.append($0)})
q5.sync {}
let boundNext=GNCCoreAdapter.shared.requestDelegates.last as! InternalConnection
precondition(boundNext !== boundListener)
boundNext.connected(toEndpoint:"bound",withEndpointInfo:Data(),authenticationToken:"",rawAuthenticationToken:Data(repeating:0,count:32),epoch:111)
q5.sync {}; q5.sync {}
boundListener.disconnected(fromEndpoint:"bound",epoch:110)
q5.sync {}
precondition(boundManager.isCurrentEpoch(111,endpoint:"bound") && boundEnded == [boundID])
print("bound cancellation deadline releases only its epoch; stale callback preserves retry PASS (mock SDK)")
