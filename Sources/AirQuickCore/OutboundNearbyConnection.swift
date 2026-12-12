//
//  OutboundNearbyConnection.swift
//  NearbyShare
//
//  Created by Grishka on 23.09.2023.
//

import Foundation
import Network
import CryptoKit
import CommonCrypto
import UniformTypeIdentifiers

import SwiftECC
import BigInt
import os

private let outboundCoreLog = OSLog(subsystem: "dev.airquick.core", category: "outbound")
private func aqOutboundLog(_ format: String, _ args: CVarArg...) {
    let message = String(format: format, arguments: args)
    #if os(iOS)
    os_log("%{public}@", log: outboundCoreLog, type: .default, message)
    #else
    NSLog("%@", message)
    #endif
}

class OutboundNearbyConnection:NearbyConnection{
	private var currentState:State = .initial
    private let content: AQOutgoingContent
    private let textPayload: AQOutgoingTextPayload?
	private var ukeyClientFinishMsgData:Data?
	private var queue:[OutgoingFileTransfer]=[]
	private var currentTransfer:OutgoingFileTransfer?
	public var delegate:OutboundNearbyConnectionDelegate?
	private var totalBytesToSend:Int64=0
	private var totalBytesSent:Int64=0
	private var cancelled:Bool=false
    private var delivery = AQOutboundDelivery()
    private var peerClosed = false
    private var peerCloseTimer: DispatchWorkItem?
    internal var peerCloseTimeoutSeconds: Double = 60
	private var textPayloadID:Int64=0
	
	enum State{
		case initial, sentUkeyClientInit, sentUkeyClientFinish, sentPairedKeyEncryption, sentPairedKeyResult, sentIntroduction, sendingFiles
	}
	
    init(connection: NWConnection, id: String, content: AQOutgoingContent) {
        self.content = content
        self.textPayload = content.textPayload
        super.init(connection: connection, id: id)
        if textPayload != nil {
            textPayloadID = Int64.random(in: Int64.min...Int64.max)
            delivery.addPayload(textPayloadID)
        }
    }


	deinit {
		if let transfer=currentTransfer, let handle=transfer.handle{
			try? handle.close()
		}
		for transfer in queue{
			if let handle=transfer.handle{
				try? handle.close()
			}
		}
	}
	
	public func cancel(){
        guard !delivery.terminal else { return }
		cancelled=true
        lastError = NearbyError.canceled(reason: .userCanceled)
		if encryptionDone{
			var cancel=Sharing_Nearby_Frame()
			cancel.version = .v1
			cancel.v1=Sharing_Nearby_V1Frame()
			cancel.v1.type = .cancel
			try? sendTransferSetupFrame(cancel)
		}
		try? sendDisconnectionAndDisconnect()
	}
	
	override func connectionReady() {
		super.connectionReady()
		do{
			try sendConnectionRequest()
			try sendUkey2ClientInit()
		}catch{
			lastError=error
			protocolError()
		}
	}
	
	override func isServer() -> Bool {
		return false
	}
	
	override func processReceivedFrame(frameData: Data) {
		do{
			switch currentState {
			case .initial:
				protocolError()
			case .sentUkeyClientInit:
				try processUkey2ServerInit(frame: try Securegcm_Ukey2Message(serializedData: frameData), raw: frameData)
			case .sentUkeyClientFinish:
				try processConnectionResponse(frame: try Location_Nearby_Connections_OfflineFrame(serializedData: frameData))
			default:
				let smsg=try Securemessage_SecureMessage(serializedData: frameData)
				try decryptAndProcessReceivedSecureMessage(smsg)
			}
		}catch{
			if case NearbyError.ukey2=error{
			}else if currentState == .sentUkeyClientInit{
				sendUkey2Alert(type: .badMessage)
			}
			lastError=error
			protocolError()
		}
	}
	
	override func processTransferSetupFrame(_ frame: Sharing_Nearby_Frame) throws {
		if frame.hasV1 && frame.v1.hasType, case .cancel = frame.v1.type {
			print("Transfer canceled")
            lastError = NearbyError.canceled(reason: .userCanceled)
			try sendDisconnectionAndDisconnect()
			return
		}
		switch currentState{
		case .sentPairedKeyEncryption:
			try processPairedKeyEncryption(frame: frame)
		case .sentPairedKeyResult:
			try processPairedKeyResult(frame: frame)
		case .sentIntroduction:
			try processConsent(frame: frame)
		case .sendingFiles:
			break
		default:
			throw NearbyError.protocolError("Unexpected state \(currentState)")
		}
	}
	
    override func peerClosedCleanly() {
        peerClosed = true
        aqOutboundLog("AirQuick: outbound remoteclose=1")
    }
    override func processPayloadAcknowledgment(id: Int64) throws {
        let ack = delivery.acknowledge(id)
        let status = ack == .matched ? 1 : ack == .duplicate ? 2 : 0
        aqOutboundLog("AirQuick: outbound ackreceived=%d", status)
    }
    override func handleConnectionClosure() {
        super.handleConnectionClosure()
        peerCloseTimer?.cancel(); peerCloseTimer = nil
        if let transfer = currentTransfer { try? transfer.handle?.close() }
        currentTransfer = nil
        for transfer in queue { try? transfer.handle?.close() }
        queue.removeAll()
        guard let success = delivery.finish(cleanPeerClose: peerClosed, hasError: lastError != nil || cancelled) else { return }
        let terminalCategory: Int
        if success { terminalCategory = 1 }
        else if case NearbyError.canceled(reason: .timedOut)? = lastError { terminalCategory = 2 }
        else if case NearbyError.canceled(reason: .userCanceled)? = lastError { terminalCategory = 3 }
        else { terminalCategory = 0 }
        aqOutboundLog("AirQuick: outbound terminalcategory=%d", terminalCategory)
        if success { delegate?.outboundConnectionTransferFinished(connection: self) }
        else { delegate?.outboundConnection(connection: self, failedWithError: lastError ?? NearbyError.protocolError("Connection closed before transfer completed")) }
    }
    internal func localWritesComplete() {
        guard delivery.localWritesComplete() else { return }
        aqOutboundLog("AirQuick: outbound localwritecomplete=1")
        // Google Sharing waits 60 seconds after local completion for peer disconnect.
        peerCloseTimer = NearbyConnection.performAfter(seconds: peerCloseTimeoutSeconds) { [weak self] in
            guard let self = self, self.delivery.waiting, !self.delivery.terminal else { return }
            self.lastError = NearbyError.canceled(reason: .timedOut)
            self.disconnect()
        }
    }
    override func protocolError() {
        if lastError == nil { lastError = NearbyError.protocolError("Protocol error") }
        super.protocolError()
    }
	
	private func sendConnectionRequest() throws {
		var frame=Location_Nearby_Connections_OfflineFrame()
		frame.version = .v1
		frame.v1=Location_Nearby_Connections_V1Frame()
		frame.v1.type = .connectionRequest
		frame.v1.connectionRequest=Location_Nearby_Connections_ConnectionRequestFrame()
		frame.v1.connectionRequest.endpointID=String(bytes: NearbyConnectionManager.shared.endpointID, encoding: .ascii)!
		let localName = AQCurrentHostName()
		frame.v1.connectionRequest.endpointName=localName
		let endpointInfo=EndpointInfo(name: localName, deviceType: AQCurrentDeviceType())
		frame.v1.connectionRequest.endpointInfo=endpointInfo.serialize()
		frame.v1.connectionRequest.mediums=[.wifiLan]
		sendFrameAsync(try frame.serializedData())
	}
	
	private func sendUkey2ClientInit() throws {
		let domain=Domain.instance(curve: .EC256r1)
		let (pubKey, privKey)=domain.makeKeyPair()
		publicKey=pubKey
		privateKey=privKey
		
		var finishFrame=Securegcm_Ukey2Message()
		finishFrame.messageType = .clientFinish
		var finish=Securegcm_Ukey2ClientFinished()
		var pkey=Securemessage_GenericPublicKey()
		pkey.type = .ecP256
		pkey.ecP256PublicKey=Securemessage_EcP256PublicKey()
		pkey.ecP256PublicKey.x=Data(pubKey.w.x.asSignedBytes())
		pkey.ecP256PublicKey.y=Data(pubKey.w.y.asSignedBytes())
		finish.publicKey=try pkey.serializedData()
		finishFrame.messageData=try finish.serializedData()
		ukeyClientFinishMsgData=try finishFrame.serializedData()
		
		var frame=Securegcm_Ukey2Message()
		frame.messageType = .clientInit
		
		var clientInit=Securegcm_Ukey2ClientInit()
		clientInit.version=1
		clientInit.random=Data.randomData(length: 32)
		clientInit.nextProtocol="AES_256_CBC-HMAC_SHA256"
		var sha=SHA512()
		sha.update(data: ukeyClientFinishMsgData!)
		var commitment=Securegcm_Ukey2ClientInit.CipherCommitment()
		commitment.commitment=Data(sha.finalize())
		commitment.handshakeCipher = .p256Sha512
		clientInit.cipherCommitments.append(commitment)
		frame.messageData=try clientInit.serializedData()
		
		ukeyClientInitMsgData=try frame.serializedData()
		sendFrameAsync(ukeyClientInitMsgData!)
		currentState = .sentUkeyClientInit
	}
	
	private func processUkey2ServerInit(frame:Securegcm_Ukey2Message, raw:Data) throws{
		ukeyServerInitMsgData=raw
		guard frame.messageType == .serverInit else{
			sendUkey2Alert(type: .badMessageType)
			throw NearbyError.ukey2
		}
		let serverInit=try Securegcm_Ukey2ServerInit(serializedData: frame.messageData)
		guard serverInit.version==1 else{
			sendUkey2Alert(type: .badVersion)
			throw NearbyError.ukey2
		}
		guard serverInit.random.count==32 else{
			sendUkey2Alert(type: .badRandom)
			throw NearbyError.ukey2
		}
		guard serverInit.handshakeCipher == .p256Sha512 else{
			sendUkey2Alert(type: .badHandshakeCipher)
			throw NearbyError.ukey2
		}
		
		let serverKey=try Securemessage_GenericPublicKey(serializedData: serverInit.publicKey)
		try finalizeKeyExchange(peerKey: serverKey)
		sendFrameAsync(ukeyClientFinishMsgData!)
		currentState = .sentUkeyClientFinish
		
		var resp=Location_Nearby_Connections_OfflineFrame()
		resp.version = .v1
		resp.v1=Location_Nearby_Connections_V1Frame()
		resp.v1.type = .connectionResponse
		resp.v1.connectionResponse=Location_Nearby_Connections_ConnectionResponseFrame()
		resp.v1.connectionResponse.response = .accept
		resp.v1.connectionResponse.status=0
		resp.v1.connectionResponse.osInfo=Location_Nearby_Connections_OsInfo()
		resp.v1.connectionResponse.osInfo.type = .apple
		sendFrameAsync(try resp.serializedData())
		
		encryptionDone=true
		delegate?.outboundConnectionWasEstablished(connection: self)
	}
	
	private func processConnectionResponse(frame:Location_Nearby_Connections_OfflineFrame) throws{
		guard frame.version == .v1 else {throw NearbyError.protocolError("Unexpected offline frame version \(frame.version)")}
		guard frame.v1.type == .connectionResponse else {throw NearbyError.protocolError("Unexpected frame type \(frame.v1.type)")}
		guard frame.v1.connectionResponse.response == .accept else {throw NearbyError.protocolError("Connection was rejected by recipient")}
		
		var pairedEncryption=Sharing_Nearby_Frame()
		pairedEncryption.version = .v1
		pairedEncryption.v1=Sharing_Nearby_V1Frame()
		pairedEncryption.v1.type = .pairedKeyEncryption
		pairedEncryption.v1.pairedKeyEncryption=Sharing_Nearby_PairedKeyEncryptionFrame()
		pairedEncryption.v1.pairedKeyEncryption.secretIDHash=Data.randomData(length: 6)
		pairedEncryption.v1.pairedKeyEncryption.signedData=Data.randomData(length: 72)
		try sendTransferSetupFrame(pairedEncryption)
		
		currentState = .sentPairedKeyEncryption
	}
	
	private func processPairedKeyEncryption(frame:Sharing_Nearby_Frame) throws{
		guard frame.hasV1, frame.v1.hasPairedKeyEncryption else { throw NearbyError.requiredFieldMissing("sharingNearbyFrame.v1.pairedKeyEncryption") }
		var pairedResult=Sharing_Nearby_Frame()
		pairedResult.version = .v1
		pairedResult.v1=Sharing_Nearby_V1Frame()
		pairedResult.v1.type = .pairedKeyResult
		pairedResult.v1.pairedKeyResult=Sharing_Nearby_PairedKeyResultFrame()
		pairedResult.v1.pairedKeyResult.status = .unable
		try sendTransferSetupFrame(pairedResult)
		currentState = .sentPairedKeyResult
	}
	
	private func processPairedKeyResult(frame:Sharing_Nearby_Frame) throws{
		guard frame.hasV1, frame.v1.hasPairedKeyResult else { throw NearbyError.requiredFieldMissing("sharingNearbyFrame.v1.pairedKeyResult") }
        guard content.isValid else { throw NearbyError.protocolError("Unsupported outgoing content") }
		
		var introduction=Sharing_Nearby_Frame()
		introduction.version = .v1
		introduction.v1.type = .introduction
        if let payload = textPayload {
            introduction.v1.introduction.textMetadata.append(AQMakeTextMetadata(payload, id: textPayloadID))
        } else {
            guard case .urls(let urlsToSend) = content else { throw NearbyError.protocolError("Unsupported outgoing content") }
            for file in try AQFolderTransfer.expand(urlsToSend) {
                let url = file.url
				var meta=Sharing_Nearby_FileMetadata()
				meta.name=OutboundNearbyConnection.sanitizeFileName(name: url.lastPathComponent)
                meta.size = file.size
                if !file.parentFolder.isEmpty { meta.parentFolder = file.parentFolder }
				let typeID=try? url.resourceValues(forKeys: [.typeIdentifierKey]).typeIdentifier
				meta.mimeType="application/octet-stream"
				if let typeID=typeID{
					if let type=UTType(typeID), let mimeType=type.preferredMIMEType{
						meta.mimeType=mimeType
					}
				}
				if meta.mimeType.starts(with: "image/"){
					meta.type = .image
				}else if meta.mimeType.starts(with: "video/"){
					meta.type = .video
				}else if(meta.mimeType.starts(with: "audio/")){
					meta.type = .audio
				}else if(url.pathExtension.lowercased()=="apk"){
					meta.type = .androidApp
				}else{
					meta.type = .unknown
				}
				meta.payloadID=Int64.random(in: Int64.min...Int64.max)
				meta.id=meta.payloadID
                delivery.addPayload(meta.payloadID)
				queue.append(OutgoingFileTransfer(payloadID: meta.payloadID, name: meta.name, parentFolder: file.parentFolder, handle: try FileHandle(forReadingFrom: url), totalBytes: meta.size, currentOffset: 0))
				introduction.v1.introduction.fileMetadata.append(meta)
				totalBytesToSend+=meta.size
			}
		}
		try sendTransferSetupFrame(introduction)
		
		currentState = .sentIntroduction
	}
	
	private func processConsent(frame:Sharing_Nearby_Frame) throws{
		guard frame.version == .v1, frame.v1.type == .response else {throw NearbyError.requiredFieldMissing("sharingNearbyFrame.v1.type==response")}
		switch frame.v1.connectionResponse.status{
		case .accept:
			currentState = .sendingFiles
			delegate?.outboundConnectionTransferAccepted(connection: self)
			if textPayload != nil {
                try sendTextPayload()
			}else{
				try sendNextFileChunk()
			}
		case .reject, .unknown:
			lastError = NearbyError.canceled(reason: .userRejected)
			try sendDisconnectionAndDisconnect()
		case .notEnoughSpace:
			lastError = NearbyError.canceled(reason: .notEnoughSpace)
			try sendDisconnectionAndDisconnect()
		case .timedOut:
			lastError = NearbyError.canceled(reason: .timedOut)
			try sendDisconnectionAndDisconnect()
		case .unsupportedAttachmentType:
			lastError = NearbyError.canceled(reason: .unsupportedType)
			try sendDisconnectionAndDisconnect()
		}
	}
	
    private func sendTextPayload() throws {
        guard let payload = textPayload else { throw NearbyError.protocolError("Missing outgoing text payload") }
        try sendBytesPayload(data: payload.bytes, id: textPayloadID) {
            self.localWritesComplete()
        }
    }

    private func sendNextFileChunk() throws {
        if cancelled { return }
        if currentTransfer == nil {
            if queue.isEmpty {
                localWritesComplete()
                return
            }
            currentTransfer = queue.removeFirst()
        }
        let file = currentTransfer!
        var transfer = Location_Nearby_Connections_PayloadTransferFrame()
        transfer.packetType = .data
        transfer.payloadHeader.id = file.payloadID
        transfer.payloadHeader.type = .file
        transfer.payloadHeader.totalSize = file.totalBytes
        transfer.payloadHeader.isSensitive = false
        if !file.parentFolder.isEmpty {
            transfer.payloadHeader.fileName = file.name
            transfer.payloadHeader.parentFolder = file.parentFolder
        }
        transfer.payloadChunk.offset = file.currentOffset
        let eof = file.currentOffset == file.totalBytes
        if eof {
            transfer.payloadChunk.flags = 1
        } else {
            let remaining = file.totalBytes - file.currentOffset
            guard let handle = file.handle, let data = try handle.read(upToCount: Int(min(remaining, 512 * 1024))), !data.isEmpty else { throw NearbyError.inputOutput }
            transfer.payloadChunk.flags = 0
            transfer.payloadChunk.body = data
            currentTransfer!.currentOffset += Int64(data.count)
            totalBytesSent += Int64(data.count)
            delegate?.outboundConnection(connection: self, transferProgress: totalBytesToSend == 0 ? 1.0 : Double(totalBytesSent) / Double(totalBytesToSend))
        }
        var wrapper = Location_Nearby_Connections_OfflineFrame()
        wrapper.version = .v1
        wrapper.v1.type = .payloadTransfer
        wrapper.v1.payloadTransfer = transfer
        try encryptAndSendOfflineFrame(wrapper, completion: {
            do {
                if eof {
                    try self.currentTransfer?.handle?.close()
                    self.currentTransfer = nil
                }
                try self.sendNextFileChunk()
            } catch {
                self.lastError = error
                self.protocolError()
            }
        })
    }

	private static func sanitizeFileName(name:String)->String{
		return name.replacingOccurrences(of: "[\\/\\\\?%\\*:\\|\"<>=]", with: "_", options: .regularExpression)
	}
}

fileprivate struct OutgoingFileTransfer{
	let payloadID:Int64
    let name: String
    let parentFolder: String
	let handle:FileHandle?
	let totalBytes:Int64
	var currentOffset:Int64
}

protocol OutboundNearbyConnectionDelegate{
	func outboundConnectionWasEstablished(connection:OutboundNearbyConnection)
	func outboundConnection(connection:OutboundNearbyConnection, transferProgress:Double)
	func outboundConnectionTransferAccepted(connection:OutboundNearbyConnection)
	func outboundConnection(connection:OutboundNearbyConnection, failedWithError:Error)
	func outboundConnectionTransferFinished(connection:OutboundNearbyConnection)
}
