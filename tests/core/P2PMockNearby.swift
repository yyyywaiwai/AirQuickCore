import Foundation
public typealias EndpointID = String
public typealias PayloadID = Int64
public enum Medium: Hashable { case ble, wifiLAN, wifiHotspot }
public enum Strategy { case pointToPoint }
public enum ConnectionState { case connecting, connected, disconnected, rejected }
public enum TransferUpdate { case success, canceled, failure, progress(Progress) }
public final class CancellationToken { public var cancellations = 0; public init() {} ; public func cancel() { cancellations += 1 } }
public protocol AdvertiserDelegate: AnyObject {
    func advertiser(_ advertiser: Advertiser, didReceiveConnectionRequestFrom endpointID: EndpointID, with context: Data, connectionRequestHandler: @escaping (Bool) -> Void)
    func advertiser(_ advertiser: Advertiser, didReceiveConnectionRequestFrom endpointID: EndpointID, with context: Data, epoch: UInt64, connectionRequestHandler: @escaping (Bool) -> Void)
}
public protocol DiscovererDelegate: AnyObject { func discoverer(_ discoverer: Discoverer, didFind endpointID: EndpointID, with context: Data); func discoverer(_ discoverer: Discoverer, didLose endpointID: EndpointID) }
public protocol ConnectionManagerDelegate: AnyObject {
    func connectionManager(_ manager: ConnectionManager, didReceive verificationCode: String, rawAuthenticationToken: Data, from endpointID: EndpointID, verificationHandler: @escaping (Bool) -> Void)
    func connectionManager(_ manager: ConnectionManager, didChangeTo state: ConnectionState, for endpointID: EndpointID)
    func connectionManager(_ manager: ConnectionManager, didReceive verificationCode: String, rawAuthenticationToken: Data, from endpointID: EndpointID, epoch: UInt64, verificationHandler: @escaping (Bool) -> Void)
    func connectionManager(_ manager: ConnectionManager, didChangeTo state: ConnectionState, for endpointID: EndpointID, epoch: UInt64)
    func connectionManager(_ manager: ConnectionManager, didReceive data: Data, withID payloadID: PayloadID, from endpointID: EndpointID, epoch: UInt64)
    func connectionManager(_ manager: ConnectionManager, didReceive stream: InputStream, withID payloadID: PayloadID, from endpointID: EndpointID, cancellationToken token: CancellationToken, epoch: UInt64)
    func connectionManager(_ manager: ConnectionManager, didStartReceivingResourceWithID payloadID: PayloadID, from endpointID: EndpointID, at localURL: URL, withName name: String, cancellationToken token: CancellationToken, epoch: UInt64)
    func connectionManager(_ manager: ConnectionManager, didReceiveTransferUpdate update: TransferUpdate, from endpointID: EndpointID, forPayload payloadID: PayloadID, epoch: UInt64)
    func connectionManager(_ manager: ConnectionManager, didReceive data: Data, withID payloadID: PayloadID, from endpointID: EndpointID)
    func connectionManager(_ manager: ConnectionManager, didReceive stream: InputStream, withID payloadID: PayloadID, from endpointID: EndpointID, cancellationToken token: CancellationToken)
    func connectionManager(_ manager: ConnectionManager, didStartReceivingResourceWithID payloadID: PayloadID, from endpointID: EndpointID, at localURL: URL, withName name: String, cancellationToken token: CancellationToken)
    func connectionManager(_ manager: ConnectionManager, didReceiveTransferUpdate update: TransferUpdate, from endpointID: EndpointID, forPayload payloadID: PayloadID)
}
public final class IncomingPayloadLease {
    private let manager: ConnectionManager
    private var revoked = false
    fileprivate init(_ manager: ConnectionManager) { self.manager = manager }
    public func verifyCommitted(id: Int64) -> Bool { !revoked && manager.aqVerifyResult }
    public func writeApprovedBytes(id: Int64, data: Data) -> Bool { !revoked && manager.aqWriteResult }
    public func consumeApprovedURL(id: Int64, size: Int64) -> Bool { !revoked && manager.aqURLResult }
    public func acknowledgePublished(ids: [Int64]) -> Bool { !revoked && manager.aqPublishResult }
    public func revoke() { revoked = true }
    deinit { revoke() }
}
public final class ConnectionManager {
    public static var latest: ConnectionManager?
    public static var gateEnabledDefault = false
    public static func aqSuppressDetailedLogs() {}
    public static var experimentalL2capEnableCount = 0
    public static func aqEnableExperimentalL2capAdvertisementFetch() { experimentalL2capEnableCount += 1 }
    public weak var delegate: ConnectionManagerDelegate?
    public var experimentalQuickShare = false
    public var aqIngressGateEnabled = false
    public var aqRegisterResult = false, aqWriteResult = false, aqVerifyResult = false, aqURLResult = false, aqPublishResult = false
    public var aqRetainResult = true
    private var aqRegistration: (String, UInt64)?
    private var aqRetained = false
    public var aqRegisteredItems: [[String: Any]] = []; public var aqRevocations = 0
    public func aqRegisterIncoming(endpoint: String, epoch: UInt64, directoryFD: Int32, directoryPath: String, items: [[String: Any]]) -> Bool { aqRegisteredItems = items; if aqRegisterResult { aqRegistration = (endpoint, epoch); aqRetained = false }; return aqRegisterResult }
    public func aqRetainIncoming(endpoint: String, epoch: UInt64) -> IncomingPayloadLease? {
        guard aqRetainResult, !aqRetained, !endpoint.isEmpty, epoch != 0, aqRegistration?.0 == endpoint, aqRegistration?.1 == epoch else { return nil }
        aqRetained = true; return IncomingPayloadLease(self)
    }
    public func aqRevokeIncoming(endpoint: String, epoch: UInt64) { aqRevocations += 1 }
    public func aqWriteApprovedBytes(endpoint: String, epoch: UInt64, payloadID: Int64, data: Data) -> Bool { aqWriteResult }
    public func aqConsumeApprovedURL(endpoint: String, epoch: UInt64, payloadID: Int64, size: Int64) -> Bool { aqURLResult }
    public func aqVerifyCommitted(endpoint: String, epoch: UInt64, payloadID: Int64) -> Bool { aqVerifyResult }
    public func aqAcknowledgePublished(endpoint: String, epoch: UInt64, payloadIDs: [Int64]) -> Bool { aqPublishResult }
    public var sent: [(Data, Int64)] = [], disconnected = 0, requests = 0, discoveryStarts = 0, discoveryStops = 0
    public var advertisingInfos: [Data] = [], requestInfos: [Data] = [], advertisingStops = 0
    public var freshAdvertisingIDs: [Bool] = []
    public var advertisingMediums: [Set<Medium>] = [], discoveryMediums: [Set<Medium>] = [], requestMediums: [Set<Medium>] = []
    public var advertisingStartCallbacks: [(Error?) -> Void] = [], advertisingStopCallbacks: [(Error?) -> Void] = []
    public var deferAdvertisingStop = false
    public var deferDiscoveryStart = false
    public var discoveryStartCallbacks: [(Error?) -> Void] = []
    public var aqSentEpochs: [UInt64] = [], aqCancelled: [(UInt64, Int64)] = [], aqDisconnectEpochs: [UInt64] = []
    public var requestIDs: [UUID] = [], requestTerminators: [UUID: (UUID) -> Void] = [:], cancelledRequests: [UUID] = []
    public var rejectRequestImmediately = false
    public var requestCompletions: [UUID: (Error?) -> Void] = [:]
    public func terminateRequest(_ id: UUID) { let callback = requestTerminators.removeValue(forKey: id); callback?(id) }
    public func aqSend(_ data: Data, endpoint: EndpointID, epoch: UInt64, id: PayloadID, completion: ((Error?) -> Void)? = nil) { aqSentEpochs.append(epoch); sent.append((data, id)); completion?(nil) }
    public func aqSendResource(at: URL, withName: String, endpoint: EndpointID, epoch: UInt64, id: PayloadID, completion: ((Error?) -> Void)? = nil) { aqSentEpochs.append(epoch); completion?(nil) }
    public func aqCancelOutgoing(endpoint: EndpointID, epoch: UInt64, payloadID: PayloadID, completion: ((Error?) -> Void)? = nil) { aqCancelled.append((epoch, payloadID)); completion?(nil) }
    public func aqDisconnect(endpoint: EndpointID, epoch: UInt64, completion: ((Error?) -> Void)? = nil) { aqDisconnectEpochs.append(epoch); disconnected += 1; completion?(nil) }
    public init(serviceID: String, strategy: Strategy, queue: DispatchQueue) { aqIngressGateEnabled = Self.gateEnabledDefault; Self.latest = self }
    public func send(_ data: Data, to: [EndpointID], id: PayloadID?, completionHandler: ((Error?) -> Void)? = nil) -> CancellationToken { sent.append((data,id!)); completionHandler?(nil); return CancellationToken() }
    public func sendResource(at: URL, withName: String, to: [EndpointID], id: PayloadID?, completionHandler: ((Error?) -> Void)? = nil) -> CancellationToken { completionHandler?(nil); return CancellationToken() }
    public func disconnect(from: EndpointID) { disconnected += 1 }
}
public final class Advertiser {
    public weak var delegate: AdvertiserDelegate?
    private let manager: ConnectionManager
    public init(connectionManager: ConnectionManager) { manager = connectionManager }
    public func startAdvertising(using: Data, mediums: Set<Medium>, forceNewEndpointID: Bool = false, completionHandler: ((Error?) -> Void)? = nil) {
        manager.freshAdvertisingIDs.append(forceNewEndpointID)
        manager.advertisingInfos.append(using); manager.advertisingMediums.append(mediums)
        if let completionHandler { manager.advertisingStartCallbacks.append(completionHandler) }
    }
    public func stopAdvertising(completionHandler: ((Error?) -> Void)? = nil) {
        manager.advertisingStops += 1
        if let completionHandler {
            if manager.deferAdvertisingStop { manager.advertisingStopCallbacks.append(completionHandler) }
            else { completionHandler(nil) }
        }
    }
}
public final class Discoverer {
    public weak var delegate: DiscovererDelegate?
    private let manager: ConnectionManager
    public init(connectionManager: ConnectionManager) { manager = connectionManager }
    public func startDiscovery(mediums: Set<Medium>, completionHandler: ((Error?) -> Void)? = nil) {
        manager.discoveryStarts += 1; manager.discoveryMediums.append(mediums)
        if manager.deferDiscoveryStart { if let completionHandler { manager.discoveryStartCallbacks.append(completionHandler) } }
        else { completionHandler?(nil) }
    }
    public func stopDiscovery() { manager.discoveryStops += 1 }
    public func requestConnection(to: EndpointID, using: Data, mediums: Set<Medium>, completionHandler: ((Error?) -> Void)? = nil) { manager.requests += 1; manager.requestMediums.append(mediums); completionHandler?(nil) }
    public func aqRequestConnection(to: EndpointID, using: Data, mediums: Set<Medium>, requestID: UUID, onTerminated: @escaping (UUID) -> Void, completion: ((Error?) -> Void)? = nil) {
        manager.requests += 1; manager.requestIDs.append(requestID); manager.requestInfos.append(using); manager.requestMediums.append(mediums)
        if let completion { manager.requestCompletions[requestID] = completion }
        if manager.rejectRequestImmediately { completion?(NSError(domain: "mock", code: 1)); onTerminated(requestID); return }
        manager.requestTerminators[requestID] = onTerminated; completion?(nil)
    }
    public func aqCancelRequest(endpoint: EndpointID, requestID: UUID) { manager.cancelledRequests.append(requestID) }
}
