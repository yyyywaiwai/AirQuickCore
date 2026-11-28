//
//  NearbyConnection.swift
//  NearDrop
//
//  Created by Grishka on 09.04.2023.
//

import Foundation
import Network
import CommonCrypto
import CryptoKit

import SwiftECC
import BigInt

// Classify before inspecting DATA-only fields: Google PAYLOAD_ACK carries an ID,
// not a DATA type/chunk. Google emits size -1; its validator ignores the size.
enum AQPayloadKind { case data, acknowledgment(Int64) }
func AQClassifyPayload(_ transfer: Location_Nearby_Connections_PayloadTransferFrame) throws -> AQPayloadKind {
    guard transfer.hasPacketType, transfer.hasPayloadHeader, transfer.payloadHeader.hasID else {
        throw NearbyError.protocolError("Invalid payload header")
    }
    let header = transfer.payloadHeader
    switch transfer.packetType {
    case .payloadAck:
        guard !header.hasType, !transfer.hasPayloadChunk, !transfer.hasControlMessage else {
            throw NearbyError.protocolError("Invalid payload acknowledgment")
        }
        return .acknowledgment(header.id)
    case .data:
        let chunk = transfer.payloadChunk
        guard header.hasType, transfer.hasPayloadChunk, chunk.hasOffset, chunk.hasFlags,
              !transfer.hasControlMessage else { throw NearbyError.protocolError("Invalid data payload") }
        return .data
    default:
        throw NearbyError.protocolError("Unsupported payload packet type")
    }
}

class NearbyConnection{
	internal static let SANE_FRAME_LENGTH=5*1024*1024
	private static let dispatchQueue=DispatchQueue(label: "me.grishka.NearDrop.queue", qos: .utility) // FIFO (non-concurrent) queue to avoid those exciting concurrency bugs
	
	static func perform(_ work: @escaping () -> Void) { dispatchQueue.async(execute: work) }
    static func performAfter(seconds: Double, _ work: @escaping () -> Void) -> DispatchWorkItem {
        let item = DispatchWorkItem(block: work)
        dispatchQueue.asyncAfter(deadline: .now() + seconds, execute: item)
        return item
    }

	internal let connection:NWConnection
	internal var remoteDeviceInfo:RemoteDeviceInfo?
	private var payloadBuffers = AQPayloadBuffer(maxSize: SANE_FRAME_LENGTH)
	internal var encryptionDone:Bool=false
	internal var transferredFiles:[Int64:InternalFileInfo]=[:]
	public let id:String
	internal var lastError:Error?
	private var lifetime = AQConnectionLifetime()
    internal var isConnectionOpen: Bool { lifetime.state == .open }
    private var frameAccumulator = AQFrameAccumulator(maximumExclusive: NearbyConnection.SANE_FRAME_LENGTH)
    private var byteIdle = AQByteIdleDeadline(interval: 30 * 1_000_000_000)
    private var idleTimer: DispatchSourceTimer?
    private var closeTimer: DispatchSourceTimer?
	
	// UKEY2-related state
	internal var publicKey:ECPublicKey?
	internal var privateKey:ECPrivateKey?
	internal var ukeyClientInitMsgData:Data?
	internal var ukeyServerInitMsgData:Data?
	
	// SecureMessage encryption keys
	internal var decryptKey:[UInt8]?
	internal var encryptKey:[UInt8]?
	internal var recvHmacKey:SymmetricKey?
	internal var sendHmacKey:SymmetricKey?
	
	// SecureMessage sequence numbers
	private var serverSeq:Int32=0
	private var clientSeq:Int32=0
	
	private(set) var pinCode:String?
	private(set) var authKey:SymmetricKey?
	
	init(connection:NWConnection, id:String) {
		self.connection=connection
		self.id=id
	}
	
	func start(){
		connection.stateUpdateHandler={state in
			guard self.lifetime.state != .closed else { return }
			if case .ready = state {
				guard self.lifetime.state == .open else { return }
				self.connectionReady()
				self.receiveFrameAsync()
			} else if case .failed(let err) = state {
				if self.lifetime.state == .open { self.lastError=err }
				print("Error opening socket: \(AQSafeIncomingError(err))")
				self.finishConnection()
			}
		}
		//connection.start(queue: .global(qos: .utility))
		connection.start(queue: NearbyConnection.dispatchQueue)
	}
	
	func connectionReady(){}
	
	internal func peerClosedCleanly() {}
	internal func processPayloadAcknowledgment(id: Int64) throws {}

	internal func handleConnectionClosure(){
		print("Connection closed")
	}
	
	internal func protocolError(){
		disconnect()
	}
	
	internal func processReceivedFrame(frameData:Data){
		fatalError()
	}
	
	internal func processTransferSetupFrame(_ frame:Sharing_Nearby_Frame) throws{
		fatalError()
	}
	
	internal func isServer() -> Bool{
		fatalError()
	}
	
	internal func processFileChunk(frame:Location_Nearby_Connections_PayloadTransferFrame) throws{
		protocolError()
	}
	
	internal func processBytesPayload(payload:Data, id:Int64)throws ->Bool{
		return false
	}
	
	private func receiveFrameAsync(){
        guard lifetime.state == .open else { return }
        connection.receive(minimumIncompleteLength: 1, maximumLength: frameAccumulator.bytesNeeded) { content, context, isComplete, error in
            guard self.lifetime.state == .open else { return }
            let readClosed = isComplete && context?.isFinal == true
            let received: (frame: Data?, truncated: Bool)
            do {
                received = try self.frameAccumulator.receive(content, endOfStream: readClosed)
                if content?.isEmpty == false { self.noteReceivedBytes() }
                if let frame = received.frame { self.processReceivedFrame(frameData: frame) }
            } catch {
                self.lastError = NearbyError.protocolError("Unexpected packet length")
                self.protocolError()
                return
            }
            switch AQReadResult(isClosing: self.lifetime.state != .open, hasError: error != nil,
                                isComplete: isComplete, contextIsFinal: context?.isFinal,
                                hasBytes: content?.isEmpty == false) {
            case .error:
                if self.lastError == nil { self.lastError = error ?? NearbyError.inputOutput }
                if self.lifetime.state == .open { self.finishConnection() }
            case .awaitWrite:
                // Read FIN is a half-close: let the queued response and write FIN drain.
                return
            case .readEOF:
                if received.truncated { self.lastError = NearbyError.inputOutput }
                else if self.lastError == nil { self.peerClosedCleanly() }
                self.finishConnection()
            case .next:
                self.receiveFrameAsync()
            }
        }
	}
	
	internal func sendFrameAsync(_ frame:Data, completion:(()->Void)?=nil){
		if lifetime.state != .open{
			return
		}
		var lengthPrefixedData=Data(capacity: frame.count+4)
		let length:Int=frame.count
		lengthPrefixedData.append(contentsOf: [
			UInt8(truncatingIfNeeded: length >> 24),
			UInt8(truncatingIfNeeded: length >> 16),
			UInt8(truncatingIfNeeded: length >> 8),
			UInt8(truncatingIfNeeded: length)
		])
		lengthPrefixedData.append(frame)
		connection.send(content: lengthPrefixedData, completion: .contentProcessed({ error in
			guard self.lifetime.state == .open else { return }
			if let error = error {
                self.lastError = error
                self.protocolError()
            } else { completion?() }
		}))
	}
	
	internal func encryptAndSendOfflineFrame(_ frame:Location_Nearby_Connections_OfflineFrame, completion:(()->Void)?=nil) throws{
		var d2dMsg=Securegcm_DeviceToDeviceMessage()
        guard serverSeq < Int32.max, let encryptionKey = encryptKey, encryptionKey.count == kCCKeySizeAES256, let hmacKey = sendHmacKey else { throw NearbyError.protocolError("Invalid encryption state") }
		serverSeq+=1
		d2dMsg.sequenceNumber=serverSeq
		d2dMsg.message=try frame.serializedData()
		
		let serializedMsg=[UInt8](try d2dMsg.serializedData())
		let iv=Data.randomData(length: 16)
		var encryptedData=Data(count: serializedMsg.count+16)
		var encryptedLength:size_t=0
        let status = encryptedData.withUnsafeMutableBytes({
			CCCrypt(
				CCOperation(kCCEncrypt),
				CCAlgorithm(kCCAlgorithmAES128),
				CCOptions(kCCOptionPKCS7Padding),
                encryptionKey, kCCKeySizeAES256,
				[UInt8](iv),
				serializedMsg, serializedMsg.count,
				$0.baseAddress, $0.count,
				&encryptedLength
			)
        })
        guard status == kCCSuccess else { throw NearbyError.protocolError("Encryption failed") }
		
		var hb=Securemessage_HeaderAndBody()
		hb.body=encryptedData.prefix(encryptedLength)
		hb.header=Securemessage_Header()
		hb.header.encryptionScheme = .aes256Cbc
		hb.header.signatureScheme = .hmacSha256
		hb.header.iv=iv
		var md=Securegcm_GcmMetadata()
		md.type = .deviceToDeviceMessage
		md.version=1
		hb.header.publicMetadata=try md.serializedData()
		
		var smsg=Securemessage_SecureMessage()
		smsg.headerAndBody=try hb.serializedData()
		smsg.signature=Data(HMAC<SHA256>.authenticationCode(for: smsg.headerAndBody, using: hmacKey))
		sendFrameAsync(try smsg.serializedData(), completion: completion)
	}
	
	internal func sendTransferSetupFrame(_ frame:Sharing_Nearby_Frame) throws{
		try sendBytesPayload(data: try frame.serializedData(), id: Int64.random(in: Int64.min...Int64.max))
	}
	
	internal func sendBytesPayload(data:Data, id:Int64, completion:(()->Void)? = nil) throws{
		var transfer=Location_Nearby_Connections_PayloadTransferFrame()
		transfer.packetType = .data
		transfer.payloadChunk.offset=0
		transfer.payloadChunk.flags=0
		transfer.payloadChunk.body=data
		transfer.payloadHeader.id=id
		transfer.payloadHeader.type = .bytes
		transfer.payloadHeader.totalSize=Int64(transfer.payloadChunk.body.count)
		transfer.payloadHeader.isSensitive=false
		
		var wrapper=Location_Nearby_Connections_OfflineFrame()
		wrapper.version = .v1
		wrapper.v1=Location_Nearby_Connections_V1Frame()
		wrapper.v1.type = .payloadTransfer
		wrapper.v1.payloadTransfer=transfer
		try encryptAndSendOfflineFrame(wrapper)
		
		transfer.payloadChunk.flags=1 // .lastChunk
		transfer.payloadChunk.offset=Int64(transfer.payloadChunk.body.count)
		transfer.payloadChunk.clearBody()
		wrapper.v1.payloadTransfer=transfer
		try encryptAndSendOfflineFrame(wrapper, completion: completion)
	}
	
	internal func decryptAndProcessReceivedSecureMessage(_ smsg:Securemessage_SecureMessage) throws{
		guard smsg.hasSignature, smsg.hasHeaderAndBody else { throw NearbyError.requiredFieldMissing("secureMessage.signature|headerAndBody") }
        guard let hmacKey = recvHmacKey, let decryptionKey = decryptKey, decryptionKey.count == kCCKeySizeAES256,
              HMAC<SHA256>.isValidAuthenticationCode(smsg.signature, authenticating: smsg.headerAndBody, using: hmacKey) else { throw NearbyError.protocolError("Invalid message authentication") }
        let headerAndBody = try Securemessage_HeaderAndBody(serializedData: smsg.headerAndBody)
        let header = headerAndBody.header
        guard headerAndBody.hasHeader, headerAndBody.hasBody, header.hasIv, header.iv.count == kCCBlockSizeAES128,
              header.encryptionScheme == .aes256Cbc, header.signatureScheme == .hmacSha256,
              !headerAndBody.body.isEmpty, headerAndBody.body.count % kCCBlockSizeAES128 == 0 else {
            throw NearbyError.protocolError("Invalid encrypted message")
        }
        var decryptedData = Data(count: headerAndBody.body.count)
        var decryptedLength: Int = 0
        let status = decryptedData.withUnsafeMutableBytes {
            CCCrypt(CCOperation(kCCDecrypt), CCAlgorithm(kCCAlgorithmAES128), CCOptions(kCCOptionPKCS7Padding),
                    decryptionKey, kCCKeySizeAES256, [UInt8](header.iv), [UInt8](headerAndBody.body),
                    headerAndBody.body.count, $0.baseAddress, $0.count, &decryptedLength)
        }
        guard status == kCCSuccess else { throw NearbyError.protocolError("Decryption failed") }
		decryptedData=decryptedData.prefix(decryptedLength)
		let d2dMsg=try Securegcm_DeviceToDeviceMessage(serializedData: decryptedData)
		guard d2dMsg.hasMessage, d2dMsg.hasSequenceNumber else { throw NearbyError.requiredFieldMissing("d2dMessage.message|sequenceNumber") }
        guard clientSeq < Int32.max else { throw NearbyError.protocolError("Sequence exhausted") }
		clientSeq+=1
		guard d2dMsg.sequenceNumber==clientSeq else { throw NearbyError.protocolError("Wrong sequence number. Expected \(clientSeq), got \(d2dMsg.sequenceNumber)") }
		let offlineFrame=try Location_Nearby_Connections_OfflineFrame(serializedData: d2dMsg.message)
		
		if offlineFrame.hasV1 && offlineFrame.v1.hasType, case .payloadTransfer = offlineFrame.v1.type {
			guard offlineFrame.v1.hasPayloadTransfer else { throw NearbyError.requiredFieldMissing("offlineFrame.v1.payloadTransfer") }
			let payloadTransfer=offlineFrame.v1.payloadTransfer
            switch try AQClassifyPayload(payloadTransfer) {
            case .acknowledgment(let id):
                try processPayloadAcknowledgment(id: id)
                return
            case .data: break
            }
            let header=payloadTransfer.payloadHeader
            let chunk=payloadTransfer.payloadChunk
			if case .bytes = header.type{
                guard header.hasTotalSize else { throw NearbyError.requiredFieldMissing("payloadHeader.totalSize") }
                if let payload = try payloadBuffers.append(id: header.id, size: header.totalSize, offset: chunk.offset,
                                                           bytes: chunk.body, final: (chunk.flags & 1) == 1) {
                    if !(try processBytesPayload(payload: payload, id: header.id)) {
                        try processTransferSetupFrame(Sharing_Nearby_Frame(serializedData: payload))
                    }
                }
			}else if case .file = header.type{
				try processFileChunk(frame: payloadTransfer)
            } else { throw NearbyError.protocolError("Unsupported payload type") }
		}else if offlineFrame.hasV1 && offlineFrame.v1.hasType, case .keepAlive = offlineFrame.v1.type{
			#if DEBUG
			print("Sent keep-alive")
			#endif
			sendKeepAlive(ack: true)
		}else{
			print("Unhandled encrypted offline frame")
		}
	}
	
	internal static func pinCodeFromAuthKey(_ key:SymmetricKey) -> String{
		var hash:Int=0
		var multiplier:Int=1
		let keyBytes:[UInt8]=key.withUnsafeBytes({
			return [UInt8]($0)
		})
		
		for _byte in keyBytes {
			let byte=Int(Int8(bitPattern: _byte))
			hash=(hash+byte*multiplier)%9973
			multiplier=(multiplier*31)%9973
		}
		
		return String(format: "%04d", abs(hash))
	}
	
	internal static func hkdfExtract(salt:Data, ikm:Data) -> Data{
		return HMAC<SHA256>.authenticationCode(for: ikm, using: SymmetricKey(data: salt)).withUnsafeBytes({return Data(bytes: $0.baseAddress!, count: $0.count)})
	}
	
	internal static func hkdfExpand(prk:Data, info:Data, length:Int) -> Data{
		var okm=Data()
		var t=Data()
		var i=0
		while okm.count<length{
			i=i+1
			let toDigest=t+info+Data([UInt8(truncatingIfNeeded: i)])
			t=HMAC<SHA256>.authenticationCode(for: toDigest, using: SymmetricKey(data: prk)).withUnsafeBytes({return Data(bytes: $0.baseAddress!, count: $0.count)})
			okm=okm+t
		}
		return okm.subdata(in: 0..<length)
	}
	
	internal static func hkdf(inputKeyMaterial:SymmetricKey, salt:Data, info:Data, outputByteCount:Int) -> SymmetricKey{
		if #available(macOS 11.0, *){
			return HKDF<SHA256>.deriveKey(inputKeyMaterial: inputKeyMaterial, salt: salt, info: info, outputByteCount: outputByteCount)
		}else{
			return SymmetricKey(data: hkdfExpand(prk: hkdfExtract(salt: salt, ikm: inputKeyMaterial.data()), info: info, length: outputByteCount))
		}
	}
	
	internal func finalizeKeyExchange(peerKey:Securemessage_GenericPublicKey) throws{
        guard peerKey.hasEcP256PublicKey, peerKey.type == .ecP256, let privateKey = privateKey,
              let clientInit = ukeyClientInitMsgData, let serverInit = ukeyServerInitMsgData else { throw NearbyError.requiredFieldMissing("P256 key exchange") }
        let point = peerKey.ecP256PublicKey
        guard point.hasX, point.hasY, (1...33).contains(point.x.count), (1...33).contains(point.y.count),
              (point.x.count < 33 || point.x.first == 0), (point.y.count < 33 || point.y.first == 0) else { throw NearbyError.protocolError("Invalid P256 coordinates") }
		
		let domain=Domain.instance(curve: .EC256r1)
		var clientX=peerKey.ecP256PublicKey.x
		var clientY=peerKey.ecP256PublicKey.y
		if clientX.count>32{
			clientX=clientX.suffix(32)
		}
		if clientY.count>32{
			clientY=clientY.suffix(32)
		}
		let key=try ECPublicKey(domain: domain, w: Point(BInt(magnitude: [UInt8](clientX)), BInt(magnitude: [UInt8](clientY))))
		
		let dhs=try privateKey.domain.multiplyPoint(key.w, privateKey.s).x.asMagnitudeBytes()
		var sha=SHA256()
		sha.update(data: dhs)
		let derivedSecretKey=Data(sha.finalize())
		
		var ukeyInfo=Data()
		ukeyInfo.append(clientInit)
		ukeyInfo.append(serverInit)
		let authString=NearbyConnection.hkdf(inputKeyMaterial: SymmetricKey(data: derivedSecretKey), salt: "UKEY2 v1 auth".data(using: .utf8)!, info: ukeyInfo, outputByteCount: 32)
		let nextSecret=NearbyConnection.hkdf(inputKeyMaterial: SymmetricKey(data: derivedSecretKey), salt: "UKEY2 v1 next".data(using: .utf8)!, info: ukeyInfo, outputByteCount: 32)
		
		authKey=authString
		pinCode=NearbyConnection.pinCodeFromAuthKey(authString)
		
		let salt:Data=Data([0x82, 0xAA, 0x55, 0xA0, 0xD3, 0x97, 0xF8, 0x83, 0x46, 0xCA, 0x1C,
							0xEE, 0x8D, 0x39, 0x09, 0xB9, 0x5F, 0x13, 0xFA, 0x7D, 0xEB, 0x1D,
							0x4A, 0xB3, 0x83, 0x76, 0xB8, 0x25, 0x6D, 0xA8, 0x55, 0x10])
		
		let d2dClientKey=NearbyConnection.hkdf(inputKeyMaterial: nextSecret, salt: salt, info: "client".data(using: .utf8)!, outputByteCount: 32)
		let d2dServerKey=NearbyConnection.hkdf(inputKeyMaterial: nextSecret, salt: salt, info: "server".data(using: .utf8)!, outputByteCount: 32)
		
		sha=SHA256()
		sha.update(data: "SecureMessage".data(using: .utf8)!)
		let smsgSalt=Data(sha.finalize())
		
		let clientKey=NearbyConnection.hkdf(inputKeyMaterial: d2dClientKey, salt: smsgSalt, info: "ENC:2".data(using: .utf8)!, outputByteCount: 32).withUnsafeBytes({return [UInt8]($0)})
		let clientHmacKey=NearbyConnection.hkdf(inputKeyMaterial: d2dClientKey, salt: smsgSalt, info: "SIG:1".data(using: .utf8)!, outputByteCount: 32)
		let serverKey=NearbyConnection.hkdf(inputKeyMaterial: d2dServerKey, salt: smsgSalt, info: "ENC:2".data(using: .utf8)!, outputByteCount: 32).withUnsafeBytes({return [UInt8]($0)})
		let serverHmacKey=NearbyConnection.hkdf(inputKeyMaterial: d2dServerKey, salt: smsgSalt, info: "SIG:1".data(using: .utf8)!, outputByteCount: 32)
		
		if isServer(){
			decryptKey=clientKey
			recvHmacKey=clientHmacKey
			encryptKey=serverKey
			sendHmacKey=serverHmacKey
		}else{
			decryptKey=serverKey
			recvHmacKey=serverHmacKey
			encryptKey=clientKey
			sendHmacKey=clientHmacKey
		}
	}
	
    // Only the receiver arms this after user consent, never during PIN confirmation.
    internal func startByteIdleTimeout(intervalNanoseconds: UInt64 = 30 * 1_000_000_000) {
        guard lifetime.state == .open, idleTimer == nil, intervalNanoseconds > 0 else { return }
        byteIdle = AQByteIdleDeadline(interval: intervalNanoseconds)
        byteIdle.start(at: DispatchTime.now().uptimeNanoseconds)
        let timer = DispatchSource.makeTimerSource(queue: NearbyConnection.dispatchQueue)
        timer.setEventHandler { [weak self] in
            guard let self = self, self.lifetime.state == .open, let deadline = self.byteIdle.deadline else { return }
            if self.byteIdle.expired(at: DispatchTime.now().uptimeNanoseconds) {
                self.lastError = NearbyError.canceled(reason: .timedOut)
                self.disconnect()
            } else { self.idleTimer?.schedule(deadline: DispatchTime(uptimeNanoseconds: deadline)) }
        }
        idleTimer = timer
        timer.schedule(deadline: DispatchTime(uptimeNanoseconds: byteIdle.deadline!))
        timer.resume()
    }

    private func noteReceivedBytes() {
        guard byteIdle.deadline != nil else { return }
        byteIdle.activity(at: DispatchTime.now().uptimeNanoseconds)
        if let deadline = byteIdle.deadline { idleTimer?.schedule(deadline: DispatchTime(uptimeNanoseconds: deadline)) }
    }

    private func finishConnection() {
        guard lifetime.finish() else { return }
        byteIdle.stop(); idleTimer?.cancel(); idleTimer = nil
        closeTimer?.cancel(); closeTimer = nil
        connection.stateUpdateHandler = nil
        connection.cancel()
        handleConnectionClosure()
    }

	internal func disconnect(){
        guard lifetime.beginClose(at: DispatchTime.now().uptimeNanoseconds, timeout: 3 * 1_000_000_000) else { return }
        byteIdle.stop(); idleTimer?.cancel(); idleTimer = nil
        let timer = DispatchSource.makeTimerSource(queue: NearbyConnection.dispatchQueue)
        timer.setEventHandler { [weak self] in
            guard let self = self, let deadline = self.lifetime.closeDeadline else { return }
            if self.lifetime.closeExpired(at: DispatchTime.now().uptimeNanoseconds) { self.finishConnection() }
            else { self.closeTimer?.schedule(deadline: DispatchTime(uptimeNanoseconds: deadline)) }
        }
        closeTimer = timer
        timer.schedule(deadline: DispatchTime(uptimeNanoseconds: lifetime.closeDeadline!)); timer.resume()
		connection.send(content: nil, isComplete: true, completion: .contentProcessed({ [weak self] _ in
            self?.finishConnection()
		}))
	}
	
	internal func sendDisconnectionAndDisconnect() throws{
		var offlineFrame=Location_Nearby_Connections_OfflineFrame()
		offlineFrame.version = .v1
		offlineFrame.v1.type = .disconnection
		offlineFrame.v1.disconnection=Location_Nearby_Connections_DisconnectionFrame()
		
		if encryptionDone{
			try encryptAndSendOfflineFrame(offlineFrame)
		}else{
			sendFrameAsync(try offlineFrame.serializedData())
		}
		disconnect()
	}
	
	internal func sendUkey2Alert(type:Securegcm_Ukey2Alert.AlertType){
		var alert=Securegcm_Ukey2Alert()
		alert.type=type
		var msg=Securegcm_Ukey2Message()
		msg.messageType = .alert
		msg.messageData = try! alert.serializedData()
		sendFrameAsync(try! msg.serializedData())
		disconnect()
	}
	
	internal func sendKeepAlive(ack:Bool){
		var offlineFrame=Location_Nearby_Connections_OfflineFrame()
		offlineFrame.version = .v1
		offlineFrame.v1.type = .keepAlive
		offlineFrame.v1.keepAlive.ack=ack
		
		do{
			if encryptionDone{
				try encryptAndSendOfflineFrame(offlineFrame)
			}else{
				sendFrameAsync(try offlineFrame.serializedData())
			}
		}catch{
			print("Error sending KEEP_ALIVE: \(AQSafeIncomingError(error))")
		}
	}
}

struct InternalFileInfo{
	let meta:FileMetadata
	let payloadID:Int64
	var destinationURL:URL
	var bytesTransferred:Int64=0
	var fileHandle:FileHandle?
	var progress:Progress?
	var created:Bool=false
    var identity:AQOwnedFileIdentity?
}
