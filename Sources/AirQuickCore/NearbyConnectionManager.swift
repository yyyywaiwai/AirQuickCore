//
//  NearbyConnectionManager.swift
//  NearDrop
//
//  Created by Grishka on 08.04.2023.
//

import Foundation
import Network

public struct RemoteDeviceInfo{
	public let name:String
	public let type:DeviceType
	public var id:String?
	
	init(name: String, type: DeviceType, id: String? = nil) {
		self.name = name
		self.type = type
		self.id = id
	}
	
	init(info:EndpointInfo, id: String? = nil){
		self.name=info.name!
		self.type=info.deviceType
		self.id=id
	}
	
	public enum DeviceType:Int32{
		case unknown=0
		case phone
		case tablet
		case computer
		
		public static func fromRawValue(value:Int) -> DeviceType{
			switch value {
			case 0:
				return .unknown
			case 1:
				return .phone
			case 2:
				return .tablet
			case 3:
				return .computer
			default:
				return .unknown
			}
		}
	}
}


public enum NearbyError:Error{
	case protocolError(_ message:String)
	case requiredFieldMissing(_ message:String)
	case ukey2
	case inputOutput
	case canceled(reason:CancellationReason)
	
	public enum CancellationReason{
		case userRejected, userCanceled, notEnoughSpace, unsupportedType, timedOut
	}
}

public struct TransferMetadata{
    public enum Kind: String { case files, text, url }
    public let kind: Kind
	public let files:[FileMetadata]
	public let id:String
	public let pinCode:String?
	public let textDescription:String?
	
	init(files: [FileMetadata], id: String, pinCode: String?, textDescription: String?=nil, kind: Kind = .files){
        self.kind = kind
		self.files = files
		self.id = id
		self.pinCode = pinCode
		self.textDescription = textDescription
	}
}

public struct FileMetadata{
	public let name:String
	public let size:Int64
	public let mimeType:String
    public internal(set) var parentFolder: String = ""
}

struct FoundServiceInfo{
	let service:NWBrowser.Result
	let device:RemoteDeviceInfo
}

struct OutgoingTransferInfo{
	let connection:OutboundNearbyConnection
	let delegate:ShareExtensionDelegate
}


public protocol MainAppDelegate{
	func obtainUserConsent(for transfer:TransferMetadata, from device:RemoteDeviceInfo)
	func incomingTransfer(id:String, didFinishWith error:Error?)
    func incomingTransfer(id:String, progress:Double)
}

public protocol ShareExtensionDelegate:AnyObject{
	func addDevice(device:RemoteDeviceInfo)
	func removeDevice(id:String)
	func connectionWasEstablished(pinCode:String)
	func connectionFailed(with error:Error)
	func transferAccepted()
	func transferProgress(progress:Double)
	func transferFinished()
}

public class NearbyConnectionManager : NSObject, NetServiceDelegate, InboundNearbyConnectionDelegate, OutboundNearbyConnectionDelegate{
	
	private var tcpListener:NWListener;
    var completedIncomingURLs: [String: [URL]] = [:]
	public let endpointID:[UInt8]=generateEndpointID()
	private var mdnsService:NetService?
	private var activeConnections:[String:InboundNearbyConnection]=[:]
	private var foundServices:[String:FoundServiceInfo]=[:]
	private var shareExtensionDelegates:[ShareExtensionDelegate]=[]
	private var outgoingTransfers:[String:OutgoingTransferInfo]=[:]
	public var mainAppDelegate:(any MainAppDelegate)?
	private var discoveryRefCount=0
	
	private var browser:NWBrowser?
	
	public static let shared=NearbyConnectionManager()
	
	override init() {
		tcpListener=try! NWListener(using: NWParameters(tls: .none))
		super.init()
	}
	
	public func becomeVisible(){
        do { tcpListener = try NWListener(using: .tcp); startTCPListener() }
        catch { print("AirQuick listener error: \(AQSafeIncomingError(error))") }
    }
    public func becomeInvisible() { mdnsService?.stop(); mdnsService = nil; tcpListener.cancel() }
    public func cancelIncomingTransfer(id: String) {
        guard let connection = activeConnections[id] else { return }
        NearbyConnection.perform { connection.cancel() }
    }
	
	private func startTCPListener(){
		tcpListener.stateUpdateHandler={(state:NWListener.State) in
			if case .ready = state {
				self.initMDNS()
			}
		}
		tcpListener.newConnectionHandler={(connection:NWConnection) in
			let id=UUID().uuidString
			let conn=InboundNearbyConnection(connection: connection, id: id)
			self.activeConnections[id]=conn
			conn.delegate=self
			conn.start()
		}
		tcpListener.start(queue: .main)
	}
	
	private static func generateEndpointID()->[UInt8]{
		var id:[UInt8]=[]
		let alphabet="0123456789abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ".compactMap {UInt8($0.asciiValue!)}
		for _ in 0...3{
			id.append(alphabet[Int.random(in: 0..<alphabet.count)])
		}
		return id
	}
	
	private func initMDNS(){
		let nameBytes:[UInt8]=[
			0x23, // PCP
			endpointID[0], endpointID[1], endpointID[2], endpointID[3],
			0xFC, 0x9F, 0x5E, // Service ID hash
			0, 0
		]
		let name=Data(nameBytes).urlSafeBase64EncodedString()
		let endpointInfo=EndpointInfo(name: AQCurrentHostName(), deviceType: AQCurrentDeviceType())
		
		let port:Int32=Int32(tcpListener.port!.rawValue)
		mdnsService=NetService(domain: "", type: "_FC9F5ED42C8A._tcp.", name: name, port: port)
		mdnsService?.delegate=self
		mdnsService?.setTXTRecord(NetService.data(fromTXTRecord: [
			"n": endpointInfo.serialize().urlSafeBase64EncodedString().data(using: .utf8)!
		]))
		mdnsService?.publish()
	}
	
	func obtainUserConsent(for transfer: TransferMetadata, from device: RemoteDeviceInfo, connection: InboundNearbyConnection) {
		guard let delegate=mainAppDelegate else {return}
		delegate.obtainUserConsent(for: transfer, from: device)
	}
	
	func incomingTransferProgress(connection: InboundNearbyConnection, progress: Double) {
        mainAppDelegate?.incomingTransfer(id: connection.id, progress: progress)
    }

	func connectionWasTerminated(connection:InboundNearbyConnection, error:Error?){
        activeConnections.removeValue(forKey: connection.id)
        guard let delegate=mainAppDelegate else {return}
        if error == nil { completedIncomingURLs[connection.id] = connection.completedURLs }
		delegate.incomingTransfer(id: connection.id, didFinishWith: error)
	}
	
	public func submitUserConsent(transferID:String, accept:Bool, destination:URL? = nil){
		guard let conn=activeConnections[transferID] else {return}
		NearbyConnection.perform {
            if let destination = destination { conn.destinationDirectory = destination }
            conn.submitUserConsent(accepted: accept)
        }
	}
	
	public func startDeviceDiscovery(){
		if discoveryRefCount==0{
			foundServices.removeAll()
			if browser==nil{
				browser=NWBrowser(for: .bonjourWithTXTRecord(type: "_FC9F5ED42C8A._tcp.", domain: nil), using: .tcp)
				browser?.browseResultsChangedHandler={newResults, changes in
					for change in changes{
						switch change{
						case let .added(res):
							self.maybeAddFoundDevice(service: res)
						case let .removed(res):
							self.maybeRemoveFoundDevice(service: res)
						default:
							break
						}
					}
				}
			}
			browser?.start(queue: .main)
		}
		discoveryRefCount+=1
	}
	
	public func stopDeviceDiscovery(){
		discoveryRefCount-=1
		assert(discoveryRefCount>=0)
		if discoveryRefCount==0{
			browser?.cancel()
			browser=nil
		}
	}
	
	public func addShareExtensionDelegate(_ delegate:ShareExtensionDelegate){
		shareExtensionDelegates.append(delegate)
		for service in foundServices.values{
			delegate.addDevice(device: service.device)
		}
	}
	
	public func cancelOutgoingTransfer(id:String){
		guard let transfer=outgoingTransfers.removeValue(forKey: id) else {return}
		NearbyConnection.perform { transfer.connection.cancel() }
	}
	
	private func endpointID(for service:NWBrowser.Result)->String?{
		guard case let NWEndpoint.service(name: serviceName, type: _, domain: _, interface: _)=service.endpoint else {return nil}
		guard let nameData=Data.dataFromUrlSafeBase64(serviceName) else {return nil}
		guard nameData.count>=10 else {return nil}
		let pcp=nameData[0]
		guard pcp==0x23 else {return nil}
		guard let endpointID=String(data: nameData.subdata(in: 1..<5), encoding: .ascii) else { return nil }
		let serviceIDHash=nameData.subdata(in: 5..<8)
		guard serviceIDHash==Data([0xFC, 0x9F, 0x5E]) else {return nil}
		return endpointID
	}
	
	private func maybeAddFoundDevice(service:NWBrowser.Result){
		for interface in service.interfaces{
			if case .loopback=interface.type{
				#if DEBUG
				print("ignoring localhost service")
				#endif
				return
			}
		}
		guard let endpointID=endpointID(for: service), endpointID != String(bytes: self.endpointID, encoding: .ascii) else {return}
		
		guard case let NWBrowser.Result.Metadata.bonjour(txtRecord)=service.metadata else {return}
		guard let endpointInfoEncoded=txtRecord.dictionary["n"] else {return}
		guard let endpointInfoSerialized=Data.dataFromUrlSafeBase64(endpointInfoEncoded) else {return}
		guard let endpointInfo=EndpointInfo(data: endpointInfoSerialized), endpointInfo.name != nil else {return}
		let deviceInfo=RemoteDeviceInfo(info: endpointInfo, id: endpointID)
		foundServices[endpointID]=FoundServiceInfo(service: service, device: deviceInfo)
		for delegate in shareExtensionDelegates{
			delegate.addDevice(device: deviceInfo)
		}
	}
	
	private func maybeRemoveFoundDevice(service:NWBrowser.Result){
		guard let endpointID=endpointID(for: service) else {return}
		guard let _=foundServices.removeValue(forKey: endpointID) else {return}
		for delegate in shareExtensionDelegates {
			delegate.removeDevice(id: endpointID)
		}
	}
	
    func startOutgoingTransfer(deviceID: String, delegate: ShareExtensionDelegate, content: AQOutgoingContent) {
        guard content.isValid else {
            delegate.connectionFailed(with: NearbyError.protocolError("Unsupported outgoing content"))
            return
        }
		guard let info=foundServices[deviceID], outgoingTransfers[deviceID] == nil else {
            delegate.connectionFailed(with: NearbyError.protocolError("Device unavailable or already transferring"))
            return
        }
		let tcp=NWProtocolTCP.Options.init()
		tcp.noDelay=true
		let nwconn=NWConnection(to: info.service.endpoint, using: NWParameters(tls: .none, tcp: tcp))
		let conn=OutboundNearbyConnection(connection: nwconn, id: deviceID, content: content)
		conn.delegate=self
		let transfer=OutgoingTransferInfo(connection: conn, delegate: delegate)
		outgoingTransfers[deviceID]=transfer
		conn.start()
	}
	
    func outboundConnectionWasEstablished(connection: OutboundNearbyConnection) {
        DispatchQueue.main.async {
            guard let transfer = self.outgoingTransfers[connection.id], transfer.connection === connection, let pin = connection.pinCode else { return }
            transfer.delegate.connectionWasEstablished(pinCode: pin)
        }
    }
    func outboundConnectionTransferAccepted(connection: OutboundNearbyConnection) {
        DispatchQueue.main.async {
            guard let transfer = self.outgoingTransfers[connection.id], transfer.connection === connection else { return }
            transfer.delegate.transferAccepted()
        }
    }
    func outboundConnection(connection: OutboundNearbyConnection, transferProgress: Double) {
        DispatchQueue.main.async {
            guard let transfer = self.outgoingTransfers[connection.id], transfer.connection === connection else { return }
            transfer.delegate.transferProgress(progress: transferProgress)
        }
    }
    func outboundConnection(connection: OutboundNearbyConnection, failedWithError: Error) {
        DispatchQueue.main.async {
            guard let transfer = self.outgoingTransfers[connection.id], transfer.connection === connection else { return }
            self.outgoingTransfers.removeValue(forKey: connection.id)
            transfer.delegate.connectionFailed(with: failedWithError)
        }
    }
    func outboundConnectionTransferFinished(connection: OutboundNearbyConnection) {
        DispatchQueue.main.async {
            guard let transfer = self.outgoingTransfers[connection.id], transfer.connection === connection else { return }
            self.outgoingTransfers.removeValue(forKey: connection.id)
            transfer.delegate.transferFinished()
        }
    }
}
