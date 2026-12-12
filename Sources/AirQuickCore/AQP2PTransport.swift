#if AIRQUICK_P2P_TRANSPORT && canImport(NearbyConnections)
import Foundation
import NearbyConnections
import Security
import UniformTypeIdentifiers
import Darwin
import os

private let p2pCoreLog = OSLog(subsystem: "dev.airquick.core", category: "p2p")
private func aqP2PLog(_ format: String, _ args: CVarArg..., type: OSLogType = .default) {
    let message = String(format: format, arguments: args)
    #if os(iOS)
    os_log("%{public}@", log: p2pCoreLog, type: type, message)
    #else
    NSLog("%@", message)
    #endif
}

// Bounds adapter-owned queued Data across every transport in this process.
// SDK-to-main queued buffers require a separate SDK reservation.
final class AQP2PDataBudget {
    static let shared = AQP2PDataBudget(maxCost: 16 * 1024 * 1024, maxItems: 16)
    private let lock = NSLock()
    private let maxCost: Int, maxItems: Int
    private var cost = 0, items = 0
    init(maxCost: Int, maxItems: Int) { self.maxCost = maxCost; self.maxItems = maxItems }
    func acquire(_ bytes: Int) -> AQP2PDataLease? {
        guard bytes >= 0, bytes <= 4 * 1024 * 1024, bytes <= (Int.max - 1) / 3 else { return nil }
        let amount = max(1, bytes * 3) // accounts conservatively for UTF-8 and transient copies
        lock.lock(); defer { lock.unlock() }
        guard items < maxItems, amount <= maxCost - cost else { return nil }
        cost += amount; items += 1
        return AQP2PDataLease(budget: self, cost: amount)
    }
    fileprivate func release(_ amount: Int) { lock.lock(); cost -= amount; items -= 1; lock.unlock() }
    var snapshot: (cost: Int, items: Int) { lock.lock(); defer { lock.unlock() }; return (cost, items) }
}
final class AQP2PDataLease {
    private let lock = NSLock()
    private var budget: AQP2PDataBudget?
    private let cost: Int
    fileprivate init(budget: AQP2PDataBudget, cost: Int) { self.budget = budget; self.cost = cost }
    func release() {
        lock.lock(); let held = budget; budget = nil; lock.unlock()
        held?.release(cost)
    }
    deinit { release() }
}

// SDK implementations must reject all FILE ingress by default, atomically grant
// one endpoint epoch and claim the same grant for either FILE or BYTES payloads.
// File-returning methods verify the committed inode and size before returning;
// consumeURL validates and consumes the URL grant without creating a file.
protocol AQP2PIngressGate: AnyObject {
    func bind(peer: String, epoch: UInt64) -> Bool
    func register(peer: String, epoch: UInt64, items: [AQP2PSession.Item], directory: URL) -> Bool
    func completedFile(peer: String, epoch: UInt64, id: Int64, url: URL, expectedSize: Int64) -> URL?
    func storeBytes(peer: String, epoch: UInt64, id: Int64, data: Data) -> URL?
    func consumeURL(peer: String, epoch: UInt64, id: Int64, size: Int) -> Bool
    func acknowledgePublished(peer: String, epoch: UInt64, ids: [Int64]) -> Bool
    func revoke(peer: String, epoch: UInt64)
}

final class AQP2PTransport: NSObject, AQP2PTransporting, AQQRTransporting, AdvertiserDelegate, DiscovererDelegate, ConnectionManagerDelegate {
    // Remains unavailable until the SDK default-deny ingress gate and the
    // directory-bound completion/one-shot BYTES APIs are linked and validated.
    static func make() -> AQP2PTransporting? {
        #if AIRQUICK_P2P_SDK_GATE && AIRQUICK_P2P_PUBLISH_ACK && AIRQUICK_P2P_EPOCH_OPERATIONS
        let manager = ConnectionManager(serviceID: "NearbySharing", strategy: .pointToPoint, queue: .main)
        // This capability represents the entire verified SDK graph, not merely
        // the presence of the ingress symbols. The current SDK returns false.
        guard manager.aqIngressGateEnabled else { return nil }
        return AQP2PTransport(gate: AQP2PSDKIngressGate(manager: manager), manager: manager)
        #else
        return nil
        #endif
    }

    var onDevices: (([RemoteDeviceInfo]) -> Void)?
    var onTransfer: (([String: Any]) -> Void)?
    var onBeginPublication: ((String) -> Bool)?
    private let manager: ConnectionManager
    private let advertiser: Advertiser
    private let discoverer: Discoverer
    private let fastInit: AQFastInitControlling
    private let gate: AQP2PIngressGate
    private let localNameProvider: () -> String
    private let gateQueue = DispatchQueue(label: "dev.airquick.p2p.ingress", qos: .utility)
    private var devices: [String: RemoteDeviceInfo] = [:]
    private var qrDevices: [String: RemoteDeviceInfo] = [:]
    private var visibleDevices: [String: RemoteDeviceInfo] { qrSender == nil ? devices : qrDevices }
    private var qrSender: AQQRPairing?, qrReceiver: AQQRPairing?
    private enum AdvertisementMode { case ordinary, qrLAN, qrAll }
    private var advertisedMode: AdvertisementMode = .ordinary
    private var qrLANFallback: DispatchWorkItem?
    internal var qrLANPreferenceSeconds: Double = 8
    // Freeze the pairing for this transfer before file preparation, retries or SDK callbacks.
    private var transferQR: AQQRPairing?
    private var advertising = false, receivingDesired = false, advertisingStopping = false, advertisingStopFailed = false
    private var advertisedName: String?, advertisedInfo: Data?, outgoingEndpointInfo: Data?
    private var discovering = false, discoveryRunning = false
    private var outgoingTransfer = false
    private var advertisingGeneration: UInt64 = 0, discoveryGeneration: UInt64 = 0
    private var peer: String?, transferID: String?, peerName = "Android"
    private var outgoing: AQP2PSession.Outgoing?
    private var session: AQP2PSession?
    private var generation = UUID()
    private var originEpoch: UInt64 = 0
    private var destination: URL?
    private var results: [Int64: URL] = [:]
    private var completedPayloads = Set<Int64>()
    private var resources: [Int64: URL] = [:]
    private var incomingData: (Data, AQP2PDataLease)?
    private var tokens: [Int64: CancellationToken] = [:] // legacy-only test path
    private var pendingOutgoing = Set<Int64>()
    private var pendingControls = Set<Int64>(), controlIDs = Set<Int64>()
    private var disconnectPending = false
    private var publishing = false, disconnectAfterPublish = false, peerGoneDuringFinalization = false
    private var closeTimer: DispatchWorkItem?, completionTimer: DispatchWorkItem?, requestWaitTimer: DispatchWorkItem?
    internal var requestTimeoutSeconds: Double = 60
    internal var completionTimeoutSeconds: Double = 60
    internal var advertisingStopRetrySeconds: Double = 2
    internal var discoveryRetrySeconds: Double = 2
    private var inFlightRequests: [String: UUID] = [:]
    private var activeRequestID: UUID?
    private var requestAttempts = 0
    private var peerDisconnected = false
    private var terminal = false
    private let mediums: Set<Medium> = [.ble, .wifiLAN, .wifiHotspot]

    init(gate: AQP2PIngressGate, manager suppliedManager: ConnectionManager? = nil, localNameProvider: @escaping () -> String = { AQCurrentHostName() }, fastInit: AQFastInitControlling = AQFastInit()) {
        self.gate = gate
        self.localNameProvider = localNameProvider
        self.fastInit = fastInit
        ConnectionManager.aqSuppressDetailedLogs()
        ConnectionManager.aqEnableExperimentalL2capAdvertisementFetch()
        let manager = suppliedManager ?? ConnectionManager(serviceID: "NearbySharing", strategy: .pointToPoint, queue: .main)
        manager.experimentalQuickShare = true
        self.manager = manager; advertiser = Advertiser(connectionManager: manager); discoverer = Discoverer(connectionManager: manager)
        super.init()
        manager.delegate = self; advertiser.delegate = self; discoverer.delegate = self
    }
    private func endpointInfo(_ name: String) -> Data {
        EndpointInfo(name: name, deviceType: AQCurrentDeviceType()).serialize()
    }
    func beginQRSend() -> String? {
        guard discovering, !receivingDesired, transferID == nil, qrSender == nil else { return nil }
        let pairing = AQQRPairing.sender()
        qrSender = pairing
        qrDevices.removeAll()
        onDevices?([])
        return pairing.urlString
    }
    func beginQRReceive(_ scanned: String) -> Bool {
        guard receivingDesired, !discovering, transferID == nil, qrReceiver == nil,
              let pairing = AQQRPairing.receiver(scanned: scanned) else { return false }
        qrReceiver = pairing
        // Android can auto-connect on the first matching advertisement. Give LAN
        // priority so BLE doesn't trigger a hotspot prompt on a shared network.
        let fallback = DispatchWorkItem { [weak self] in
            guard let self, self.qrReceiver != nil else { return }
            self.qrLANFallback = nil
            // An active handshake defers this change until the next idle refresh.
            self.refreshLocalIdentity()
        }
        qrLANFallback = fallback
        DispatchQueue.main.asyncAfter(deadline: .now() + qrLANPreferenceSeconds, execute: fallback)
        refreshLocalIdentity()
        return true
    }
    private func clearQRReceiver() {
        qrReceiver = nil
        qrLANFallback?.cancel()
        qrLANFallback = nil
    }
    func stopQR() {
        if qrSender != nil {
            qrSender = nil
            qrDevices.removeAll()
            if discovering { onDevices?(Array(devices.values)) }
        }
        guard qrReceiver != nil else { return }
        clearQRReceiver()
        stopAdvertising()
        cancelBeforeConsent()
    }
    private func cancelBeforeConsent() {
        guard !outgoingTransfer, let id = transferID else { return }
        if let session, ![.pairedEncryption, .pairedResult, .introduction].contains(session.phase) { return }
        cancel(id)
    }
    private func random(_ count: Int) throws -> Data {
        var bytes = Data(count: count)
        let status = bytes.withUnsafeMutableBytes { SecRandomCopyBytes(kSecRandomDefault, count, $0.baseAddress!) }
        guard status == errSecSuccess else { throw AQP2PSession.Failure.invalidToken }
        return bytes
    }
    private func newID(excluding reserved: Set<Int64> = []) -> Int64 {
        var id: Int64
        repeat { id = Int64.random(in: Int64.min...Int64.max) } while id == 0 || controlIDs.contains(id) || reserved.contains(id)
        return id
    }
    func startReceiving() {
        guard !receivingDesired else { return }
        receivingDesired = true
        refreshLocalIdentity()
    }
    private func startFastInitIfReady() {
        guard discovering, discoveryRunning, !advertising, !advertisingStopping, !advertisingStopFailed,
              peer == nil, transferID == nil, inFlightRequests.isEmpty, !publishing else { return }
        fastInit.start()
    }
    func refreshLocalIdentity() {
        guard receivingDesired, !advertisingStopping else {
            if !advertisingStopping { startFastInitIfReady() }
            return
        }
        guard peer == nil, transferID == nil, inFlightRequests.isEmpty, !publishing else { return }
        if advertisingStopFailed { stopAdvertising(); return }
        let name = localNameProvider()
        let mode: AdvertisementMode = qrReceiver == nil ? .ordinary : (qrLANFallback == nil ? .qrAll : .qrLAN)
        if advertising {
            if name != advertisedName || mode != advertisedMode { stopAdvertising() }
            return
        }
        fastInit.stop()
        let info = EndpointInfo(name: name, deviceType: AQCurrentDeviceType()).serialize(qrToken: qrReceiver?.advertisingToken)
        // A cached Bonjour service name can hide a change to the QR token in TXT.
        // Rotate on entry, fallback and exit, but not for ordinary name refreshes.
        let rotateID = advertisedMode != .ordinary || mode != .ordinary
        advertisedMode = mode
        let advertisingMediums: Set<Medium> = mode == .qrLAN ? [.wifiLAN] : mediums
        // Reuse ordinary advertisements for an outgoing request, never a previous scan's token.
        advertisedName = name; advertisedInfo = qrReceiver == nil ? info : nil
        advertising = true; advertisingGeneration &+= 1
        let operation = advertisingGeneration
        advertiser.startAdvertising(using: info, mediums: advertisingMediums, forceNewEndpointID: rotateID) { [weak self] error in
            aqP2PLog("AirQuick: advertising result ok=%d code=%ld", error == nil ? 1 : 0, (error as NSError?)?.code ?? 0, type: error == nil ? .default : .error)
            guard error != nil else { return }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.advertisingGeneration == operation else { return }
                self.advertising = false
                self.advertisedName = nil; self.advertisedInfo = nil
                DispatchQueue.main.asyncAfter(deadline: .now() + self.advertisingStopRetrySeconds) { [weak self] in
                    guard let self, self.advertisingGeneration == operation else { return }
                    self.refreshLocalIdentity()
                }
            }
        }
    }
    private func stopAdvertising() {
        guard !advertisingStopping, advertising || advertisingStopFailed else { return }
        fastInit.stop()
        advertisingStopping = true; advertisingGeneration &+= 1
        let operation = advertisingGeneration
        advertiser.stopAdvertising { [weak self] error in
            DispatchQueue.main.async { [weak self] in
                guard let self, self.advertisingGeneration == operation else { return }
                self.advertisingGeneration &+= 1
                self.advertisingStopping = false
                if error != nil {
                    self.advertisingStopFailed = true
                    let retryGeneration = self.advertisingGeneration
                    DispatchQueue.main.asyncAfter(deadline: .now() + self.advertisingStopRetrySeconds) { [weak self] in
                        guard let self, self.advertisingGeneration == retryGeneration, self.advertisingStopFailed, !self.advertisingStopping else { return }
                        if self.receivingDesired { self.refreshLocalIdentity() } else { self.stopAdvertising() }
                    }
                    return
                }
                self.advertisingStopFailed = false; self.advertising = false
                self.advertisedName = nil; self.advertisedInfo = nil
                self.refreshLocalIdentity()
            }
        }
    }
    func stopReceiving() {
        guard receivingDesired else { return }
        receivingDesired = false
        clearQRReceiver()
        stopAdvertising()
        #if AIRQUICK_APP_PUBLIC_TRANSPORT
        cancelBeforeConsent()
        #endif
    }
    func startDiscovery() {
        let alreadyDiscovering = discovering
        discovering = true
        if discoveryRunning {
            startFastInitIfReady()
            if !alreadyDiscovering { onDevices?(Array(visibleDevices.values)) }
            return
        }
        discoveryRunning = true; discoveryGeneration &+= 1
        startFastInitIfReady()
        let operation = discoveryGeneration
        discoverer.startDiscovery(mediums: mediums) { [weak self] error in
            aqP2PLog("AirQuick: discovery result ok=%d code=%ld", error == nil ? 1 : 0, (error as NSError?)?.code ?? 0, type: error == nil ? .default : .error)
            guard error != nil else { return }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.discoveryGeneration == operation else { return }
                self.fastInit.stop()
                self.discoveryRunning = false; self.devices.removeAll(); self.qrDevices.removeAll(); self.onDevices?([])
                DispatchQueue.main.asyncAfter(deadline: .now() + self.discoveryRetrySeconds) { [weak self] in
                    guard let self, self.discoveryGeneration == operation, self.discovering else { return }
                    self.startDiscovery()
                }
            }
        }
    }
    private func stopSDKDiscoveryIfIdle() {
        guard discoveryRunning, !discovering, !outgoingTransfer, inFlightRequests.isEmpty else { return }
        discoveryRunning = false; discoveryGeneration &+= 1
        discoverer.stopDiscovery(); devices.removeAll(); qrDevices.removeAll()
    }
    func stopDiscovery() {
        guard discovering else { return }
        discovering = false
        qrSender = nil; qrDevices.removeAll()
        fastInit.stop()
        // The native picker can disappear while file-provider preparation is
        // still in flight; keep the SDK endpoint alive until this send ends.
        stopSDKDiscoveryIfIdle(); onDevices?([])
    }
    private func handleSDKError(_ error: Error?, generation: UUID) {
        guard error != nil else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self, self.generation == generation, !self.publishing else { return }
            self.fail()
        }
    }
    private static func prepareOutgoing(_ content: AQOutgoingContent) throws -> AQP2PSession.Outgoing {
        switch content {
        case .urls(let urls) where urls.allSatisfy(\.isFileURL):
            guard urls.count <= 1024 else { throw AQP2PSession.Failure.unsupported }
            var items: [AQP2PSession.Item] = []; var used = Set<Int64>()
            for file in try AQFolderTransfer.expand(urls) {
                let url = file.url
                var id: Int64
                repeat { id = Int64.random(in: Int64.min...Int64.max) } while id == 0 || used.contains(id)
                used.insert(id)
                let typeID = try? url.resourceValues(forKeys: [.typeIdentifierKey]).typeIdentifier
                let mime = typeID.flatMap { UTType($0)?.preferredMIMEType } ?? "application/octet-stream"
                items.append(.init(id: id, kind: .file, name: url.lastPathComponent, size: file.size, mimeType: mime, url: url, bytes: nil, parentFolder: file.parentFolder))
            }
            return .files(items)
        default:
            var id: Int64
            repeat { id = Int64.random(in: Int64.min...Int64.max) } while id == 0
            return .content(content, id: id)
        }
    }
    func send(to device: String, content: AQOutgoingContent, identifier: String) {
        guard peer == nil, transferID == nil, visibleDevices[device] != nil, content.isValid else { emit(id: identifier, direction: "outgoing", state: "failed"); return }
        fastInit.stop()
        transferQR = qrSender
        outgoingEndpointInfo = advertisedInfo ?? endpointInfo(localNameProvider())
        peer = device; transferID = identifier; terminal = false; outgoingTransfer = true; generation = UUID()
        let g = generation
        // File provider metadata can block; do not perform it on the UI queue.
        gateQueue.async { [weak self] in
            let result = Result { try Self.prepareOutgoing(content) }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.generation == g, self.peer == device, self.transferID == identifier else { return }
                switch result {
                case .success(let outgoing):
                    self.outgoing = outgoing
                    self.startOrWaitForRequest(peer: device, generation: g)
                case .failure: self.fail()
                }
            }
        }
    }
    private func startOrWaitForRequest(peer: String, generation g: UUID) {
        guard generation == g, self.peer == peer, outgoing != nil, originEpoch == 0 else { return }
        #if AIRQUICK_P2P_EPOCH_OPERATIONS
        if inFlightRequests[peer] != nil {
            aqP2PLog("AirQuick: request waiting for previous slot")
            if requestWaitTimer == nil { armRequestTimeout(peer: peer, generation: g) }
            return
        }
        guard inFlightRequests.count < 16, requestAttempts < 2, let info = outgoingEndpointInfo else { fail(); return }
        let requestID = UUID()
        activeRequestID = requestID; requestAttempts += 1
        aqP2PLog("AirQuick: connection request attempt=%d", requestAttempts)
        inFlightRequests[peer] = requestID
        // One deadline covers both attempts; retry only before an epoch or payload exists.
        if requestWaitTimer == nil { armRequestTimeout(peer: peer, generation: g) }
        #if AIRQUICK_APP_EXTENSION
        // Discover over BLE, but the extension has no hotspot handoff after a BLE connection.
        let requestMediums: Set<Medium> = [.wifiLAN]
        #elseif AIRQUICK_APP_PUBLIC_TRANSPORT
        let requestMediums: Set<Medium> = requestAttempts == 1 ? mediums : [.ble, .wifiHotspot]
        #else
        let requestMediums = mediums
        #endif
        discoverer.aqRequestConnection(to: peer, using: info, mediums: requestMediums, requestID: requestID,
            onTerminated: { [weak self] requestID in
                DispatchQueue.main.async { [weak self] in self?.requestTerminated(peer: peer, requestID: requestID) }
            }, completion: { [weak self] error in
                guard let error else { return }
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.generation == g, self.activeRequestID == requestID else { return }
                    #if AIRQUICK_APP_PUBLIC_TRANSPORT
                    let failure = error as NSError
                    if failure.domain == "AirQuickP2P", failure.code == 2 { self.fail(); return }
                    #endif
                    if self.originEpoch != 0 || self.requestAttempts >= 2 { self.fail() }
                    // The SDK termination callback releases the old slot before retrying.
                }
            })
        #else
        guard let info = outgoingEndpointInfo else { fail(); return }
        discoverer.requestConnection(to: peer, using: info, mediums: mediums) { [weak self] error in
            self?.handleSDKError(error, generation: g)
        }
        #endif
    }
    private func armRequestTimeout(peer: String, generation g: UUID) {
        let timer = DispatchWorkItem { [weak self] in
            guard let self, self.generation == g, self.peer == peer, self.originEpoch == 0 else { return }
            self.fail()
        }
        requestWaitTimer = timer
        DispatchQueue.main.asyncAfter(deadline: .now() + requestTimeoutSeconds, execute: timer)
    }
    private func requestTerminated(peer: String, requestID: UUID) {
        guard inFlightRequests[peer] == requestID else { return }
        inFlightRequests.removeValue(forKey: peer)
        if activeRequestID == requestID { activeRequestID = nil }
        if self.peer == peer, outgoing != nil, originEpoch == 0 {
            startOrWaitForRequest(peer: peer, generation: generation)
        }
        stopSDKDiscoveryIfIdle()
        if receivingDesired && !advertising { refreshLocalIdentity() }
        startFastInitIfReady()
    }
    private func cancelPayloads() {
        #if AIRQUICK_P2P_EPOCH_OPERATIONS
        let ids = pendingOutgoing.filter { !controlIDs.contains($0) }
        #else
        let ids = tokens.keys.filter { !controlIDs.contains($0) }
        #endif
        for id in ids {
            pendingOutgoing.remove(id)
            #if AIRQUICK_P2P_EPOCH_OPERATIONS
            if let peer, originEpoch != 0 { manager.aqCancelOutgoing(endpoint: peer, epoch: originEpoch, payloadID: id) }
            #else
            tokens.removeValue(forKey: id)?.cancel()
            #endif
        }
    }
    private func cancel(_ identifier: String) {
        guard !publishing, transferID == identifier else { return }
        cancelPayloads()
        if session == nil {
            if !terminal { terminal = true; emit(id: identifier, direction: direction, state: "cancelled") }
            requestDisconnect()
        } else { apply(.cancel) }
    }
    func cancelOutgoing(_ identifier: String) { cancel(identifier) }
    func cancelIncoming(_ identifier: String) { cancel(identifier) }
    func respond(to identifier: String, accept: Bool, destination: URL?) {
        guard transferID == identifier, session?.role == .receiver else { return }
        if accept {
            guard let destination, destination.isFileURL else { apply(.consent(false)); return }
            self.destination = destination
        }
        apply(.consent(accept))
    }
    private func emit(id: String, direction: String, state: String, extra: [String: Any] = [:]) {
        if terminal, id == transferID, ["finished", "failed", "cancelled"].contains(state) {
            // End the active lease before queued UI events can reach a later transfer.
            NotificationCenter.default.post(name: .init("AQP2PTransferEnded"), object: self, userInfo: ["id": id])
        }
        onTransfer?(["id": id, "direction": direction, "state": state].merging(extra) { _, b in b })
    }
    private var direction: String { session?.role == .receiver ? "incoming" : "outgoing" }
    // All disk/registry work is serialized off main. Completion may mutate the
    // coordinator only if both the transfer generation and SDK epoch survive.
    private func gateWork<T>(peer: String, epoch: UInt64, generation: UUID,
                             work: @escaping (AQP2PIngressGate) -> T,
                             completion: @escaping (T) -> Void, stale: (() -> Void)? = nil) {
        let gate = self.gate
        gateQueue.async { [weak self] in
            let result = work(gate)
            DispatchQueue.main.async { [weak self] in
                guard let self, self.peer == peer, self.originEpoch == epoch,
                      self.generation == generation else { stale?(); return }
                completion(result)
            }
        }
    }
    private func apply(_ event: AQP2PSession.Event, site: Int = #line) {
        guard var current = session else { fail(site: site); return }
        do {
            let previous = current.phase
            let effects = try current.apply(generation: generation, event: event)
            if effects.contains(where: { if case .failed = $0 { return true }; if case .timedOut = $0 { return true }; return false }) {
                aqP2PLog("AirQuick: p2p failure phase=%ld site=%ld", previous.rawValue, site, type: .error)
            }
            if current.phase != previous { aqP2PLog("AirQuick: p2p phase phase=%ld", current.phase.rawValue) }
            session = current; perform(effects)
        } catch { fail(site: site) }
    }
    private func perform(_ effects: [AQP2PSession.Effect]) {
        guard let peer, let id = transferID else { return }
        for effect in effects {
            switch effect {
            case .sendControl(let bytes):
                let payloadID = newID(excluding: Set(session?.items.map(\.id) ?? [])); pendingControls.insert(payloadID); controlIDs.insert(payloadID)
                let g = generation
                pendingOutgoing.insert(payloadID)
                #if AIRQUICK_P2P_EPOCH_OPERATIONS
                manager.aqSend(bytes, endpoint: peer, epoch: originEpoch, id: payloadID) { [weak self] error in
                    self?.handleSDKError(error, generation: g)
                }
                #else
                tokens[payloadID] = manager.send(bytes, to: [peer], id: payloadID) { [weak self] error in
                    self?.handleSDKError(error, generation: g)
                }
                #endif
            case .requestConsent(let items, let pin):
                guard items.allSatisfy({ !controlIDs.contains($0.id) }) else { fail(); continue }
                // The experimental SDK caps approved BYTES data at 4 MiB.
                if items.contains(where: { $0.kind != .file && $0.size > 4 * 1024 * 1024 }) { apply(.consent(false)); continue }
                let kind = items.first?.kind
                let files: [[String: Any]] = items.compactMap { item in
                    if item.kind == .url { return nil }
                    return ["name": item.kind == .text ? "Shared Text.txt" : item.name, "size": item.size, "mimeType": item.mimeType, "parentFolder": item.parentFolder]
                }
                var titleBytes = Array((items.first?.name ?? "").utf8.prefix(1024))
                while String(bytes: titleBytes, encoding: .utf8) == nil { titleBytes.removeLast() }
                let title = String(bytes: titleBytes, encoding: .utf8) ?? ""
                emit(id: id, direction: "incoming", state: "consent", extra: ["pin": pin, "deviceName": peerName,
                    "kind": kind == .url ? "url" : kind == .text ? "text" : "files", "files": files,
                    "textDescription": title])
            case .requestFileGrant(let items):
                guard let destination else { apply(.grant(false)); continue }
                let epoch = originEpoch, g = generation
                gateWork(peer: peer, epoch: epoch, generation: g, work: {
                    $0.register(peer: peer, epoch: epoch, items: items, directory: destination)
                }, completion: { [weak self] granted in self?.apply(.grant(granted)) })
            case .sendFile(let payloadID, let url, let relativePath):
                emit(id: id, direction: "outgoing", state: "sending")
                let g = generation
                pendingOutgoing.insert(payloadID)
                #if AIRQUICK_P2P_EPOCH_OPERATIONS
                manager.aqSendResource(at: url, withName: relativePath, endpoint: peer, epoch: originEpoch, id: payloadID) { [weak self] error in
                    self?.handleSDKError(error, generation: g)
                }
                #else
                tokens[payloadID] = manager.sendResource(at: url, withName: relativePath, to: [peer], id: payloadID) { [weak self] error in
                    self?.handleSDKError(error, generation: g)
                }
                #endif
            case .sendBytes(let payloadID, let bytes):
                emit(id: id, direction: "outgoing", state: "sending")
                let g = generation
                pendingOutgoing.insert(payloadID)
                #if AIRQUICK_P2P_EPOCH_OPERATIONS
                manager.aqSend(bytes, endpoint: peer, epoch: originEpoch, id: payloadID) { [weak self] error in
                    self?.handleSDKError(error, generation: g)
                }
                #else
                tokens[payloadID] = manager.send(bytes, to: [peer], id: payloadID) { [weak self] error in
                    self?.handleSDKError(error, generation: g)
                }
                #endif
            case .receivedFile(let payloadID, let url):
                guard let item = session?.items.first(where: { $0.id == payloadID }) else { fail(); continue }
                let epoch = originEpoch, g = generation
                gateWork(peer: peer, epoch: epoch, generation: g, work: {
                    $0.completedFile(peer: peer, epoch: epoch, id: payloadID, url: url, expectedSize: item.size)
                }, completion: { [weak self] result in self?.completeIncoming(payloadID, result: result) })
            case .receivedFileBytes(let payloadID, let bytes):
                guard let (_, lease) = incomingData else { fail(); continue }
                let epoch = originEpoch, g = generation
                gateWork(peer: peer, epoch: epoch, generation: g, work: { gate in
                    defer { lease.release() }
                    return gate.storeBytes(peer: peer, epoch: epoch, id: payloadID, data: bytes)
                }, completion: { [weak self] result in self?.completeIncoming(payloadID, result: result) })
            case .receivedText(let payloadID, let text, let kind):
                guard let (bytes, lease) = incomingData else { fail(); continue }
                let epoch = originEpoch, g = generation
                gateWork(peer: peer, epoch: epoch, generation: g, work: { gate -> URL? in
                    defer { lease.release() }
                    if kind == .url, gate.consumeURL(peer: peer, epoch: epoch, id: payloadID, size: bytes.count) { return URL(string: text) }
                    if kind == .text { return gate.storeBytes(peer: peer, epoch: epoch, id: payloadID, data: bytes) }
                    return nil
                }, completion: { [weak self] result in self?.completeIncoming(payloadID, result: result) })
            case .progress(let progress): emit(id: id, direction: direction, state: direction == "incoming" ? "receiving" : "sending", extra: ["progress": progress])
            case .finished:
                guard !terminal else { continue }; terminal = true
                completionTimer?.cancel(); completionTimer = nil
                if direction == "incoming", onBeginPublication?(id) != true {
                    emit(id: id, direction: "incoming", state: "cancelled"); continue
                }
                let urls = session?.items.compactMap { results[$0.id] } ?? []
                if direction != "incoming" { emit(id: id, direction: "outgoing", state: "finished", extra: ["progress": 1.0]); continue }
                let fileIDs = session?.items.filter { $0.kind != .url }.map(\.id) ?? []
                guard !fileIDs.isEmpty else { emit(id: id, direction: "incoming", state: "finished", extra: ["urls": urls]); continue }
                // Fix the terminal decision before atomic batch publication. A
                // later cancel cannot cause a partial ack or a second terminal.
                publishing = true
                let epoch = originEpoch, g = generation
                gateWork(peer: peer, epoch: epoch, generation: g, work: {
                    $0.acknowledgePublished(peer: peer, epoch: epoch, ids: fileIDs)
                }, completion: { [weak self] acknowledged in
                    guard let self else { return }
                    self.publishing = false
                    self.emit(id: id, direction: "incoming", state: acknowledged ? "finished" : "failed", extra: acknowledged ? ["urls": urls] : [:])
                    if self.peerGoneDuringFinalization { self.reset() }
                    else if self.disconnectAfterPublish { self.requestDisconnect() }
                })
            case .failed, .declined, .cancelled, .timedOut:
                guard !terminal else { continue }; terminal = true
                let state = effect.isCancellation ? "cancelled" : "failed"
                emit(id: id, direction: direction, state: state)
            case .disconnect:
                if publishing { disconnectAfterPublish = true } else { requestDisconnect() }
            }
        }
    }
    private func completeIncoming(_ payloadID: Int64, result: URL?) {
        if let result { results[payloadID] = result }
        apply(.saved(id: payloadID, success: result != nil))
    }
    private func fail(site: Int = #line) {
        guard !publishing else { return }
        cancelPayloads()
        if !terminal, let id = transferID {
            aqP2PLog("AirQuick: p2p failure phase=%ld site=%ld", session?.phase.rawValue ?? -1, site, type: .error)
            terminal = true; emit(id: id, direction: direction, state: "failed")
        }
        requestDisconnect()
    }
    private func requestDisconnect() {
        guard let peer, originEpoch != 0, !peerDisconnected else { reset(); return }
        disconnectPending = true
        if pendingControls.isEmpty { disconnectPeer(peer, epoch: originEpoch); reset(); return }
        guard closeTimer == nil else { return }
        let g = generation
        let timer = DispatchWorkItem { [weak self] in
            guard let self, self.generation == g, let peer = self.peer else { return }
            self.disconnectPeer(peer, epoch: self.originEpoch); self.reset()
        }
        closeTimer = timer; DispatchQueue.main.asyncAfter(deadline: .now() + 3, execute: timer)
    }
    private func disconnectPeer(_ peer: String, epoch: UInt64) {
        guard epoch != 0 else { return }
        #if AIRQUICK_P2P_EPOCH_OPERATIONS
        manager.aqDisconnect(endpoint: peer, epoch: epoch)
        #else
        manager.disconnect(from: peer)
        #endif
    }
    private func reset() {
        closeTimer?.cancel(); completionTimer?.cancel(); requestWaitTimer?.cancel()
        closeTimer = nil; completionTimer = nil; requestWaitTimer = nil
        #if AIRQUICK_P2P_EPOCH_OPERATIONS
        if let peer, let requestID = inFlightRequests[peer], requestID == activeRequestID, !peerDisconnected {
            discoverer.aqCancelRequest(endpoint: peer, requestID: requestID)
        }
        #endif
        if let peer, originEpoch != 0 {
            let epoch = originEpoch, gate = self.gate
            gateQueue.async { gate.revoke(peer: peer, epoch: epoch) }
        }
        #if !AIRQUICK_P2P_EPOCH_OPERATIONS
        tokens.values.forEach { $0.cancel() }
        #endif
        // A switch to the receive tab can happen while an outgoing request is winding down.
        let resumeReceiver = receivingDesired && (!advertising || (transferQR != nil && !outgoingTransfer))
        transferQR = nil
        activeRequestID = nil; requestAttempts = 0
        tokens.removeAll(); pendingOutgoing.removeAll(); pendingControls.removeAll(); controlIDs.removeAll()
        peer = nil; transferID = nil; outgoing = nil; outgoingEndpointInfo = nil; session = nil; destination = nil; originEpoch = 0; outgoingTransfer = false
        stopSDKDiscoveryIfIdle()
        results.removeAll(); resources.removeAll(); completedPayloads.removeAll(); disconnectPending = false; publishing = false; disconnectAfterPublish = false; peerGoneDuringFinalization = false; peerDisconnected = false; terminal = false; generation = UUID()
        if resumeReceiver { refreshLocalIdentity() }
        startFastInitIfReady()
    }
    func discoverer(_ discoverer: Discoverer, didFind endpointID: EndpointID, with context: Data) {
        guard discoveryRunning else { return }
        let info = EndpointInfo(data: context)
        // A hidden name decrypted for one QR must never appear in ordinary discovery.
        devices[endpointID] = info.flatMap { endpoint in
            guard let name = endpoint.name, !name.isEmpty else { return nil }
            return RemoteDeviceInfo(name: name, type: endpoint.deviceType, id: endpointID)
        }
        qrDevices[endpointID] = info.flatMap { endpoint in
            guard let name = qrSender?.matchedName(in: endpoint) else { return nil }
            return RemoteDeviceInfo(name: name, type: endpoint.deviceType, id: endpointID)
        }
        if discovering { onDevices?(Array(visibleDevices.values)) }
    }
    func discoverer(_ discoverer: Discoverer, didLose endpointID: EndpointID) {
        devices.removeValue(forKey: endpointID)
        qrDevices.removeValue(forKey: endpointID)
        if discovering { onDevices?(Array(visibleDevices.values)) }
    }
    // Legacy SDK callbacks have no origin epoch and are rejected rather than
    // attributing an old connection's events to a new one with the same ID.
    func advertiser(_ advertiser: Advertiser, didReceiveConnectionRequestFrom endpointID: EndpointID, with context: Data, connectionRequestHandler: @escaping (Bool) -> Void) { connectionRequestHandler(false) }
    func advertiser(_ advertiser: Advertiser, didReceiveConnectionRequestFrom endpointID: EndpointID, with context: Data, epoch: UInt64, connectionRequestHandler: @escaping (Bool) -> Void) {
        guard receivingDesired, advertising, !advertisingStopping, !advertisingStopFailed, peer == nil, transferID == nil, epoch != 0, inFlightRequests[endpointID] == nil else { connectionRequestHandler(false); return }
        fastInit.stop()
        originEpoch = epoch
        transferQR = qrReceiver
        peerName = EndpointInfo(data: context)?.name ?? "Android"
        peer = endpointID; transferID = UUID().uuidString; generation = UUID(); terminal = false
        let g = generation
        gateWork(peer: endpointID, epoch: epoch, generation: g, work: { $0.bind(peer: endpointID, epoch: epoch) }, completion: { [weak self] accepted in
            connectionRequestHandler(accepted)
            if !accepted { self?.reset() }
        }, stale: { connectionRequestHandler(false) })
    }
    func connectionManager(_ connectionManager: ConnectionManager, didReceive verificationCode: String, rawAuthenticationToken: Data, from endpointID: EndpointID, verificationHandler: @escaping (Bool) -> Void) { verificationHandler(false) }
    func connectionManager(_ connectionManager: ConnectionManager, didReceive verificationCode: String, rawAuthenticationToken: Data, from endpointID: EndpointID, epoch: UInt64, verificationHandler: @escaping (Bool) -> Void) {
        guard endpointID == peer, epoch != 0 else { verificationHandler(false); return }
        if outgoing != nil { requestWaitTimer?.cancel(); requestWaitTimer = nil }
        if originEpoch == 0, outgoing != nil {
            originEpoch = epoch
            let g = generation
            gateWork(peer: endpointID, epoch: epoch, generation: g, work: { $0.bind(peer: endpointID, epoch: epoch) }, completion: { [weak self] bound in
                guard let self, bound else { verificationHandler(false); self?.fail(); return }
                self.acceptVerification(rawAuthenticationToken, handler: verificationHandler)
            }, stale: { verificationHandler(false) })
        } else {
            guard originEpoch == epoch else { verificationHandler(false); return }
            acceptVerification(rawAuthenticationToken, handler: verificationHandler)
        }
    }
    private func acceptVerification(_ rawAuthenticationToken: Data, handler: @escaping (Bool) -> Void) {
        do {
            let role: AQP2PSession.Role = outgoing == nil ? .receiver : .sender
            session = try AQP2PSession(generation: generation, role: role, rawAuthenticationToken: rawAuthenticationToken, outgoing: outgoing, qr: transferQR)
            handler(true) // NC connection only; Sharing consent remains pending.
            if role == .sender, let id = transferID { emit(id: id, direction: "outgoing", state: "waiting", extra: ["pin": session!.pin]) }
        } catch { handler(false); fail() }
    }
    func connectionManager(_ connectionManager: ConnectionManager, didChangeTo state: ConnectionState, for endpointID: EndpointID) {}
    func connectionManager(_ connectionManager: ConnectionManager, didChangeTo state: ConnectionState, for endpointID: EndpointID, epoch: UInt64) {
        guard endpointID == peer, epoch != 0, epoch == originEpoch else { return }
        switch state {
        case .connected:
            do { apply(.start(secretID: try random(6), signature: try random(72))) } catch { fail() }
        case .disconnected:
            peerDisconnected = true
            if publishing { peerGoneDuringFinalization = true; return }
            if let session, session.role == .receiver, session.phase == .payload,
               !session.items.isEmpty, session.items.allSatisfy({ completedPayloads.contains($0.id) }) {
                // Network completion can precede the queued local save/verification callback.
                peerGoneDuringFinalization = true
                let g = generation
                let timer = DispatchWorkItem { [weak self] in if self?.generation == g { self?.apply(.timeout) } }
                completionTimer = timer
                DispatchQueue.main.asyncAfter(deadline: .now() + completionTimeoutSeconds, execute: timer)
                return
            }
            // Google Sharing uses peer disconnect after all payload-success updates
            // as the completion candidate. The SDK gives no FIN/error reason: this
            // is not proof that the receiving application saved the content.
            if !terminal { apply(.peerDisconnected(knownFailure: false)) }
            reset()
        case .rejected: fail()
        case .connecting: break
        @unknown default: fail()
        }
    }
    func connectionManager(_ connectionManager: ConnectionManager, didReceive data: Data, withID payloadID: PayloadID, from endpointID: EndpointID) {}
    func connectionManager(_ connectionManager: ConnectionManager, didReceive data: Data, withID payloadID: PayloadID, from endpointID: EndpointID, epoch: UInt64) {
        guard endpointID == peer, epoch != 0, epoch == originEpoch, let session else { return }
        guard let lease = AQP2PDataBudget.shared.acquire(data.count) else { fail(); return }
        if session.role == .receiver, session.phase == .payload, session.items.contains(where: { $0.id == payloadID }) {
            incomingData = (data, lease)
            defer { incomingData = nil }
            apply(.receivedBytes(id: payloadID, data: data))
        } else {
            defer { lease.release() }
            apply(.control(data))
        }
    }
    func connectionManager(_ connectionManager: ConnectionManager, didReceive stream: InputStream, withID payloadID: PayloadID, from endpointID: EndpointID, cancellationToken token: CancellationToken) {
        #if !AIRQUICK_P2P_EPOCH_OPERATIONS
        token.cancel()
        #endif
    }
    func connectionManager(_ connectionManager: ConnectionManager, didReceive stream: InputStream, withID payloadID: PayloadID, from endpointID: EndpointID, cancellationToken token: CancellationToken, epoch: UInt64) {
        #if !AIRQUICK_P2P_EPOCH_OPERATIONS
        token.cancel()
        #endif
        if endpointID == peer && epoch != 0 && epoch == originEpoch { fail() }
    }
    func connectionManager(_ connectionManager: ConnectionManager, didStartReceivingResourceWithID payloadID: PayloadID, from endpointID: EndpointID, at localURL: URL, withName name: String, cancellationToken token: CancellationToken) {
        #if !AIRQUICK_P2P_EPOCH_OPERATIONS
        token.cancel()
        #endif
    }
    func connectionManager(_ connectionManager: ConnectionManager, didStartReceivingResourceWithID payloadID: PayloadID, from endpointID: EndpointID, at localURL: URL, withName name: String, cancellationToken token: CancellationToken, epoch: UInt64) {
        guard endpointID == peer, epoch != 0, epoch == originEpoch else {
            #if !AIRQUICK_P2P_EPOCH_OPERATIONS
            token.cancel()
            #endif
            return
        }
        guard session?.role == .receiver, session?.phase == .payload,
              session?.items.contains(where: { $0.id == payloadID && $0.kind == .file }) == true,
              resources[payloadID] == nil else {
            #if !AIRQUICK_P2P_EPOCH_OPERATIONS
            token.cancel()
            #endif
            fail(); return
        }
        resources[payloadID] = localURL
        if completedPayloads.contains(payloadID) { consumeResource(payloadID) }
        #if !AIRQUICK_P2P_EPOCH_OPERATIONS
        if !completedPayloads.contains(payloadID) { tokens[payloadID] = token }
        #endif
    }
    private func consumeResource(_ payloadID: Int64) {
        guard let url = resources.removeValue(forKey: payloadID),
              let size = session?.items.first(where: { $0.id == payloadID })?.size else { return }
        apply(.receivedFile(id: payloadID, url: url, size: size))
    }
    func connectionManager(_ connectionManager: ConnectionManager, didReceiveTransferUpdate update: TransferUpdate, from endpointID: EndpointID, forPayload payloadID: PayloadID) {}
    func connectionManager(_ connectionManager: ConnectionManager, didReceiveTransferUpdate update: TransferUpdate, from endpointID: EndpointID, forPayload payloadID: PayloadID, epoch: UInt64) {
        guard endpointID == peer, epoch != 0, epoch == originEpoch else { return }
        if pendingControls.contains(payloadID) {
            switch update {
            case .success:
                tokens.removeValue(forKey: payloadID); pendingOutgoing.remove(payloadID)
                pendingControls.remove(payloadID)
                if disconnectPending && pendingControls.isEmpty { requestDisconnect() }
            case .failure, .canceled: if !publishing { fail() }
            case .progress: break
            @unknown default: fail()
            }
            return
        }
        guard !publishing, !controlIDs.contains(payloadID), let session, session.items.contains(where: { $0.id == payloadID }) else { return }
        switch update {
        case .success:
            guard completedPayloads.insert(payloadID).inserted else { return }
            tokens.removeValue(forKey: payloadID); pendingOutgoing.remove(payloadID)
            if session.role == .receiver { consumeResource(payloadID) }
            apply(.payloadSucceeded(id: payloadID))
            if self.session?.phase == .waitingForPeer {
                let g = generation
                let timer = DispatchWorkItem { [weak self] in if self?.generation == g { self?.apply(.timeout) } }
                completionTimer = timer; DispatchQueue.main.asyncAfter(deadline: .now() + completionTimeoutSeconds, execute: timer)
            }
        case .progress(let progress): apply(.progress(id: payloadID, bytes: progress.completedUnitCount))
        case .failure, .canceled: fail()
        @unknown default: fail()
        }
    }
}
#if AIRQUICK_P2P_SDK_GATE
// The bound epoch is the SDK callback's originating epoch, never a fresh lookup.
final class AQP2PSDKIngressGate: AQP2PIngressGate {
    private let manager: ConnectionManager
    private var peer: String?, epoch: UInt64 = 0
    private var paths: [Int64: URL] = [:]
    private var lease: IncomingPayloadLease?
    init(manager: ConnectionManager) { self.manager = manager }
    func bind(peer: String, epoch: UInt64) -> Bool {
        guard self.peer == nil, !peer.isEmpty, epoch != 0 else { return false }
        self.peer = peer; self.epoch = epoch; return true
    }
    func register(peer: String, epoch: UInt64, items: [AQP2PSession.Item], directory: URL) -> Bool {
        guard self.peer == peer, self.epoch == epoch, epoch != 0, paths.isEmpty, directory.isFileURL else { return false }
        let directory = directory.standardizedFileURL
        guard !directory.path.utf8.contains(0) else { return false }
        let fd = open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return false }; defer { close(fd) }
        var mapping: [Int64: URL] = [:]
        let specs: [[String: Any]] = items.map { item in
            let name = item.kind == .text ? "Shared Text.txt" : item.kind == .url ? "Shared URL" : item.name
            let path = item.kind == .file ? item.relativePath : name
            mapping[item.id] = directory.appendingPathComponent(path, isDirectory: false)
            return ["payloadID": item.id, "size": item.size, "name": name, "parentFolder": item.parentFolder,
                    "kind": item.kind == .file ? "file" : item.kind == .text ? "text" : "url"]
        }
        guard manager.aqRegisterIncoming(endpoint: peer, epoch: epoch, directoryFD: fd,
                                         directoryPath: directory.path, items: specs) else { return false }
        guard let lease = manager.aqRetainIncoming(endpoint: peer, epoch: epoch) else {
            manager.aqRevokeIncoming(endpoint: peer, epoch: epoch); return false
        }
        self.lease = lease
        paths = mapping; return true
    }
    func completedFile(peer: String, epoch: UInt64, id: Int64, url: URL, expectedSize: Int64) -> URL? {
        guard self.peer == peer, self.epoch == epoch, let expected = paths[id], url.standardizedFileURL == expected,
              lease?.verifyCommitted(id: id) == true else { return nil }
        return expected
    }
    func storeBytes(peer: String, epoch: UInt64, id: Int64, data: Data) -> URL? {
        guard self.peer == peer, self.epoch == epoch, let expected = paths[id],
              lease?.writeApprovedBytes(id: id, data: data) == true,
              lease?.verifyCommitted(id: id) == true else { return nil }
        return expected
    }
    func consumeURL(peer: String, epoch: UInt64, id: Int64, size: Int) -> Bool {
        self.peer == peer && self.epoch == epoch && paths[id] != nil && size >= 0 &&
            lease?.consumeApprovedURL(id: id, size: Int64(size)) == true
    }
    func acknowledgePublished(peer: String, epoch: UInt64, ids: [Int64]) -> Bool {
        guard self.peer == peer, self.epoch == epoch, !ids.isEmpty,
              ids.allSatisfy({ paths[$0] != nil }) else { return false }
        #if AIRQUICK_P2P_PUBLISH_ACK
        return lease?.acknowledgePublished(ids: ids) == true
        #else
        return false
        #endif
    }
    func revoke(peer: String, epoch: UInt64) {
        guard self.peer == peer, self.epoch == epoch, epoch != 0 else { return }
        lease?.revoke(); lease = nil
        manager.aqRevokeIncoming(endpoint: peer, epoch: epoch)
        self.peer = nil; self.epoch = 0; paths.removeAll()
    }
}
#endif

private extension AQP2PSession.Effect {
    var isCancellation: Bool { if case .cancelled = self { return true }; if case .declined = self { return true }; return false }
}
#endif
