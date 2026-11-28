import Foundation
import Darwin

let maxFrame = 5 * 1024 * 1024
var idle = AQByteIdleDeadline(interval: 30)
precondition(!idle.expired(at: 1_000)) // PIN/consent is never timed out.
idle.activity(at: 1_000)
precondition(idle.deadline == nil)
idle.start(at: 1_000)
precondition(idle.deadline == 1_030 && !idle.expired(at: 1_029))
idle.activity(at: 1_029)
precondition(!idle.expired(at: 1_030) && idle.deadline == 1_059) // stale event
precondition(idle.expired(at: 1_059))
idle.stop()
precondition(!idle.expired(at: .max))

var slow = AQFrameAccumulator(maximumExclusive: 5 * 1024 * 1024)
var slowIdle = AQByteIdleDeadline(interval: 30)
var now: UInt64 = 0
slowIdle.start(at: now)
for byte: UInt8 in [0, 0, 0, 8, 1, 2, 3, 4, 5, 6, 7, 8] {
    now += 29
    precondition(!slowIdle.expired(at: now))
    _ = try slow.receive(Data([byte]), endOfStream: false)
    slowIdle.activity(at: now)
}
precondition(now > 300 && !slowIdle.expired(at: now)) // progress within each frame keeps extending idle

var reader = AQFrameAccumulator(maximumExclusive: maxFrame)
for byte: UInt8 in [0, 0, 0, 3] {
    let result = try reader.receive(Data([byte]), endOfStream: false)
    precondition(result.frame == nil && !result.truncated)
}
precondition(reader.bytesNeeded == 3)
let first = try reader.receive(Data([65]), endOfStream: false)
precondition(first.frame == nil && !first.truncated && reader.bytesNeeded == 2)
let final = try reader.receive(Data([66, 67]), endOfStream: true)
precondition(final.frame == Data("ABC".utf8) && !final.truncated) // process data before FIN
precondition(!reader.hasPartialFrame)
var short = AQFrameAccumulator(maximumExclusive: maxFrame)
_ = try short.receive(Data([0, 0, 0, 3]), endOfStream: false)
let partial = try short.receive(Data([1, 2]), endOfStream: true)
precondition(partial.frame == nil && partial.truncated)
for prefix: [UInt8] in [[1], [0, 0x50], [0, 0, 0, 0], [0, 0x50, 0, 0]] {
    var invalid = AQFrameAccumulator(maximumExclusive: maxFrame)
    do { _ = try invalid.receive(Data(prefix), endOfStream: false); preconditionFailure("invalid prefix") }
    catch AQFrameAccumulator.Failure.invalidLength { }
}
var validBoundary = AQFrameAccumulator(maximumExclusive: maxFrame)
_ = try validBoundary.receive(Data([0, 0x4f, 0xff, 0xff]), endOfStream: false)
precondition(validBoundary.bytesNeeded == maxFrame - 1)
var excess = AQFrameAccumulator(maximumExclusive: maxFrame)
do { _ = try excess.receive(Data([0, 0, 0, 1, 1]), endOfStream: false); preconditionFailure("excess") }
catch AQFrameAccumulator.Failure.excessBytes { }

var lifetime = AQConnectionLifetime()
precondition(lifetime.beginClose(at: 100, timeout: 3) && !lifetime.beginClose(at: 101, timeout: 3))
precondition(!lifetime.closeExpired(at: 102) && lifetime.closeExpired(at: 103))
precondition(lifetime.finish() && !lifetime.finish() && !lifetime.beginClose(at: 104, timeout: 3))
precondition(lifetime.state == .closed) // FIN completion / close deadline / cancel cannot terminate twice.
var successful = AQConnectionLifetime()
precondition(successful.beginClose(at: 100, timeout: 3)) // process complete payload before simultaneous FIN
precondition(successful.finish() && !successful.finish()) // later stale timer cannot change outcome
precondition(!successful.closeExpired(at: 103))
precondition(AQReadResult(isClosing: true, hasError: false, isComplete: true, contextIsFinal: true, hasBytes: true) == .awaitWrite)
precondition(AQReadResult(isClosing: true, hasError: true, isComplete: true, contextIsFinal: true, hasBytes: true) == .error)
precondition(AQReadResult(isClosing: false, hasError: false, isComplete: true, contextIsFinal: true, hasBytes: false) == .readEOF)
precondition(AQReadResult(isClosing: false, hasError: false, isComplete: true, contextIsFinal: false, hasBytes: false) == .next)
precondition(AQReadResult(isClosing: false, hasError: false, isComplete: true, contextIsFinal: nil, hasBytes: false) == .error)
precondition(AQReadResult(isClosing: false, hasError: true, isComplete: false, contextIsFinal: nil, hasBytes: true) == .error)

let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
defer { try? FileManager.default.removeItem(at: dir) }
let completed = dir.appendingPathComponent("completed")
try Data("complete".utf8).write(to: completed)
func create(_ name: String) throws -> (URL, FileHandle, AQOwnedFileIdentity) {
    let url = dir.appendingPathComponent(name)
    let fd = open(url.path, O_WRONLY | O_CREAT | O_EXCL, 0o600)
    precondition(fd >= 0)
    let identity = AQOwnedFileIdentity.fromDescriptor(fd)!
    return (url, FileHandle(fileDescriptor: fd, closeOnDealloc: true), identity)
}
let one = try create("one"), two = try create("two"), replaced = try create("replaced"), link = try create("link")
let moved = dir.appendingPathComponent("moved")
try FileManager.default.moveItem(at: replaced.0, to: moved)
try Data("user data".utf8).write(to: replaced.0)
let movedLink = dir.appendingPathComponent("moved-link")
try FileManager.default.moveItem(at: link.0, to: movedLink)
try FileManager.default.createSymbolicLink(atPath: link.0.path, withDestinationPath: two.0.path)
var closeCount = 0, removeCount = 0
let files = [one, two, replaced, link].enumerated().map { index, item in
    AQPartialFile(url: item.0, identity: item.2, close: {
        closeCount += 1; try item.1.close()
        if index == 0 { throw NSError(domain: "test", code: 1) }
    })
}
let failures = AQCleanupPartialFiles(files) { url in
    precondition(closeCount == files.count) // even failed close does not stop the other close attempts
    removeCount += 1
    if removeCount == 1 { throw NSError(domain: "test", code: 2) }
    try FileManager.default.removeItem(at: url)
}
precondition(failures == 4 && removeCount == 2) // close + unlink + replaced + symlink
precondition(FileManager.default.fileExists(atPath: one.0.path))
precondition(!FileManager.default.fileExists(atPath: two.0.path)) // first unlink failure did not stop later unlink
let preserved = try Data(contentsOf: replaced.0)
precondition(preserved == Data("user data".utf8))
let completeData = try Data(contentsOf: completed)
precondition(completeData == Data("complete".utf8))
var symlinkInfo = stat(); precondition(lstat(link.0.path, &symlinkInfo) == 0 && symlinkInfo.st_mode & mode_t(S_IFMT) == mode_t(S_IFLNK))
print("Transfer IO deterministic tests passed")

// ACK is telemetry only; local completion is not terminal success.
var delivery = AQOutboundDelivery()
delivery.addPayload(11); delivery.addPayload(12)
precondition(delivery.acknowledge(99) == .unknown)
precondition(delivery.acknowledge(11) == .matched)
precondition(delivery.acknowledge(11) == .duplicate)
precondition(delivery.localWritesComplete() && delivery.waiting && !delivery.terminal)
precondition(delivery.acknowledge(12) == .matched && delivery.waiting)
precondition(delivery.finish(cleanPeerClose: true, hasError: false) == true)
precondition(delivery.finish(cleanPeerClose: true, hasError: false) == nil) // stale timer/close
var early = AQOutboundDelivery(); early.addPayload(1)
precondition(early.finish(cleanPeerClose: true, hasError: false) == false)
var failed = AQOutboundDelivery(); failed.addPayload(1); precondition(failed.localWritesComplete())
precondition(failed.finish(cleanPeerClose: true, hasError: true) == false)
var cancelled = AQOutboundDelivery(); cancelled.addPayload(1); precondition(cancelled.localWritesComplete())
precondition(cancelled.finish(cleanPeerClose: false, hasError: true) == false)
var timeout = AQOutboundDelivery(); timeout.addPayload(1); precondition(timeout.localWritesComplete())
precondition(timeout.finish(cleanPeerClose: false, hasError: true) == false)
precondition(timeout.finish(cleanPeerClose: true, hasError: false) == nil)
print("Outbound completion / ACK lifecycle tests passed")
