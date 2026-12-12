import Foundation

@main struct AQP2PSessionTests {
 static func main() throws {
    let g = UUID(), other = UUID(), token = Data(repeating: 0x42, count: 32)
    do { _ = try AQP2PSession(generation:g,role:.sender,rawAuthenticationToken:token,outgoing:.content(.text("x"),id:0)); fatalError("zero ID accepted") } catch {}
    var sender = try AQP2PSession(generation:g, role:.sender, rawAuthenticationToken:token, outgoing:.files([
        .init(id:1,kind:.file,name:"one.txt",size:3,mimeType:"text/plain",url:URL(fileURLWithPath:"/tmp/one"),bytes:nil,parentFolder:"Album (2024)/Disc 1"),
        .init(id:2,kind:.file,name:"two.txt",size:2,mimeType:"text/plain",url:URL(fileURLWithPath:"/tmp/two"),bytes:nil)]))
    var receiver = try AQP2PSession(generation:g, role:.receiver, rawAuthenticationToken:token)
    func check(_ value: Bool) { precondition(value) }
    func firstControl(_ effects:[AQP2PSession.Effect]) -> Data {
        for e in effects { if case .sendControl(let data) = e { return data } }; fatalError("missing control")
    }
    func expectFailure(_ f: () throws -> Void) { do { try f(); fatalError("expected failure") } catch {} }
    func hasFinished(_ effects:[AQP2PSession.Effect]) -> Bool { effects.contains { if case .finished = $0 { return true }; return false } }
    func checkProgress(_ effects:[AQP2PSession.Effect], _ expected:Double) {
        guard let first = effects.first, case .progress(let fraction) = first else { fatalError("missing completion progress") }
        precondition(fraction == expected)
    }
    let randomID = Data(repeating:1,count:6), signature = Data(repeating:2,count:72)
    let s1 = firstControl(try sender.apply(generation:g,event:.start(secretID:randomID,signature:signature)))
    let r1 = firstControl(try receiver.apply(generation:g,event:.start(secretID:randomID,signature:signature)))
    precondition(sender.pin == "0755")
    check(try !Sharing_Nearby_Frame(serializedData: s1).v1.pairedKeyEncryption.hasQrCodeHandshakeData)
    if #available(macOS 13, *) {
        // P-256 generator point with odd Y; HKDF and HMAC vectors computed with
        // Python hashlib/hmac, and nonce || ciphertext || tag with Node AES-GCM.
        let prefix = "https://quickshare.google/qrcode"
        let encoded = "AAADaxfR8uEsQkf4vOblY6RA8ncDfYEt6zOg9KE5RdiYwpY"
        let url = prefix + "#key=" + encoded
        let badPoint = (Data([0, 0, 2]) + Data(repeating: 255, count: 32)).urlSafeBase64EncodedString()
        for bad in ["", url + "&key=" + encoded, prefix + "?key=" + encoded, prefix + "#key=" + badPoint,
                    prefix + "#key=AAAE" + encoded.dropFirst(4), url + "!", String(url.dropLast()),
                    url.replacingOccurrences(of: "https:", with: "http:"),
                    url.replacingOccurrences(of: "google/", with: "google.evil/"),
                    url.replacingOccurrences(of: "google/", with: "google@quickshare.google/")] {
            precondition(AQQRPairing.receiver(scanned: bad) == nil)
        }
        let known = AQQRPairing.receiver(scanned: url)!
        precondition(known.advertisingToken.base64EncodedString() == "uB+d6MXsqSPxKxU7yvSgaA==")
        check(try known.handshake(for: token).data.base64EncodedString() == "6w8airoCoRt1cyS6KFdsXg==")
        let cipher = Data(base64Encoded: "AAECAwQFBgcICQoLH8nu8Af26+ew7zOgNL8Z4FQBsONvpfWFuAM=")!
        var hidden = Data([0x12]) + Data(count: 16) + Data([1, UInt8(cipher.count)]) + cipher
        precondition(known.matchedName(in: EndpointInfo(data: hidden)!) == "Pixel 📱")
        hidden[hidden.count - 1] ^= 1
        precondition(known.matchedName(in: EndpointInfo(data: hidden)!) == nil)

        let display = AQQRPairing.sender()
        let scan = AQQRPairing.receiver(scanned: display.urlString)!
        let peer = EndpointInfo(name: String(repeating: "📱", count: 25), deviceType: .phone)
        let advertised = peer.serialize(qrToken: scan.advertisingToken)
        precondition(advertised.count <= 131)
        let info = EndpointInfo(data: advertised)!
        precondition(display.matchedName(in: info) == String(repeating: "📱", count: 23))
        precondition(AQQRPairing.sender().matchedName(in: info) == nil)
        precondition(display.matchedName(in: EndpointInfo(data: peer.serialize())!) == nil)
        precondition(EndpointInfo(data: advertised.dropLast()) == nil)

        let outgoing = AQP2PSession.Outgoing.content(.text("QR"), id: 18)
        expectFailure { _ = try AQP2PSession(generation: g, role: .receiver, rawAuthenticationToken: token, qr: display) }
        var qrSender = try AQP2PSession(generation: g, role: .sender, rawAuthenticationToken: token, outgoing: outgoing, qr: display)
        var qrReceiver = try AQP2PSession(generation: g, role: .receiver, rawAuthenticationToken: token, qr: scan)
        let start = AQP2PSession.Event.start(secretID: randomID, signature: signature)
        let offer = firstControl(try qrSender.apply(generation: g, event: start))
        let reply = firstControl(try qrReceiver.apply(generation: g, event: start))
        let encryption = try Sharing_Nearby_Frame(serializedData: offer).v1.pairedKeyEncryption
        precondition(encryption.qrCodeHandshakeData.count == 64 && encryption.signedData == signature)
        check(try Sharing_Nearby_Frame(serializedData: reply).v1.pairedKeyEncryption.qrCodeHandshakeData.count == 16)
        // A missing proof, replay from another connection or modified MAC may
        // not downgrade to a non-QR transfer, nor reveal the introduction.
        var noSignature = qrReceiver, noMAC = qrSender
        expectFailure { _ = try noSignature.apply(generation: g, event: .control(s1)) }
        expectFailure { _ = try noMAC.apply(generation: g, event: .control(r1)) }
        var replay = try AQP2PSession(generation: g, role: .receiver, rawAuthenticationToken: Data(count: 32), qr: scan)
        _ = try replay.apply(generation: g, event: start)
        expectFailure { _ = try replay.apply(generation: g, event: .control(offer)) }
        var altered = try Sharing_Nearby_Frame(serializedData: reply)
        altered.v1.pairedKeyEncryption.qrCodeHandshakeData[0] ^= 1
        var badMAC = qrSender
        expectFailure { _ = try badMAC.apply(generation: g, event: .control(altered.serializedData())) }
        let result = firstControl(try qrSender.apply(generation: g, event: .control(reply)))
        let response = firstControl(try qrReceiver.apply(generation: g, event: .control(offer)))
        _ = try qrReceiver.apply(generation: g, event: .control(result))
        let introduction = firstControl(try qrSender.apply(generation: g, event: .control(response)))
        let effects = try qrReceiver.apply(generation: g, event: .control(introduction))
        guard case .requestConsent(_, let pin) = effects.first else { fatalError("QR skipped consent") }
        precondition(pin.isEmpty && qrSender.pin.isEmpty)
        expectFailure { _ = try qrReceiver.apply(generation: g, event: .receivedBytes(id: 18, data: Data("QR".utf8))) }
        let grant = try qrReceiver.apply(generation: g, event: .consent(true))
        guard case .requestFileGrant = grant.first else { fatalError("QR skipped ingress gate") }
        print("Quick Share QR vectors, parsing, discovery, mutual proofs and consent PASS")
    }
    let r2 = firstControl(try receiver.apply(generation:g,event:.control(s1)))
    let s2 = firstControl(try sender.apply(generation:g,event:.control(r1)))
    check(try receiver.apply(generation:g,event:.control(s2)).isEmpty)
    var aux = Sharing_Nearby_Frame(); aux.version = .v1; aux.v1.type = .progressUpdate
    check(try receiver.apply(generation:g,event:.control(aux.serializedData())).isEmpty && receiver.phase == .introduction)
    var preResponse = Sharing_Nearby_Frame(); preResponse.version = .v1; preResponse.v1.type = .response
    preResponse.v1.connectionResponse.status = .accept
    check(try receiver.apply(generation:g,event:.control(preResponse.serializedData())).isEmpty && receiver.phase == .introduction)
    var rejected = receiver; preResponse.v1.connectionResponse.status = .reject
    _ = try rejected.apply(generation:g,event:.control(preResponse.serializedData()))
    precondition(rejected.phase == .failed)
    var malformed = receiver; preResponse.v1.connectionResponse.clearStatus()
    expectFailure { _ = try malformed.apply(generation:g,event:.control(preResponse.serializedData())) }
    var early = try AQP2PSession(generation:g,role:.receiver,rawAuthenticationToken:token)
    _ = try early.apply(generation:g,event:.start(secretID:randomID,signature:signature))
    preResponse.v1.connectionResponse.status = .accept
    expectFailure { _ = try early.apply(generation:g,event:.control(preResponse.serializedData())) }
    let intro = firstControl(try sender.apply(generation:g,event:.control(r2)))
    let folderIntro = try Sharing_Nearby_Frame(serializedData: intro)
    precondition(folderIntro.v1.introduction.fileMetadata[0].parentFolder == "Album (2024)/Disc 1")
    precondition(!folderIntro.v1.introduction.fileMetadata[1].hasParentFolder)
    for invalid in ["../outside", "a/../b", "/absolute", "a\\b", "a\0b", "C:/folder", String(repeating:"a", count:256)] {
        var bad = folderIntro, target = receiver
        bad.v1.introduction.fileMetadata[0].parentFolder = invalid
        expectFailure { _ = try target.apply(generation:g, event:.control(bad.serializedData())) }
    }
    var folders = folderIntro, nested = receiver
    folders.v1.introduction.fileMetadata[1].name = "one.txt"
    folders.v1.introduction.fileMetadata[1].parentFolder = "Album (2024)//./Disc 2/"
    _ = try nested.apply(generation:g, event:.control(folders.serializedData()))
    precondition(nested.items.map(\.relativePath) == ["Album (2024)/Disc 1/one.txt", "Album (2024)/Disc 2/one.txt"])
    var zeroIntro = try Sharing_Nearby_Frame(serializedData:intro); zeroIntro.v1.introduction.fileMetadata[0].payloadID = 0
    var zeroReceiver = receiver
    expectFailure { _ = try zeroReceiver.apply(generation:g,event:.control(zeroIntro.serializedData())) }
    var duplicateIntro = try Sharing_Nearby_Frame(serializedData:intro); duplicateIntro.v1.introduction.fileMetadata[1].payloadID = 1
    var duplicateReceiver = receiver
    expectFailure { _ = try duplicateReceiver.apply(generation:g,event:.control(duplicateIntro.serializedData())) }
    let request = try receiver.apply(generation:g,event:.control(intro))
    if case .requestConsent(let items, let pin) = request[0] { precondition(items.count == 2 && pin == sender.pin) } else { fatalError() }
    expectFailure { _ = try receiver.apply(generation:g,event:.receivedBytes(id:1,data:Data("one".utf8))) }
    check(try receiver.apply(generation:other,event:.consent(true)).isEmpty && receiver.phase == .consent)
    let granting = try receiver.apply(generation:g,event:.consent(true))
    if case .requestFileGrant(let files) = granting[0] { precondition(files.count == 2) } else { fatalError() }
    expectFailure { _ = try receiver.apply(generation:g,event:.receivedFile(id:1,url:URL(fileURLWithPath:"/tmp/x"),size:3)) }
    var denied = receiver
    _ = try denied.apply(generation:g,event:.grant(false))
    precondition(denied.phase == .failed)
    let accept = firstControl(try receiver.apply(generation:g,event:.grant(true)))
    check(try sender.apply(generation:g,event:.control(accept)).count == 2)
    expectFailure { _ = try receiver.apply(generation:g,event:.progress(id:1,bytes:4)) }
    let progress = try receiver.apply(generation:g,event:.progress(id:1,bytes:2))
    if case .progress(let fraction) = progress[0] { precondition(fraction == 0.4) } else { fatalError() }
    expectFailure { _ = try receiver.apply(generation:g,event:.progress(id:1,bytes:1)) }
    expectFailure { _ = try receiver.apply(generation:g,event:.receivedBytes(id:9,data:Data("one".utf8))) }
    expectFailure { _ = try receiver.apply(generation:g,event:.receivedBytes(id:1,data:Data("x".utf8))) }
    if case .receivedFileBytes(let id, _) = try receiver.apply(generation:g,event:.receivedBytes(id:1,data:Data("one".utf8)))[0] { precondition(id == 1) } else { fatalError() }
    var failedSave = receiver
    _ = try failedSave.apply(generation:g,event:.saved(id:1,success:false))
    precondition(failedSave.phase == .failed)
    checkProgress(try receiver.apply(generation:g,event:.payloadSucceeded(id:1)), 0.6)
    _ = try receiver.apply(generation:g,event:.saved(id:1,success:true))
    _ = try receiver.apply(generation:g,event:.receivedFile(id:2,url:URL(fileURLWithPath:"/tmp/two"),size:2))
    _ = try receiver.apply(generation:g,event:.saved(id:2,success:true))
    let receivedAll = try receiver.apply(generation:g,event:.payloadSucceeded(id:2))
    checkProgress(receivedAll, 1)
    check(hasFinished(receivedAll))
    checkProgress(try sender.apply(generation:g,event:.payloadSucceeded(id:1)), 0.6)
    let sentAll = try sender.apply(generation:g,event:.payloadSucceeded(id:2))
    checkProgress(sentAll, 1)
    check(!hasFinished(sentAll) && sender.phase == .waitingForPeer)
    var badClose = sender
    _ = try badClose.apply(generation:g,event:.peerDisconnected(knownFailure:true))
    precondition(badClose.phase == .failed)
    check(hasFinished(try sender.apply(generation:g,event:.peerDisconnected(knownFailure:false))))
    for content in [AQOutgoingContent.text("12345678901234567890"), .text("こんにちは"), .urls([URL(string:"https://example.invalid/a")!])] {
        var s = try AQP2PSession(generation:g,role:.sender,rawAuthenticationToken:token,outgoing:.content(content,id:77))
        var r = try AQP2PSession(generation:g,role:.receiver,rawAuthenticationToken:token)
        let a = firstControl(try s.apply(generation:g,event:.start(secretID:randomID,signature:signature)))
        let b = firstControl(try r.apply(generation:g,event:.start(secretID:randomID,signature:signature)))
        let c = firstControl(try r.apply(generation:g,event:.control(a)))
        let d = firstControl(try s.apply(generation:g,event:.control(b)))
        _ = try r.apply(generation:g,event:.control(d))
        let e = firstControl(try s.apply(generation:g,event:.control(c)))
        let textMetadata = try Sharing_Nearby_Frame(serializedData:e).v1.introduction.textMetadata[0]
        precondition(textMetadata.hasID && textMetadata.id == 77 && textMetadata.payloadID == 77)
        _ = try r.apply(generation:g,event:.control(e))
        let grant = try r.apply(generation:g,event:.consent(true))
        if case .requestFileGrant(let items) = grant[0] { precondition(items.count == 1) } else { fatalError() }
        expectFailure { _ = try r.apply(generation:g,event:.receivedBytes(id:77,data:Data("x".utf8))) }
        let response = firstControl(try r.apply(generation:g,event:.grant(true)))
        let send = try s.apply(generation:g,event:.control(response))
        guard case .sendBytes(let id, let bytes) = send[0] else { fatalError() }
        guard case .receivedText(let receivedID, _, _) = try r.apply(generation:g,event:.receivedBytes(id:id,data:bytes))[0] else { fatalError() }
        precondition(receivedID == 77)
        let lastBytes = Int64(bytes.count * 85 / 100)
        checkProgress(try s.apply(generation:g,event:.progress(id:id,bytes:lastBytes)), Double(lastBytes) / Double(bytes.count))
        checkProgress(try r.apply(generation:g,event:.progress(id:id,bytes:lastBytes)), Double(lastBytes) / Double(bytes.count))
        let senderSuccess = try s.apply(generation:g,event:.payloadSucceeded(id:id))
        checkProgress(senderSuccess, 1)
        check(!hasFinished(senderSuccess) && s.phase == .waitingForPeer)
        let receiverSuccess = try r.apply(generation:g,event:.payloadSucceeded(id:id))
        checkProgress(receiverSuccess, 1)
        check(!hasFinished(receiverSuccess) && r.phase == .payload)
        check(hasFinished(try r.apply(generation:g,event:.saved(id:id,success:true))))
    }
    let media: [AQP2PSession.Item] = [
        .init(id:-11,kind:.file,name:"a.png",size:1,mimeType:"image/png",url:URL(fileURLWithPath:"/tmp/a.png"),bytes:nil),
        .init(id:12,kind:.file,name:"b.mp4",size:1,mimeType:"video/mp4",url:URL(fileURLWithPath:"/tmp/b.mp4"),bytes:nil),
        .init(id:13,kind:.file,name:"c.mp3",size:1,mimeType:"audio/mpeg",url:URL(fileURLWithPath:"/tmp/c.mp3"),bytes:nil),
        .init(id:14,kind:.file,name:"d.apk",size:1,mimeType:"application/octet-stream",url:URL(fileURLWithPath:"/tmp/d.apk"),bytes:nil),
        .init(id:15,kind:.file,name:"e.txt",size:1,mimeType:"text/plain",url:URL(fileURLWithPath:"/tmp/e.txt"),bytes:nil)]
    var mediaSender = try AQP2PSession(generation:g,role:.sender,rawAuthenticationToken:token,outgoing:.files(media))
    _ = try mediaSender.apply(generation:g,event:.start(secretID:randomID,signature:signature))
    _ = try mediaSender.apply(generation:g,event:.control(r1))
    let mediaIntro = try Sharing_Nearby_Frame(serializedData:firstControl(try mediaSender.apply(generation:g,event:.control(r2))))
    precondition(mediaIntro.v1.introduction.fileMetadata.map(\.type) == [.image,.video,.audio,.androidApp,.unknown])
    let fileMetadata = mediaIntro.v1.introduction.fileMetadata
    precondition(fileMetadata.allSatisfy { $0.hasID && $0.id != 0 })
    let attachmentPayloadMap = Dictionary(uniqueKeysWithValues: fileMetadata.map { ($0.id, $0.payloadID) })
    precondition(media.allSatisfy { attachmentPayloadMap[$0.id] == $0.id })
    var emptySender = try AQP2PSession(generation:g,role:.sender,rawAuthenticationToken:token,outgoing:.files([
        .init(id:88,kind:.file,name:"empty.bin",size:0,mimeType:"application/octet-stream",url:URL(fileURLWithPath:"/tmp/empty.bin"),bytes:nil)]))
    _ = try emptySender.apply(generation:g,event:.start(secretID:randomID,signature:signature))
    _ = try emptySender.apply(generation:g,event:.control(r1))
    _ = try emptySender.apply(generation:g,event:.control(r2))
    _ = try emptySender.apply(generation:g,event:.control(accept))
    checkProgress(try emptySender.apply(generation:g,event:.progress(id:88,bytes:0)), 0)
    let emptySuccess = try emptySender.apply(generation:g,event:.payloadSucceeded(id:88))
    checkProgress(emptySuccess, 1)
    check(!hasFinished(emptySuccess) && emptySender.phase == .waitingForPeer)
    var timedOut = try AQP2PSession(generation:g,role:.receiver,rawAuthenticationToken:token)
    _ = try timedOut.apply(generation:g,event:.timeout)
    precondition(timedOut.phase == .failed)
    var cancelled = try AQP2PSession(generation:g,role:.receiver,rawAuthenticationToken:token)
    _ = try cancelled.apply(generation:g,event:.start(secretID:randomID,signature:signature))
    let cancelEffects = try cancelled.apply(generation:g,event:.cancel)
    let cancelFrame = try Sharing_Nearby_Frame(serializedData:firstControl(cancelEffects))
    precondition(cancelFrame.v1.type == .cancel && cancelled.phase == .failed)
    print("AQP2PSession real-protobuf multi-file, 85%-to-success progress, consent/grant, lifecycle, UTF-8/URL and generation PASS")
 }
}
