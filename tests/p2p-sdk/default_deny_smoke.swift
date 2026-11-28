import Foundation
import Darwin
import NearbyConnections

// No discovery, advertisement, connection request, or transport operations.
let directory = FileManager.default.temporaryDirectory.appendingPathComponent("airquick-sdk-deny-\(UUID().uuidString)", isDirectory: true)
try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
defer { try? FileManager.default.removeItem(at: directory) }
let fd = open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
precondition(fd >= 0, "fixture directory open")
defer { close(fd) }
let manager = ConnectionManager(serviceID: "dev.airquick.host-smoke", strategy: .pointToPoint, queue: .main)
let endpoint = "AQ-UNKNOWN-ENDPOINT", epoch: UInt64 = 1, payloadID: Int64 = 123
precondition(!manager.aqIngressGateEnabled, "capability must remain off")
precondition(manager.aqConnectionEpoch(endpoint: endpoint) == 0, "unknown endpoint must have no epoch")
precondition(manager.aqRetainIncoming(endpoint: endpoint, epoch: epoch) == nil, "unknown endpoint must have no publication lease")
let file: [String: Any] = ["payloadID": payloadID, "size": Int64(4), "name": "fixture.bin", "kind": "file"]
precondition(!manager.aqRegisterIncoming(endpoint: endpoint, epoch: epoch, directoryFD: fd, directoryPath: directory.path, items: [file]), "unbound registration")
precondition(!manager.aqWriteApprovedBytes(endpoint: endpoint, epoch: epoch, payloadID: payloadID, data: Data([1,2,3,4])), "unapproved bytes")
precondition(!manager.aqConsumeApprovedURL(endpoint: endpoint, epoch: epoch, payloadID: payloadID, size: 4), "unapproved URL")
precondition(!manager.aqAcknowledgePublished(endpoint: endpoint, epoch: epoch, payloadIDs: [payloadID]), "unapproved publish")
precondition(!manager.aqVerifyCommitted(endpoint: endpoint, epoch: epoch, payloadID: payloadID), "unapproved commit")
let remaining = try FileManager.default.contentsOfDirectory(atPath: directory.path)
precondition(remaining.isEmpty, "no files created")
print("P2P full SDK Swift → ObjC → C++ unknown-endpoint default-deny PASS")
