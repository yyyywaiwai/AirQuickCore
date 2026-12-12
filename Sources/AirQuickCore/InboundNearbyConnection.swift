//
//  InboundNearbyConnection.swift
//  NearDrop
//
//  Created by Grishka on 08.04.2023.
//

import Foundation
import Network
import CryptoKit
import CommonCrypto

import SwiftECC
import BigInt
import os

private let inboundCoreLog = OSLog(subsystem: "dev.airquick.core", category: "inbound")
private func aqInboundLog(_ format: String, _ args: CVarArg...) {
    let message = String(format: format, arguments: args)
    #if os(iOS)
    os_log("%{public}@", log: inboundCoreLog, type: .default, message)
    #else
    NSLog("%@", message)
    #endif
}

class InboundNearbyConnection: NearbyConnection{
	
	private var currentState:State = .initial
	public var delegate:InboundNearbyConnectionDelegate?
	private var cipherCommitment:Data?
	
    private var urlPayload: AQIncomingURLPayload?
    private var totalBytes: Double = 0
    private var receivedBytes: Double = 0
    var completedURLs: [URL] = []
    var destinationDirectory = FileManager.default.temporaryDirectory
    func cancel() { guard isConnectionOpen else { return }; lastError = NearbyError.canceled(reason: .userCanceled); disconnect() }
	
	enum State{
		case initial, receivedConnectionRequest, sentUkeyServerInit, receivedUkeyClientFinish, sentConnectionResponse, sentPairedKeyResult, receivedPairedKeyResult, waitingForUserConsent, receivingFiles, disconnected
	}
	
	override init(connection: NWConnection, id:String) {
		super.init(connection: connection, id: id)
	}

    #if DEBUG
    func preparePreIntroductionForTesting() { currentState = .receivedPairedKeyResult }
    #endif
	
	override func handleConnectionClosure() {
		if currentState == .disconnected { return }
        if (completedURLs.isEmpty || !transferredFiles.isEmpty) && lastError == nil { lastError = NearbyError.protocolError("Transfer interrupted") }
        super.handleConnectionClosure()
		currentState = .disconnected
        let cleanupFailures = deletePartiallyReceivedFiles()
        if cleanupFailures > 0 { aqInboundLog("AirQuick: partial cleanup failures=%lu", cleanupFailures) }
		DispatchQueue.main.async {
			self.delegate?.connectionWasTerminated(connection: self, error: self.lastError)
		}
	}
	
	override internal func processReceivedFrame(frameData:Data){
		do{
			switch currentState {
			case .initial:
				let frame=try Location_Nearby_Connections_OfflineFrame(serializedData: frameData)
				try processConnectionRequestFrame(frame)
			case .receivedConnectionRequest:
				let msg=try Securegcm_Ukey2Message(serializedData: frameData)
				ukeyClientInitMsgData=frameData
				try processUkey2ClientInit(msg)
			case .sentUkeyServerInit:
				let msg=try Securegcm_Ukey2Message(serializedData: frameData)
				try processUkey2ClientFinish(msg, raw: frameData)
			case .receivedUkeyClientFinish:
				let frame=try Location_Nearby_Connections_OfflineFrame(serializedData: frameData)
				try processConnectionResponseFrame(frame)
			default:
				let smsg=try Securemessage_SecureMessage(serializedData: frameData)
				try decryptAndProcessReceivedSecureMessage(smsg)
			}
		}catch{
			lastError=error
	            aqInboundLog("AirQuick: incoming frame error stage=%@ reason=%@", String(describing: currentState), AQSafeIncomingError(error))
            protocolError()
		}
	}
	
	override internal func processTransferSetupFrame(_ frame:Sharing_Nearby_Frame) throws{
		if frame.hasV1 && frame.v1.hasType, case .cancel = frame.v1.type {
			print("Transfer canceled")
            lastError = NearbyError.canceled(reason: .userCanceled)
			try sendDisconnectionAndDisconnect()
			return
		}
		switch currentState{
		case .sentConnectionResponse:
			try processPairedKeyEncryptionFrame(frame)
		case .sentPairedKeyResult:
			try processPairedKeyResultFrame(frame)
		case .receivedPairedKeyResult:
            let type = frame.hasV1 && frame.v1.hasType ? frame.v1.type.rawValue : -1
            let version = frame.hasVersion ? frame.version.rawValue : -1
            let hasIntroduction = frame.hasV1 && frame.v1.hasIntroduction
            aqInboundLog("AirQuick: incoming preintro type=%ld version=%ld hasIntroduction=%d", type, version, hasIntroduction ? 1 : 0)
            if AQIsOptionalPreIntroductionControl(frame) { return }
            guard AQIsExpectedIntroductionControl(frame) else { throw NearbyError.protocolError("Unexpected pre-introduction control") }
			try processIntroductionFrame(frame)
        case .waitingForUserConsent, .receivingFiles:
            if frame.version == .v1, frame.hasV1, frame.v1.hasType, frame.v1.type == .response {
                guard frame.v1.hasConnectionResponse, frame.v1.connectionResponse.hasStatus else {
                    throw NearbyError.requiredFieldMissing("response.status")
                }
                switch frame.v1.connectionResponse.status {
                case .accept:
                    return
                case .reject:
                    throw NearbyError.canceled(reason: .userRejected)
                case .notEnoughSpace:
                    throw NearbyError.canceled(reason: .notEnoughSpace)
                case .unsupportedAttachmentType:
                    throw NearbyError.canceled(reason: .unsupportedType)
                case .timedOut:
                    throw NearbyError.canceled(reason: .timedOut)
                case .unknown:
                    throw NearbyError.protocolError("Unknown response status")
                }
            }
            if frame.version == .v1, frame.hasV1, frame.v1.hasType,
               frame.v1.type == .certificateInfo || frame.v1.type == .progressUpdate {
                print("Ignoring optional control frame type \(frame.v1.type.rawValue) in state \(currentState)")
                return
            }
            throw NearbyError.protocolError("Unexpected frame type \(frame.hasV1 && frame.v1.hasType ? String(frame.v1.type.rawValue) : "missing") in state \(currentState)")
        default:
            throw NearbyError.protocolError("Unexpected frame type \(frame.hasV1 && frame.v1.hasType ? String(frame.v1.type.rawValue) : "missing") in state \(currentState)")
        }
	}
	
	override func isServer() -> Bool {
		return true
	}
	
	override func processFileChunk(frame: Location_Nearby_Connections_PayloadTransferFrame) throws{
		let id=frame.payloadHeader.id
		guard let fileInfo=transferredFiles[id] else { throw NearbyError.protocolError("File payload ID \(id) is not known") }
		guard currentState == .receivingFiles else { throw NearbyError.protocolError("File data before consent") }
        guard !frame.payloadHeader.hasTotalSize || frame.payloadHeader.totalSize == fileInfo.meta.size else { throw NearbyError.protocolError("File size changed") }
        let currentOffset=fileInfo.bytesTransferred
		guard frame.payloadChunk.offset==currentOffset else { throw NearbyError.protocolError("Invalid offset into file \(frame.payloadChunk.offset), expected \(currentOffset)") }
		guard currentOffset <= fileInfo.meta.size, Int64(frame.payloadChunk.body.count) <= fileInfo.meta.size - currentOffset else { throw NearbyError.protocolError("Transferred file size exceeds previously specified value") }
		if frame.payloadChunk.body.count>0{
			guard let handle = fileInfo.fileHandle else { throw NearbyError.inputOutput }
            try handle.write(contentsOf: frame.payloadChunk.body)
			transferredFiles[id]!.bytesTransferred+=Int64(frame.payloadChunk.body.count)
			fileInfo.progress?.completedUnitCount=transferredFiles[id]!.bytesTransferred
            reportProgress(bytes: frame.payloadChunk.body.count)
		}
        if (frame.payloadChunk.flags & 1)==1{
			guard transferredFiles[id]!.bytesTransferred == fileInfo.meta.size else { throw NearbyError.protocolError("Truncated file") }
            try fileInfo.fileHandle?.close()
			transferredFiles[id]!.fileHandle=nil
			
			completedURLs.append(fileInfo.destinationURL)
            transferredFiles.removeValue(forKey: id)
			if transferredFiles.isEmpty{
				try sendDisconnectionAndDisconnect()
			}
		}
	}
	
	override func processBytesPayload(payload: Data, id: Int64) throws -> Bool {
        if let expected = urlPayload, id == expected.id {
            guard currentState == .receivingFiles, let url = expected.validatedURL(payload) else { throw NearbyError.protocolError("Invalid URL payload") }
            completedURLs.append(url)
			try sendDisconnectionAndDisconnect()
			return true
		}else if let fileInfo=transferredFiles[id]{
            guard currentState == .receivingFiles, Int64(payload.count) == fileInfo.meta.size else { throw NearbyError.protocolError("Invalid bytes payload size or state") }
			guard let handle = fileInfo.fileHandle else { throw NearbyError.inputOutput }
            try handle.write(contentsOf: payload)
			transferredFiles[id]!.bytesTransferred+=Int64(payload.count)
			fileInfo.progress?.completedUnitCount=transferredFiles[id]!.bytesTransferred
            reportProgress(bytes: payload.count)
			guard transferredFiles[id]!.bytesTransferred == fileInfo.meta.size else { throw NearbyError.protocolError("Truncated file") }
            try fileInfo.fileHandle?.close()
			transferredFiles[id]!.fileHandle=nil
			
			completedURLs.append(fileInfo.destinationURL)
            transferredFiles.removeValue(forKey: id)
			if transferredFiles.isEmpty { try sendDisconnectionAndDisconnect() }
			return true
		}
		return false
	}
	
    private func reportProgress(bytes: Int) {
        receivedBytes += Double(bytes)
        let progress = totalBytes == 0 ? 1.0 : receivedBytes / totalBytes
        DispatchQueue.main.async { self.delegate?.incomingTransferProgress(connection: self, progress: progress) }
    }

	private func processConnectionRequestFrame(_ frame:Location_Nearby_Connections_OfflineFrame) throws{
		guard frame.hasV1 && frame.v1.hasConnectionRequest && frame.v1.connectionRequest.hasEndpointInfo else { throw NearbyError.requiredFieldMissing("connectionRequest.endpointInfo") }
		guard case .connectionRequest = frame.v1.type else { throw NearbyError.protocolError("Unexpected frame type \(frame.v1.type)") }
		let endpointInfo=frame.v1.connectionRequest.endpointInfo
		guard endpointInfo.count>17 else { throw NearbyError.protocolError("Endpoint info too short") }
		let deviceNameLength=Int(endpointInfo[17])
		guard endpointInfo.count>=deviceNameLength+18 else { throw NearbyError.protocolError("Endpoint info too short to contain the device name") }
		guard let deviceName=String(data: endpointInfo[18..<(18+deviceNameLength)], encoding: .utf8) else { throw NearbyError.protocolError("Device name is not valid UTF-8") }
		let rawDeviceType:Int=Int(endpointInfo[0] & 7) >> 1
		remoteDeviceInfo=RemoteDeviceInfo(name: deviceName, type: RemoteDeviceInfo.DeviceType.fromRawValue(value: rawDeviceType))
		currentState = .receivedConnectionRequest
	}
	
	private func processUkey2ClientInit(_ msg:Securegcm_Ukey2Message) throws{
		guard msg.hasMessageType, msg.hasMessageData else { throw NearbyError.requiredFieldMissing("clientInit ukey2message.type|data") }
		guard case .clientInit = msg.messageType else{
			sendUkey2Alert(type: .badMessageType)
			throw NearbyError.ukey2
		}
		let clientInit:Securegcm_Ukey2ClientInit
		do{
			clientInit=try Securegcm_Ukey2ClientInit(serializedData: msg.messageData)
		}catch{
			sendUkey2Alert(type: .badMessageData)
			throw NearbyError.ukey2
		}
		guard clientInit.version==1 else{
			sendUkey2Alert(type: .badVersion)
			throw NearbyError.ukey2
		}
		guard clientInit.random.count==32 else{
			sendUkey2Alert(type: .badRandom)
			throw NearbyError.ukey2
		}
		var found=false
		for commitment in clientInit.cipherCommitments{
			if case .p256Sha512 = commitment.handshakeCipher{
				found=true
				cipherCommitment=commitment.commitment
				break
			}
		}
		guard found else{
			sendUkey2Alert(type: .badHandshakeCipher)
			throw NearbyError.ukey2
		}
		guard clientInit.nextProtocol=="AES_256_CBC-HMAC_SHA256" else{
			sendUkey2Alert(type: .badNextProtocol)
			throw NearbyError.ukey2
		}
		
		let domain=Domain.instance(curve: .EC256r1)
		let (pubKey, privKey)=domain.makeKeyPair()
		publicKey=pubKey
		privateKey=privKey
		
		var serverInit=Securegcm_Ukey2ServerInit()
		serverInit.version=1
		serverInit.random=Data.randomData(length: 32)
		serverInit.handshakeCipher = .p256Sha512
		
		var pkey=Securemessage_GenericPublicKey()
		pkey.type = .ecP256
		pkey.ecP256PublicKey=Securemessage_EcP256PublicKey()
		pkey.ecP256PublicKey.x=Data(pubKey.w.x.asSignedBytes())
		pkey.ecP256PublicKey.y=Data(pubKey.w.y.asSignedBytes())
		serverInit.publicKey=try pkey.serializedData()
		
		var serverInitMsg=Securegcm_Ukey2Message()
		serverInitMsg.messageType = .serverInit
		serverInitMsg.messageData=try serverInit.serializedData()
		let serverInitData=try serverInitMsg.serializedData()
		ukeyServerInitMsgData=serverInitData
		sendFrameAsync(serverInitData)
		currentState = .sentUkeyServerInit
	}
	
	private func processUkey2ClientFinish(_ msg:Securegcm_Ukey2Message, raw:Data) throws{
		guard msg.hasMessageType, msg.hasMessageData else { throw NearbyError.requiredFieldMissing("clientFinish ukey2message.type|data") }
		guard case .clientFinish = msg.messageType else { throw NearbyError.ukey2 }
		
		var sha=SHA512()
		sha.update(data: raw)
		guard cipherCommitment==Data(sha.finalize()) else { throw NearbyError.ukey2 }
		
		let clientFinish=try Securegcm_Ukey2ClientFinished(serializedData: msg.messageData)
		guard clientFinish.hasPublicKey else {throw NearbyError.requiredFieldMissing("ukey2clientFinish.publicKey") }
		let clientKey=try Securemessage_GenericPublicKey(serializedData: clientFinish.publicKey)
		
		try finalizeKeyExchange(peerKey: clientKey)
		
		currentState = .receivedUkeyClientFinish
	}
	
	private func processConnectionResponseFrame(_ frame:Location_Nearby_Connections_OfflineFrame) throws{
		guard frame.hasV1, frame.v1.hasType else { throw NearbyError.requiredFieldMissing("offlineFrame.v1.type") }
		if case .connectionResponse = frame.v1.type {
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
			
			var pairedEncryption=Sharing_Nearby_Frame()
			pairedEncryption.version = .v1
			pairedEncryption.v1=Sharing_Nearby_V1Frame()
			pairedEncryption.v1.type = .pairedKeyEncryption
			pairedEncryption.v1.pairedKeyEncryption=Sharing_Nearby_PairedKeyEncryptionFrame()
			// Presumably used for all the phone number stuff that no one needs anyway
			pairedEncryption.v1.pairedKeyEncryption.secretIDHash=Data.randomData(length: 6)
			pairedEncryption.v1.pairedKeyEncryption.signedData=Data.randomData(length: 72)
			try sendTransferSetupFrame(pairedEncryption)
			currentState = .sentConnectionResponse
		} else {
			print("Unhandled plaintext offline frame")
		}
	}
	
	private func processPairedKeyEncryptionFrame(_ frame:Sharing_Nearby_Frame) throws{
		guard frame.hasV1, frame.v1.hasPairedKeyEncryption else { throw NearbyError.requiredFieldMissing("shareNearbyFrame.v1.pairedKeyEncryption") }
		var pairedResult=Sharing_Nearby_Frame()
		pairedResult.version = .v1
		pairedResult.v1=Sharing_Nearby_V1Frame()
		pairedResult.v1.type = .pairedKeyResult
		pairedResult.v1.pairedKeyResult=Sharing_Nearby_PairedKeyResultFrame()
		pairedResult.v1.pairedKeyResult.status = .unable
		try sendTransferSetupFrame(pairedResult)
		currentState = .sentPairedKeyResult
	}
	
	private func processPairedKeyResultFrame(_ frame:Sharing_Nearby_Frame) throws{
		guard frame.hasV1, frame.v1.hasPairedKeyResult else { throw NearbyError.requiredFieldMissing("shareNearbyFrame.v1.pairedKeyResult") }
		currentState = .receivedPairedKeyResult
	}
	
	private func makeFileDestinationURL(_ initialDest:URL) -> URL{
		var dest=initialDest
		if FileManager.default.fileExists(atPath: dest.path){
			var counter=1
			var path:String
			let ext=dest.pathExtension
			let baseUrl=dest.deletingPathExtension()
			repeat{
				path="\(baseUrl.path) (\(counter))"
				if !ext.isEmpty{
					path+=".\(ext)"
				}
				counter+=1
			}while FileManager.default.fileExists(atPath: path)
			dest=URL(fileURLWithPath: path)
		}
		return dest
	}
	
	func processIntroductionFrame(_ frame:Sharing_Nearby_Frame) throws{
		guard frame.hasV1, frame.v1.hasIntroduction else { throw NearbyError.requiredFieldMissing("shareNearbyFrame.v1.introduction") }
        guard frame.v1.introduction.fileMetadata.isEmpty || frame.v1.introduction.textMetadata.isEmpty else {
            throw NearbyError.protocolError("Mixed incoming content")
        }
		currentState = .waitingForUserConsent
		if frame.v1.introduction.fileMetadata.count>0 && frame.v1.introduction.textMetadata.isEmpty{
            guard frame.v1.introduction.fileMetadata.count <= 1024 else { throw NearbyError.protocolError("Too many files") }
			for file in frame.v1.introduction.fileMetadata{
                guard file.size >= 0, AQFolderTransfer.validName(file.name),
                      let folder = AQFolderTransfer.normalized(file.parentFolder),
                      transferredFiles[file.payloadID] == nil else { throw NearbyError.protocolError("Invalid file metadata") }
				let dest=FileManager.default.temporaryDirectory.appendingPathComponent(file.name)
				totalBytes += Double(file.size)
                let info=InternalFileInfo(meta: FileMetadata(name: file.name, size: file.size, mimeType: file.mimeType, parentFolder: folder),
										  payloadID: file.payloadID,
										  destinationURL: dest)
				transferredFiles[file.payloadID]=info
			}
			let metadata=TransferMetadata(files: transferredFiles.map({$0.value.meta}), id: id, pinCode: pinCode)
			DispatchQueue.main.async {
				self.delegate?.obtainUserConsent(for: metadata, from: self.remoteDeviceInfo!, connection: self)
			}
		}else if frame.v1.introduction.textMetadata.count==1{
			let meta=frame.v1.introduction.textMetadata[0]
			if case .url=meta.type{
                guard frame.v1.introduction.fileMetadata.isEmpty, urlPayload == nil,
                      transferredFiles[meta.payloadID] == nil, let expected = AQIncomingURLPayload(meta) else {
                    throw NearbyError.protocolError("Invalid URL metadata")
                }
				let metadata=TransferMetadata(files: [], id: id, pinCode: pinCode, textDescription: meta.textTitle, kind: .url)
                urlPayload = expected
				DispatchQueue.main.async {
					self.delegate?.obtainUserConsent(for: metadata, from: self.remoteDeviceInfo!, connection: self)
				}
			}else if case .text=meta.type{
				let dateFormatter=DateFormatter()
				dateFormatter.dateFormat="yyyy-MM-dd HH.mm.ss"
				let dest=FileManager.default.temporaryDirectory.appendingPathComponent("\(dateFormatter.string(from: Date())).txt")
                guard meta.size >= 0 else { throw NearbyError.protocolError("Invalid text size") }
                totalBytes = Double(meta.size)
				let info=InternalFileInfo(meta: FileMetadata(name: dest.lastPathComponent, size: meta.size, mimeType: "text/plain"),
										  payloadID: meta.payloadID,
										  destinationURL: dest)
				transferredFiles[meta.payloadID]=info
				DispatchQueue.main.async {
					self.delegate?.obtainUserConsent(for: TransferMetadata(files: [info.meta], id: self.id, pinCode: self.pinCode, kind: .text), from: self.remoteDeviceInfo!, connection: self)
				}
			}else{
				rejectTransfer(with: .unsupportedAttachmentType)
			}
		}else{
			rejectTransfer(with: .unsupportedAttachmentType)
		}
	}
	
    func submitUserConsent(accepted:Bool){
        guard currentState == .waitingForUserConsent else { return }
        if accepted { acceptTransfer() } else {
            lastError = NearbyError.canceled(reason: .userRejected)
            rejectTransfer()
        }
    }
	
	private func acceptTransfer(){
		do{
            guard currentState == .waitingForUserConsent else { return }
            let directory = destinationDirectory.standardizedFileURL
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
			for (id, file) in transferredFiles{
                let parent = try AQFolderTransfer.openParent(file.meta.parentFolder, under: directory, create: true)
                defer { close(parent) }
                let folder = directory.appendingPathComponent(file.meta.parentFolder, isDirectory: true)
                let destination = makeFileDestinationURL(folder.appendingPathComponent(file.meta.name, isDirectory: false))
                let fd = openat(parent, destination.lastPathComponent, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
                guard fd >= 0 else { throw NearbyError.inputOutput }
                transferredFiles[id]!.destinationURL = destination
                transferredFiles[id]!.created = true
                let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
				transferredFiles[id]!.fileHandle=handle
                guard let identity = AQOwnedFileIdentity.fromDescriptor(fd) else { throw NearbyError.inputOutput }
                transferredFiles[id]!.identity = identity
				let progress=Progress()
				progress.fileURL=destination
				progress.totalUnitCount=file.meta.size
				progress.kind = .file
				progress.isPausable=false
				
				transferredFiles[id]!.progress=progress
				transferredFiles[id]!.created=true
			}
			
			var frame=Sharing_Nearby_Frame()
			frame.version = .v1
			frame.v1.type = .response
			frame.v1.connectionResponse.status = .accept
			currentState = .receivingFiles
            startByteIdleTimeout()
			try sendTransferSetupFrame(frame)
		}catch{
			lastError=error
			protocolError()
		}
	}
	
	private func rejectTransfer(with reason:Sharing_Nearby_ConnectionResponseFrame.Status = .reject){
		var frame=Sharing_Nearby_Frame()
		frame.version = .v1
		frame.v1.type = .response
		frame.v1.connectionResponse.status = reason
		do{
			try sendTransferSetupFrame(frame)
			try sendDisconnectionAndDisconnect()
		}catch{
			print("Error rejecting transfer: \(AQSafeIncomingError(error))")
			protocolError()
		}
	}
	
	private func deletePartiallyReceivedFiles() -> Int {
        let files = transferredFiles.values.filter { $0.created }.map { file in
            AQPartialFile(url: file.destinationURL, identity: file.identity, close: { try file.fileHandle?.close() })
        }
        transferredFiles.removeAll()
        return AQCleanupPartialFiles(files)
	}
}

protocol InboundNearbyConnectionDelegate{
    func incomingTransferProgress(connection: InboundNearbyConnection, progress: Double)
	func obtainUserConsent(for transfer:TransferMetadata, from device:RemoteDeviceInfo, connection:InboundNearbyConnection)
	func connectionWasTerminated(connection:InboundNearbyConnection, error:Error?)
}
