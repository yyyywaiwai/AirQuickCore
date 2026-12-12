// QR handshake only: adapted from jpgjm/QSProbe (GNU GPL v3.0, GPL-3.0-only)
// https://github.com/jpgjm/QSProbe/tree/3610bb3c3faa205cb2313fb01f2dec4c138dd610/Source/Protocol
// https://github.com/yyyywaiwai/AirQuickApp/issues/6#issuecomment-7561176166
// Modified for AirQuick on 2026-12-12: require QR proof before introduction
// and keep explicit consent. No warranty; see licenses/GPL-3.0-only.txt.
// SPDX-License-Identifier: AGPL-3.0-only AND GPL-3.0-only

import Foundation

// Sharing protocol only. The SDK owns encryption and the pre-consent FILE ingress gate.
struct AQP2PSession {
    enum Role { case sender, receiver }
    enum Phase: Int { case pairedEncryption, pairedResult, introduction, consent, granting, payload, waitingForPeer, finished, failed }
    enum Kind { case file, text, url }
    struct Item {
        let id: Int64
        let kind: Kind
        let name: String
        let size: Int64
        let mimeType: String
        let url: URL?
        let bytes: Data?
        var parentFolder: String = ""
        var relativePath: String { parentFolder.isEmpty ? name : parentFolder + "/" + name }
    }
    enum Outgoing { case files([Item]), content(AQOutgoingContent, id: Int64) }
    enum Event {
        case start(secretID: Data, signature: Data)
        case control(Data)
        case consent(Bool)
        case grant(Bool)
        case receivedFile(id: Int64, url: URL, size: Int64)
        case receivedBytes(id: Int64, data: Data)
        case payloadSucceeded(id: Int64)
        case saved(id: Int64, success: Bool)
        case progress(id: Int64, bytes: Int64)
        case peerDisconnected(knownFailure: Bool)
        case cancel, timeout
    }
    enum Effect {
        case sendControl(Data)
        case requestConsent(items: [Item], pin: String)
        case requestFileGrant(items: [Item])
        case sendFile(id: Int64, url: URL, relativePath: String)
        case sendBytes(id: Int64, data: Data)
        case receivedFile(id: Int64, url: URL)
        case receivedFileBytes(id: Int64, data: Data)
        case receivedText(id: Int64, text: String, kind: Kind)
        case progress(Double)
        case disconnect, finished, failed, cancelled, declined, timedOut
    }
    enum Failure: Error { case invalidToken, invalidState, invalidFrame, unsupported, invalidPayload }

    let generation: UUID
    let role: Role
    let pin: String
    private var qrHandshake: AQQRPairing.Handshake?
    private(set) var phase: Phase = .pairedEncryption
    private(set) var items: [Item]
    private var started = false
    private var received = Set<Int64>()
    private var succeeded = Set<Int64>()
    private var saved = Set<Int64>()
    private var transferred: [Int64: Int64] = [:]

    // Google Nearby PayloadManager::ProcessDataPacket explicitly rejects ID 0.
    init(generation: UUID, role: Role, rawAuthenticationToken: Data, outgoing: Outgoing? = nil, qr: AQQRPairing? = nil) throws {
        guard rawAuthenticationToken.count == 32 else { throw Failure.invalidToken }
        self.generation = generation; self.role = role
        if let qr {
            guard qr.isSender == (role == .sender) else { throw Failure.invalidState }
            qrHandshake = try qr.handshake(for: rawAuthenticationToken)
            pin = "" // Android does not display a comparison code for QR transfers.
        } else {
            pin = Self.pinCode(rawAuthenticationToken)
        }
        switch (role, outgoing) {
        case (.receiver, nil): items = []
        case (.sender, .some(.files(let files))):
            guard !files.isEmpty, files.count <= 1024,
                  files.allSatisfy({ $0.id != 0 && $0.kind == .file && AQFolderTransfer.validName($0.name) && AQFolderTransfer.normalized($0.parentFolder) == $0.parentFolder && $0.size >= 0 && Self.localFileURL($0.url) && $0.bytes == nil }),
                  Set(files.map(\.id)).count == files.count else { throw Failure.unsupported }
            items = files
        case (.sender, .some(.content(let content, let id))):
            guard id != 0, content.isValid, let payload = content.textPayload else { throw Failure.unsupported }
            items = [Item(id: id, kind: payload.kind == .url ? .url : .text, name: payload.title,
                          size: Int64(payload.bytes.count), mimeType: "text/plain", url: nil, bytes: payload.bytes)]
        default: throw Failure.unsupported
        }
    }
    private static func localFileURL(_ url: URL?) -> Bool {
        guard let url = url, url.isFileURL else { return false }
        return url.host == nil || url.host!.isEmpty || url.host!.lowercased() == "localhost"
    }
    private static func pinCode(_ token: Data) -> String {
        var hash = 0, multiplier = 1
        for byte in token { hash = (hash + Int(Int8(bitPattern: byte)) * multiplier) % 9973; multiplier = (multiplier * 31) % 9973 }
        return String(format: "%04d", abs(hash))
    }
    private static func frame(_ type: Sharing_Nearby_V1Frame.FrameType) -> Sharing_Nearby_Frame {
        var result = Sharing_Nearby_Frame(); result.version = .v1; result.v1.type = type; return result
    }
    private func response(_ status: Sharing_Nearby_ConnectionResponseFrame.Status) throws -> Effect {
        var f = Self.frame(.response); f.v1.connectionResponse.status = status
        return .sendControl(try f.serializedData())
    }
    private mutating func fail() -> [Effect] { phase = .failed; return [.failed, .disconnect] }
    mutating func apply(generation: UUID, event: Event) throws -> [Effect] {
        guard generation == self.generation else { return [] }
        guard phase != .finished && phase != .failed else { return [] }
        switch event {
        case .start(let secret, let signature):
            guard !started, phase == .pairedEncryption, secret.count == 6, signature.count == 72 else { throw Failure.invalidState }
            started = true
            var f = Self.frame(.pairedKeyEncryption); f.v1.pairedKeyEncryption.secretIDHash = secret; f.v1.pairedKeyEncryption.signedData = signature
            if let qrHandshake { f.v1.pairedKeyEncryption.qrCodeHandshakeData = qrHandshake.data }
            return [.sendControl(try f.serializedData())]
        case .control(let bytes):
            guard started, bytes.count <= 1024 * 1024 else { throw Failure.invalidFrame }
            let f = try Sharing_Nearby_Frame(serializedData: bytes)
            guard f.hasVersion, f.version == .v1, f.hasV1, f.v1.hasType else { throw Failure.invalidFrame }
            if f.v1.type == .cancel { phase = .failed; return [.cancelled, .disconnect] }
            if [.introduction, .consent, .granting, .payload, .waitingForPeer].contains(phase),
               f.v1.type == .certificateInfo || f.v1.type == .progressUpdate { return [] }
            if role == .receiver, [.introduction, .consent, .granting, .payload].contains(phase), f.v1.type == .response {
                guard f.v1.hasConnectionResponse, f.v1.connectionResponse.hasStatus else { throw Failure.invalidFrame }
                switch f.v1.connectionResponse.status {
                case .accept: return []
                case .reject, .notEnoughSpace, .unsupportedAttachmentType, .timedOut: phase = .failed; return [.declined, .disconnect]
                default: throw Failure.invalidFrame
                }
            }
            switch phase {
            case .pairedEncryption:
                guard f.v1.type == .pairedKeyEncryption, f.v1.hasPairedKeyEncryption else { throw Failure.invalidFrame }
                if let handshake = qrHandshake {
                    guard handshake.verify(f.v1.pairedKeyEncryption.qrCodeHandshakeData) else { throw Failure.invalidToken }
                    qrHandshake = nil
                }
                // QR possession is not Google account identity verification.
                phase = .pairedResult; var result = Self.frame(.pairedKeyResult); result.v1.pairedKeyResult.status = .unable
                return [.sendControl(try result.serializedData())]
            case .pairedResult:
                guard f.v1.type == .pairedKeyResult, f.v1.hasPairedKeyResult, f.v1.pairedKeyResult.hasStatus,
                      f.v1.pairedKeyResult.status == .unable || f.v1.pairedKeyResult.status == .success else { throw Failure.invalidFrame }
                phase = .introduction
                guard role == .sender else { return [] }
                var intro = Self.frame(.introduction)
                if items[0].kind == .file {
                    intro.v1.introduction.fileMetadata = items.map { item in
                        var m = Sharing_Nearby_FileMetadata(); m.id = item.id; m.payloadID = item.id; m.name = item.name; m.size = item.size; m.mimeType = item.mimeType
                        if !item.parentFolder.isEmpty { m.parentFolder = item.parentFolder }
                        if item.mimeType.hasPrefix("image/") { m.type = .image }
                        else if item.mimeType.hasPrefix("video/") { m.type = .video }
                        else if item.mimeType.hasPrefix("audio/") { m.type = .audio }
                        else if item.name.lowercased().hasSuffix(".apk") { m.type = .androidApp }
                        else { m.type = .unknown }; return m
                    }
                } else {
                    let i = items[0]
                    let p = AQOutgoingTextPayload(kind: i.kind == .url ? .url : .plain, title: i.name, bytes: i.bytes!)
                    intro.v1.introduction.textMetadata = [AQMakeTextMetadata(p, id: i.id)]
                }
                phase = .consent
                return [.sendControl(try intro.serializedData())]
            case .introduction:
                guard role == .receiver, f.v1.type == .introduction, f.v1.hasIntroduction else { throw Failure.invalidFrame }
                let intro = f.v1.introduction
                if !intro.fileMetadata.isEmpty && intro.textMetadata.isEmpty {
                    guard intro.fileMetadata.count <= 1024 else { throw Failure.unsupported }
                    var ids = Set<Int64>(); var parsed: [Item] = []
                    for m in intro.fileMetadata {
                        guard m.hasPayloadID, m.payloadID != 0, ids.insert(m.payloadID).inserted, m.hasSize, m.size >= 0, m.hasName,
                              AQFolderTransfer.validName(m.name), let folder = AQFolderTransfer.normalized(m.parentFolder) else { throw Failure.invalidFrame }
                        parsed.append(Item(id: m.payloadID, kind: .file, name: m.name, size: m.size, mimeType: m.mimeType, url: nil, bytes: nil, parentFolder: folder))
                    }
                    items = parsed
                } else if intro.fileMetadata.isEmpty && intro.textMetadata.count == 1 {
                    let m = intro.textMetadata[0]
                    guard m.hasPayloadID, m.payloadID != 0, m.hasType, m.hasSize, m.size > 0, m.size <= 4 * 1024 * 1024,
                          m.type == .text || m.type == .url else { throw Failure.unsupported }
                    items = [Item(id: m.payloadID, kind: m.type == .url ? .url : .text, name: m.textTitle, size: m.size, mimeType: "text/plain", url: nil, bytes: nil)]
                } else { throw Failure.unsupported }
                phase = .consent; return [.requestConsent(items: items, pin: pin)]
            case .consent:
                guard role == .sender, f.v1.type == .response, f.v1.hasConnectionResponse, f.v1.connectionResponse.hasStatus else { throw Failure.invalidFrame }
                switch f.v1.connectionResponse.status {
                case .accept: break
                case .reject, .notEnoughSpace, .unsupportedAttachmentType, .timedOut: phase = .failed; return [.declined, .disconnect]
                default: throw Failure.invalidFrame
                }
                phase = .payload
                return items.map { $0.kind == .file ? .sendFile(id: $0.id, url: $0.url!, relativePath: $0.relativePath) : .sendBytes(id: $0.id, data: $0.bytes!) }
            default: throw Failure.invalidState
            }
        case .consent(let accepted):
            guard role == .receiver, phase == .consent else { throw Failure.invalidState }
            if !accepted { let effect = try response(.reject); phase = .failed; return [effect, .declined, .disconnect] }
            // The SDK must authorize every payload ID before an ACCEPT, including text/URL.
            phase = .granting; return [.requestFileGrant(items: items)]
        case .grant(let granted):
            guard role == .receiver, phase == .granting else { throw Failure.invalidState }
            guard granted else { let effect = try response(.reject); phase = .failed; return [effect, .failed, .disconnect] }
            phase = .payload; return [try response(.accept)]
        case .receivedFile(let id, let url, let size):
            guard role == .receiver, phase == .payload, let i = items.first(where: { $0.id == id }), i.kind == .file,
                  url.isFileURL, size == i.size, received.insert(id).inserted else { throw Failure.invalidPayload }
            return [.receivedFile(id: id, url: url)]
        case .receivedBytes(let id, let data):
            guard role == .receiver, phase == .payload, let i = items.first(where: { $0.id == id }),
                  data.count <= 4 * 1024 * 1024, Int64(data.count) == i.size, !received.contains(id) else { throw Failure.invalidPayload }
            if i.kind == .file { received.insert(id); return [.receivedFileBytes(id: id, data: data)] }
            guard let text = String(data: data, encoding: .utf8) else { throw Failure.invalidPayload }
            if i.kind == .url {
                guard let url = URL(string: text), let scheme = url.scheme?.lowercased(), (scheme == "http" || scheme == "https"), let host = url.host, !host.isEmpty else { throw Failure.invalidPayload }
            }
            received.insert(id)
            return [.receivedText(id: id, text: text, kind: i.kind)]
        case .payloadSucceeded(let id):
            guard phase == .payload, let item = items.first(where: { $0.id == id }), succeeded.insert(id).inserted else { throw Failure.invalidPayload }
            // The SDK can omit the last progress update before reporting success.
            transferred[id] = item.size
            return [progressEffect()] + completeIfReady()
        case .saved(let id, let success):
            guard role == .receiver, phase == .payload, received.contains(id), !saved.contains(id) else { throw Failure.invalidPayload }
            guard success else { return fail() }
            saved.insert(id); return completeIfReady()
        case .progress(let id, let bytes):
            guard phase == .payload, let item = items.first(where: { $0.id == id }), bytes >= 0, bytes <= item.size, bytes >= transferred[id, default: 0] else { throw Failure.invalidPayload }
            transferred[id] = bytes
            return [progressEffect()]
        case .peerDisconnected(let knownFailure):
            // SDK disconnected after local payload success is a completion candidate, not proof of FIN or remote persistence.
            guard role == .sender, phase == .waitingForPeer, !knownFailure else { return fail() }
            phase = .finished; return [.finished]
        case .cancel:
            phase = .failed
            guard started else { return [.cancelled, .disconnect] }
            return [.sendControl(try Self.frame(.cancel).serializedData()), .cancelled, .disconnect]
        case .timeout: phase = .failed; return [.timedOut, .disconnect]
        }
    }
    private func progressEffect() -> Effect {
        let total = items.reduce(0.0) { $0 + Double($1.size) }
        let done = transferred.values.reduce(0.0) { $0 + Double($1) }
        return .progress(total > 0 ? min(1, done / total) : (succeeded.count == items.count ? 1 : 0))
    }
    private mutating func completeIfReady() -> [Effect] {
        guard succeeded.count == items.count else { return [] }
        if role == .sender { phase = .waitingForPeer; return [] }
        guard saved.count == items.count else { return [] }
        phase = .finished; return [.finished, .disconnect]
    }
}
