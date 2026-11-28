@_exported import Foundation
public protocol GNCPayloadDelegate: AnyObject {}
public protocol GNCConnectionDelegate: AnyObject {}
public protocol GNCDiscoveryDelegate: AnyObject {}
public enum GNCStatus { case success, error }
public struct GNCSupportedMediums {
 public init(bluetooth:Bool,ble:Bool,webRTC:Bool,wifiLAN:Bool,wifiAware:Bool,wifiHotspot:Bool,wifiDirect:Bool,awdl:Bool) {}
}
public class GNCConnectionOptions { public init() {}; public var autoUpgradeBandwidth=true; public var mediums:GNCSupportedMediums? }
public class GNCDiscoveryOptions { public init(strategy:Int) {}; public var fastAdvertisementServiceUUID:String?; public var mediums:GNCSupportedMediums? }

public enum GNCPayloadStatus { case success, failure, canceled, inProgress }
open class GNCPayload { public var identifier: Int64; public init(_ id:Int64) { identifier=id }; public static func generateID()->Int64 { 99 } }
public class GNCBytesPayload: GNCPayload { public let data:Data; public init(data:Data,identifier:Int64=99) { self.data=data; super.init(identifier) } }
public class GNCStreamPayload: GNCPayload { public let stream:InputStream; public init(stream:InputStream,identifier:Int64=99) { self.stream=stream; super.init(identifier) } }
public class GNCFilePayload: GNCPayload { public let fileURL:URL; public let parentFolder:String; public let fileName:String; public init(fileURL:URL,parentFolder:String,fileName:String,identifier:Int64=99) { self.fileURL=fileURL; self.parentFolder=parentFolder; self.fileName=fileName; super.init(identifier) } }
public enum GNCFlags { public static var enableBLEV2=false; public static var wifiAwareEnabled=false }
public final class GNCIncomingPayloadLease {
 public func verifyCommitted(id:Int64)->Bool {false}
 public func writeApprovedBytes(id:Int64,data:Data)->Bool {false}
 public func consumeApprovedURL(id:Int64,size:Int64)->Bool {false}
 public func acknowledgePublished(ids:[NSNumber])->Bool {false}
 public func revoke() {}
}
public final class GNCCoreAdapter {
 public var dropRejectCompletion = false
 public var controls:[(String,UInt64)] = []
 public var requestDelegates:[GNCConnectionDelegate] = []
 public var requestCompletions:[((Error?)->Void)?] = []
 public static let shared=GNCCoreAdapter(); public static func aqSuppressDetailedLogs() {} ; public static func aqEnableExperimentalL2capAdvertisementFetch() {}
 public func aqIngressGateEnabled()->Bool { false }; public func aqConnectionEpoch(endpoint:String)->UInt64 {0}
 public func aqRegisterIncoming(endpoint:String,epoch:UInt64,directoryFD:Int32,directoryPath:String,items:[[String:Any]])->Bool {false}
 public func aqRetainIncoming(endpoint:String,epoch:UInt64)->GNCIncomingPayloadLease? {nil}
 public func aqRevokeIncoming(endpoint:String,epoch:UInt64) {}; public func aqWriteApprovedBytes(endpoint:String,epoch:UInt64,payloadID:Int64,data:Data)->Bool {false}
 public func aqAcknowledgePublished(endpoint:String,epoch:UInt64,payloadIDs:[NSNumber])->Bool {false}
 public func aqConsumeApprovedURL(endpoint:String,epoch:UInt64,payloadID:Int64,size:Int64)->Bool {false}; public func aqVerifyCommitted(endpoint:String,epoch:UInt64,payloadID:Int64)->Bool {false}
 public func aqSend(payload:GNCPayload,endpoint:String,epoch:UInt64,completion:((Error?)->Void)?) {controls.append(("send",epoch));completion?(nil)}
 public func aqCancelOutgoing(endpoint:String,epoch:UInt64,payloadID:Int64,completion:((Error?)->Void)?) {controls.append(("cancel",epoch));completion?(nil)}
 public func aqAcceptConnection(endpoint:String,epoch:UInt64,delegate:GNCPayloadDelegate?,completion:((Error?)->Void)?) {controls.append(("accept",epoch));completion?(nil)}
 public func aqRejectConnection(endpoint:String,epoch:UInt64,completion:((Error?)->Void)?) {controls.append(("reject",epoch)); if !dropRejectCompletion { completion?(nil) }}
 public func aqDisconnect(endpoint:String,epoch:UInt64,completion:((Error?)->Void)?) {controls.append(("disconnect",epoch));completion?(nil)}
 public func acceptConnectionRequest(fromEndpoint:String,delegate:GNCPayloadDelegate?,withCompletionHandler:((Error?)->Void)?) {}
 public func rejectConnectionRequest(fromEndpoint:String,withCompletionHandler:((Error?)->Void)?) {}
 public func requestConnection(toEndpoint:String,endpointInfo:Data,options:GNCConnectionOptions,delegate:GNCConnectionDelegate?,withCompletionHandler:((Error?)->Void)?) { if let d=delegate { requestDelegates.append(d) }; requestCompletions.append(withCompletionHandler) }
 public func startDiscovery(asService:String,options:GNCDiscoveryOptions,delegate:GNCDiscoveryDelegate?,withCompletionHandler:((Error?)->Void)?) {}
 public func stopDiscovery(completionHandler:((Error?)->Void)?) {}
 public func send(_ payload:GNCPayload,toEndpoints:[String],withCompletionHandler:((Error?)->Void)?) {}
 public func disconnect(fromEndpoint:String,withCompletionHandler:((Error?)->Void)?) {}
 public func cancelPayload(_ id:Int64,withCompletionHandler:((Error?)->Void)?) {}
}
