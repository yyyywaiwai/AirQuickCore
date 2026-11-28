import Foundation
import Darwin

// TCP may split both the length prefix and a frame into arbitrary nonempty pieces.
struct AQFrameAccumulator {
    enum Failure: Error { case invalidLength, excessBytes }
    private let maximumExclusive: Int
    private var prefix = Data()
    private var body = Data()
    private var length: Int?

    init(maximumExclusive: Int) { self.maximumExclusive = maximumExclusive }
    var bytesNeeded: Int { length.map { $0 - body.count } ?? (4 - prefix.count) }
    var hasPartialFrame: Bool { !prefix.isEmpty || length != nil }

    mutating func receive(_ bytes: Data?, endOfStream: Bool) throws -> (frame: Data?, truncated: Bool) {
        let frame = try bytes.flatMap { $0.isEmpty ? nil : try append($0) }
        return (frame, endOfStream && hasPartialFrame)
    }

    mutating func append(_ bytes: Data) throws -> Data? {
        guard !bytes.isEmpty, bytes.count <= bytesNeeded else { throw Failure.excessBytes }
        if length == nil {
            prefix.append(bytes)
            let value = prefix.reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
            let shift = (4 - prefix.count) * 8
            let minimum = value << shift
            let maximum = minimum | ((UInt64(1) << shift) - 1)
            guard maximum >= 1, minimum < UInt64(maximumExclusive) else { throw Failure.invalidLength }
            if prefix.count == 4 {
                let size = Int(value)
                guard size > 0, size < maximumExclusive else { throw Failure.invalidLength }
                length = size
                body.reserveCapacity(size)
            }
            return nil
        }
        body.append(bytes)
        guard body.count == length else { return nil }
        let result = body
        prefix = Data(); body = Data(); length = nil
        return result
    }
}

struct AQConnectionLifetime {
    enum State { case open, closing, closed }
    private(set) var state: State = .open
    private(set) var closeDeadline: UInt64?
    mutating func beginClose(at now: UInt64, timeout: UInt64) -> Bool {
        guard state == .open else { return false }
        state = .closing; closeDeadline = now + timeout; return true
    }
    func closeExpired(at now: UInt64) -> Bool { closeDeadline.map { now >= $0 } ?? false }
    mutating func finish() -> Bool {
        guard state != .closed else { return false }
        state = .closed; closeDeadline = nil; return true
    }
}

enum AQReadDisposition { case next, readEOF, awaitWrite, error }

func AQReadResult(isClosing: Bool, hasError: Bool, isComplete: Bool, contextIsFinal: Bool?, hasBytes: Bool) -> AQReadDisposition {
    if hasError || (isComplete && contextIsFinal == nil) { return .error }
    if isClosing { return .awaitWrite }
    if isComplete && contextIsFinal == true { return .readEOF }
    if !hasBytes && !isComplete { return .error }
    return .next
}

// All operations are serialized on NearbyConnection's queue; callers provide a monotonic clock.
struct AQByteIdleDeadline {
    private let interval: UInt64
    private(set) var deadline: UInt64?
    init(interval: UInt64) { self.interval = interval }
    mutating func start(at now: UInt64) { deadline = now + interval }
    mutating func activity(at now: UInt64) { if deadline != nil { deadline = now + interval } }
    mutating func stop() { deadline = nil }
    func expired(at now: UInt64) -> Bool { deadline.map { now >= $0 } ?? false }
}

struct AQOwnedFileIdentity: Equatable {
    let device: dev_t
    let inode: ino_t
    static func fromDescriptor(_ fd: Int32) -> Self? {
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG) else { return nil }
        return Self(device: info.st_dev, inode: info.st_ino)
    }
    static func atPath(_ path: String) -> Self? {
        var info = stat()
        guard lstat(path, &info) == 0, info.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG) else { return nil }
        return Self(device: info.st_dev, inode: info.st_ino)
    }
}

struct AQPartialFile {
    let url: URL
    let identity: AQOwnedFileIdentity?
    let close: () throws -> Void
}

// Close every descriptor before unlinking any path; skip replaced or unverifiable paths.
@discardableResult
func AQCleanupPartialFiles(_ files: [AQPartialFile], remove: (URL) throws -> Void = { try FileManager.default.removeItem(at: $0) }) -> Int {
    var failures = 0
    for file in files { do { try file.close() } catch { failures += 1 } }
    for file in files {
        guard let identity = file.identity, AQOwnedFileIdentity.atPath(file.url.path) == identity else { failures += 1; continue }
        do { try remove(file.url) } catch { failures += 1 }
    }
    return failures
}

// Local socket writes do not prove peer delivery. All methods run on the connection queue.
struct AQOutboundDelivery {
    enum Ack { case matched, duplicate, unknown }
    private(set) var waiting = false
    private(set) var terminal = false
    private var payloads = Set<Int64>()
    private var acknowledgments = Set<Int64>()
    mutating func addPayload(_ id: Int64) { payloads.insert(id) }
    mutating func acknowledge(_ id: Int64) -> Ack {
        guard payloads.contains(id) else { return .unknown }
        return acknowledgments.insert(id).inserted ? .matched : .duplicate
    }
    mutating func localWritesComplete() -> Bool {
        guard !terminal, !waiting, !payloads.isEmpty else { return false }
        waiting = true; return true
    }
    mutating func finish(cleanPeerClose: Bool, hasError: Bool) -> Bool? {
        guard !terminal else { return nil }
        let success = waiting && cleanPeerClose && !hasError
        terminal = true; waiting = false
        payloads.removeAll(); acknowledgments.removeAll()
        return success
    }
}
