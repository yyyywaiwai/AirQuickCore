import Foundation
import os

private let bridgeCoreLog = OSLog(subsystem: "dev.airquick.core", category: "bridge")
private func aqBridgeLog(_ format: String, _ args: CVarArg...) {
    let message = String(format: format, arguments: args)
    #if os(iOS)
    os_log("%{public}@", log: bridgeCoreLog, type: .default, message)
    #else
    NSLog("%@", message)
    #endif
}

#if AIRQUICK_P2P_TRANSPORT && (!canImport(NearbyConnections) || !AIRQUICK_P2P_SDK_GATE || !AIRQUICK_P2P_PUBLISH_ACK || !AIRQUICK_P2P_EPOCH_OPERATIONS)
#error("P2P transport requires the complete Nearby SDK gate, publication and epoch-operation graph")
#endif

func AQOutgoingURLsAreSupported(_ urls: [URL]) -> Bool {
    guard !urls.isEmpty else { return false }
    if urls.allSatisfy({ url in
        guard url.isFileURL else { return false }
        guard let host = url.host, !host.isEmpty else { return true }
        return host.lowercased() == "localhost"
    }) { return true }
    guard urls.count == 1, let url = urls.first, !url.isFileURL,
          let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
          let host = url.host, !host.isEmpty, url.absoluteString.utf8.count <= 4 * 1024 * 1024 else { return false }
    return true
}

// A transfer is either files/a single URL or one text body; mixed payloads are not supported.
enum AQOutgoingContent {
    case urls([URL])
    case text(String)

    var isValid: Bool {
        switch self {
        case .urls(let urls): return AQOutgoingURLsAreSupported(urls)
        case .text(let text): return !text.isEmpty && text.utf8.count <= 4 * 1024 * 1024
        }
    }

    var textPayload: AQOutgoingTextPayload? {
        switch self {
        case .urls(let urls):
            guard AQOutgoingURLsAreSupported(urls), urls.count == 1, !urls[0].isFileURL else { return nil }
            return AQOutgoingTextPayload(kind: .url, title: urls[0].host ?? "URL", bytes: Data(urls[0].absoluteString.utf8))
        case .text(let text):
            guard isValid else { return nil }
            return AQOutgoingTextPayload(kind: .plain, title: "Text", bytes: Data(text.utf8))
        }
    }
}

struct AQOutgoingTextPayload {
    enum Kind { case plain, url }
    let kind: Kind
    let title: String
    let bytes: Data
}

// Only fixed strings are emitted; error descriptions can contain untrusted data.
func AQSafeIncomingError(_ error: Error?) -> String {
    guard let error = error else { return "none" }
    guard let nearby = error as? NearbyError else { return "other" }
    switch nearby {
    case .ukey2: return "ukey2"
    case .inputOutput: return "input_output"
    case .canceled(let reason):
        switch reason {
        case .userRejected: return "cancel_user_rejected"
        case .userCanceled: return "cancel_user_canceled"
        case .notEnoughSpace: return "cancel_no_space"
        case .unsupportedType: return "cancel_unsupported"
        case .timedOut: return "cancel_timeout"
        }
    case .requiredFieldMissing(let field):
        switch field {
        case "connectionRequest.endpointInfo": return "missing_connection_endpoint"
        case "clientInit ukey2message.type|data": return "missing_client_init"
        case "clientFinish ukey2message.type|data": return "missing_client_finish"
        case "ukey2clientFinish.publicKey": return "missing_client_public_key"
        case "shareNearbyFrame.v1.pairedKeyEncryption": return "missing_paired_encryption"
        case "shareNearbyFrame.v1.pairedKeyResult": return "missing_paired_result"
        case "shareNearbyFrame.v1.introduction": return "missing_introduction"
        case "response.status": return "missing_response_status"
        case "payloadHeader.type|id": return "missing_payload_header"
        case "payloadTransfer.payloadChunk|offset|flags": return "missing_payload_chunk"
        case "payloadHeader.totalSize": return "missing_payload_size"
        default: return "missing_field_other"
        }
    case .protocolError(let message):
        switch message {
        case "Transfer interrupted": return "transfer_interrupted"
        case "Unexpected packet length": return "packet_length"
        case "Invalid payload size": return "payload_size"
        case "Too many concurrent payloads": return "payload_count"
        case "Invalid payload chunk": return "payload_chunk"
        case "Truncated payload": return "payload_truncated"
        case "Invalid message authentication": return "authentication"
        case "Invalid encrypted message": return "encrypted_message"
        case "Decryption failed": return "decryption"
        case "Invalid file metadata": return "file_metadata"
        case "Too many files": return "file_count"
        case "Invalid text size": return "text_size"
        case "File data before consent": return "file_before_consent"
        case "File size changed": return "file_size_changed"
        case "Transferred file size exceeds previously specified value": return "file_size_overrun"
        case "Truncated file": return "file_truncated"
        case "Invalid URL payload": return "url_payload"
        case "Invalid URL metadata": return "url_metadata"
        case "Mixed incoming content": return "mixed_content"
        case "Invalid bytes payload size or state": return "bytes_payload"
        case "Unknown response status": return "response_status"
        case "Endpoint info too short", "Endpoint info too short to contain the device name": return "endpoint_length"
        case "Device name is not valid UTF-8": return "endpoint_encoding"
        case "Invalid P256 coordinates": return "p256_coordinates"
        case "Sequence exhausted": return "sequence_exhausted"
        case "Invalid encryption state": return "encryption_state"
        case "Encryption failed": return "encryption_failed"
        default:
            if message.hasPrefix("Unexpected frame type ") { return "unexpected_frame" }
            if message.hasPrefix("Wrong sequence number.") { return "sequence_mismatch" }
            if message.hasPrefix("File payload ID ") { return "unknown_file_payload" }
            if message.hasPrefix("Invalid offset into file ") { return "file_offset" }
            return "protocol_other"
        }
    }
}

// Linearizes a native cancel against the irreversible batch-publication decision.
// The lock is never held while calling private framework methods or the main queue.
final class AQPublicationArbiter {
    private enum State { case active, cancelClaimed, publishing }
    private let lock = NSLock()
    private var states: [String: State] = [:]
    private var nativeAttached = Set<String>()
    @discardableResult func register(_ id: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard states[id] == nil else { return false }
        states[id] = .active; return true
    }
    func attachNative(_ id: String) { lock.lock(); defer { lock.unlock() }; if states[id] != nil { nativeAttached.insert(id) } }
    func claimCancel(_ id: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard let state = states[id] else { return true } // LAN / unknown: preserve original.
        if state == .publishing { return false }
        states[id] = .cancelClaimed; return true
    }
    func beginPublication(_ id: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard states[id] == .active else { return false }
        states[id] = .publishing; return true
    }
    func clearUnlessAttached(_ id: String) {
        lock.lock(); defer { lock.unlock() }
        if !nativeAttached.contains(id) { states.removeValue(forKey: id) }
    }
    func release(_ id: String) {
        lock.lock(); defer { lock.unlock() }
        nativeAttached.remove(id); states.removeValue(forKey: id)
    }
}

// Backend callbacks and all bridge entry points are serialized on the main queue.
protocol AQP2PTransporting: AnyObject {
    var onDevices: (([RemoteDeviceInfo]) -> Void)? { get set }
    var onTransfer: (([String: Any]) -> Void)? { get set }
    var onBeginPublication: ((String) -> Bool)? { get set }
    func startReceiving()
    func stopReceiving()
    func refreshLocalIdentity()
    func startDiscovery()
    func stopDiscovery()
    func send(to device: String, content: AQOutgoingContent, identifier: String)
    func cancelOutgoing(_ identifier: String)
    func cancelIncoming(_ identifier: String)
    func respond(to identifier: String, accept: Bool, destination: URL?)
}

// Optional: the legacy LAN backend does not implement QR authentication.
protocol AQQRTransporting: AnyObject {
    func beginQRSend() -> String?
    func beginQRReceive(_ scanned: String) -> Bool
    func stopQR()
}

@objc(AQNearbyBridge) public final class AQNearbyBridge: NSObject, MainAppDelegate, ShareExtensionDelegate {
    @objc public static let shared = AQNearbyBridge()
    private var manager: NearbyConnectionManager { NearbyConnectionManager.shared }
    private let p2pMode: Bool
    private let p2p: AQP2PTransporting?
    var qr: AQQRTransporting? { p2p as? AQQRTransporting }
    private var p2pIncoming = Set<String>()
    private let publication = AQPublicationArbiter()
    private var devices: [String: RemoteDeviceInfo] = [:]
    private var outgoing: [String: AQOutgoingTransfer] = [:]
    private var receiving = false
    private var discoveryUsers = 0

    private override init() {
        #if AIRQUICK_P2P_TRANSPORT && canImport(NearbyConnections)
        p2pMode = true
        p2p = AQP2PTransport.make()
        #else
        p2pMode = false
        p2p = nil
        #endif
        super.init()
        aqBridgeLog("AirQuick: backend p2p_requested=%d available=%d", p2pMode ? 1 : 0, (!p2pMode || p2p != nil) ? 1 : 0)
        configureBackend()
    }
    // Dependency injection is internal and does not change the Objective-C interface.
    init(testP2P transport: AQP2PTransporting?) {
        p2pMode = true; p2p = transport
        super.init()
        configureBackend()
    }
    private func configureBackend() {
        if p2pMode {
            p2p?.onDevices = { [weak self] devices in self?.replaceP2PDevices(devices) }
            p2p?.onTransfer = { [weak self] event in self?.handleP2PEvent(event) }
            p2p?.onBeginPublication = { [weak self] id in self?.publication.beginPublication(id) ?? false }
        } else {
            manager.mainAppDelegate = self
            manager.addShareExtensionDelegate(self)
        }
    }
    private func replaceP2PDevices(_ found: [RemoteDeviceInfo]) {
        guard p2pMode, discoveryUsers > 0 else { return }
        devices.removeAll()
        for device in found { if let id = device.id, !id.isEmpty { devices[id] = device } }
        publishDevices()
    }
    private func handleP2PEvent(_ event: [String: Any]) {
        guard p2pMode, let id = event["id"] as? String, !id.isEmpty,
              let direction = event["direction"] as? String, let state = event["state"] as? String else { return }
        let terminal = state == "finished" || state == "failed" || state == "cancelled"
        if direction == "outgoing" {
            guard outgoing[id] != nil else { return }
            if terminal { outgoing.removeValue(forKey: id) }
        } else if direction == "incoming" {
            if state == "consent" {
                guard receiving, !p2pIncoming.contains(id), publication.register(id) else { return }
                p2pIncoming.insert(id)
            } else {
                guard p2pIncoming.contains(id) else { return }
                if terminal { p2pIncoming.remove(id); publication.clearUnlessAttached(id) }
            }
        } else { return }
        emit(event)
    }
    @objc public func startReceiving() {
        guard !receiving else { return }
        receiving = true
        if p2pMode { p2p?.startReceiving() } else { manager.becomeVisible() }
    }
    @objc public func refreshLocalIdentity() {
        guard receiving, p2pMode else { return }
        p2p?.refreshLocalIdentity()
    }
    @objc public func stopReceiving() {
        guard receiving else { return }
        receiving = false
        if p2pMode {
            p2p?.stopReceiving()
            for id in Array(p2pIncoming) where publication.claimCancel(id) { p2p?.cancelIncoming(id) }
        } else { manager.becomeInvisible() }
    }
    @objc public func startDiscovery() {
        discoveryUsers += 1
        guard discoveryUsers == 1 else { return }
        if p2pMode { p2p?.startDiscovery() } else { manager.startDeviceDiscovery() }
    }
    @objc public func stopDiscovery() {
        guard discoveryUsers > 0 else { return }
        discoveryUsers -= 1
        guard discoveryUsers == 0 else { return }
        if p2pMode { p2p?.stopDiscovery() } else { manager.stopDeviceDiscovery() }
        devices.removeAll()
        publishDevices()
    }
    @objc(sendToDevice:urls:identifier:) public func send(to device: String, urls: [URL], identifier: String) {
        send(to: device, content: .urls(urls), identifier: identifier)
    }
    @objc(sendToDevice:text:identifier:) public func send(to device: String, text: String, identifier: String) {
        send(to: device, content: .text(text), identifier: identifier)
    }
    private func send(to device: String, content: AQOutgoingContent, identifier: String) {
        guard content.isValid else {
            emit(["id": identifier, "direction": "outgoing", "state": "failed", "error": "送信できない項目です。"])
            return
        }
        guard (!p2pMode || p2p != nil), devices[device] != nil, outgoing[identifier] == nil, !outgoing.values.contains(where: { $0.device == device }) else {
            emit(["id": identifier, "direction": "outgoing", "state": "failed", "error": "相手機器が見つかりません。"])
            return
        }
        let transfer = AQOutgoingTransfer(id: identifier, device: device, bridge: self)
        outgoing[identifier] = transfer
        transfer.report("connecting")
        if p2pMode { p2p?.send(to: device, content: content, identifier: identifier) }
        else { manager.startOutgoingTransfer(deviceID: device, delegate: transfer, content: content) }
    }
    @objc(cancelOutgoingTransfer:) public func cancelOutgoingTransfer(_ id: String) -> Bool {
        guard let transfer = outgoing.removeValue(forKey: id) else { return false }
        if p2pMode { p2p?.cancelOutgoing(id) } else { manager.cancelOutgoingTransfer(id: transfer.device) }
        transfer.report("cancelled")
        return true
    }
    @objc(cancelTransfer:) public func cancelTransfer(_ id: String) {
        if !cancelOutgoingTransfer(id) {
            if p2pMode { if p2pIncoming.contains(id) && publication.claimCancel(id) { p2p?.cancelIncoming(id) } }
            else { manager.cancelIncomingTransfer(id: id) }
        }
    }
    // Called from the native manager queue; this never waits for main.
    @objc(aqClaimNativeCancel:) public func claimNativeCancel(_ id: String) -> Bool {
        p2pMode ? publication.claimCancel(id) : true
    }
    @objc(aqAttachNativeTransfer:) public func attachNativeTransfer(_ id: String) {
        if p2pMode { publication.attachNative(id) }
    }
    @objc(aqReleaseNativeTransfer:) public func releaseNativeTransfer(_ id: String) {
        if p2pMode { publication.release(id) }
    }
    @objc(respondToTransfer:accept:destination:) public func respond(to id: String, accept: Bool, destination: URL?) {
        if p2pMode { if p2pIncoming.contains(id) { p2p?.respond(to: id, accept: accept, destination: destination) } }
        else { manager.submitUserConsent(transferID: id, accept: accept, destination: destination) }
    }
    fileprivate func emit(_ event: [String: Any]) {
        DispatchQueue.main.async {
            NotificationCenter.default.post(name: .init("AQTransferChanged"), object: self, userInfo: event)
        }
    }
    fileprivate func finish(_ id: String) { outgoing.removeValue(forKey: id) }
    public func addDevice(device: RemoteDeviceInfo) {
        guard discoveryUsers > 0, let id = device.id else { return }
        devices[id] = device
        publishDevices()
    }
    public func removeDevice(id: String) {
        guard discoveryUsers > 0 else { return }
        devices.removeValue(forKey: id)
        publishDevices()
    }
    // Like discovery mutations, snapshot reads belong to the main queue.
    @objc public var discoveredDevices: [[String: Any]] {
        devices.sorted(by: {$0.key < $1.key}).map {
            ["id": $0.key, "name": $0.value.name, "type": $0.value.type.rawValue]
        }
    }
    private func publishDevices() {
        let list = discoveredDevices
        DispatchQueue.main.async {
            NotificationCenter.default.post(name: .init("AQDevicesChanged"), object: self, userInfo: ["devices": list])
        }
    }
    public func obtainUserConsent(for transfer: TransferMetadata, from device: RemoteDeviceInfo) {
        aqBridgeLog("AirQuick: incoming consent ready files=%lu", transfer.files.count)
        emit(["id": transfer.id, "direction": "incoming", "state": "consent", "pin": transfer.pinCode ?? "",
              "deviceName": device.name, "kind": transfer.kind.rawValue, "files": transfer.files.map { ["name": $0.name, "size": $0.size, "mimeType": $0.mimeType, "parentFolder": $0.parentFolder] as [String: Any] },
              "textDescription": transfer.textDescription ?? ""])
    }
    public func incomingTransfer(id: String, progress: Double) {
        emit(["id": id, "direction": "incoming", "state": "receiving", "progress": progress])
    }
    public func incomingTransfer(id: String, didFinishWith error: Error?) {
        aqBridgeLog("AirQuick: incoming terminal reason=%@", AQSafeIncomingError(error))
        emit(["id": id, "direction": "incoming", "state": error == nil ? "finished" : "failed",
              "error": error.map { String(describing: $0) } ?? "", "urls": manager.completedIncomingURLs.removeValue(forKey: id) ?? []])
    }
    public func connectionWasEstablished(pinCode: String) {}
    public func connectionFailed(with error: Error) {}
    public func transferAccepted() {}
    public func transferProgress(progress: Double) {}
    public func transferFinished() {}
}

private final class AQOutgoingTransfer: ShareExtensionDelegate {
    let id: String
    let device: String
    weak var bridge: AQNearbyBridge?
    init(id: String, device: String, bridge: AQNearbyBridge) { self.id = id; self.device = device; self.bridge = bridge }
    func report(_ state: String, extra: [String: Any] = [:]) {
        bridge?.emit(["id": id, "direction": "outgoing", "state": state].merging(extra) { _, rhs in rhs })
    }
    func addDevice(device: RemoteDeviceInfo) {}
    func removeDevice(id: String) {}
    func connectionWasEstablished(pinCode: String) { report("waiting", extra: ["pin": pinCode]) }
    func connectionFailed(with error: Error) { report("failed", extra: ["error": String(describing: error)]); bridge?.finish(id) }
    func transferAccepted() { report("sending") }
    func transferProgress(progress: Double) { report("sending", extra: ["progress": progress]) }
    func transferFinished() { report("finished", extra: ["progress": 1.0]); bridge?.finish(id) }
}
