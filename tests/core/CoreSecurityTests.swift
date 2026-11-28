import XCTest
import Foundation
import Network
import CryptoKit
import CommonCrypto
@testable import AirQuickCore

final class CoreSecurityTests: XCTestCase {
    private let key = [UInt8](repeating: 7, count: 32)
    private let mac = SymmetricKey(data: Data(repeating: 9, count: 32))

    private func makeConnection() -> NearbyConnection {
        let endpoint = NWEndpoint.hostPort(host: "127.0.0.1", port: 1)
        let connection = NearbyConnection(connection: NWConnection(to: endpoint, using: .tcp), id: "test")
        connection.decryptKey = key
        connection.recvHmacKey = mac
        return connection
    }

    private func message(sequence: Int32, iv: Data = Data(repeating: 0, count: 16), badPadding: Bool = false) throws -> Securemessage_SecureMessage {
        var message = Securegcm_DeviceToDeviceMessage()
        message.sequenceNumber = sequence
        message.message = try Location_Nearby_Connections_OfflineFrame().serializedData()
        let plain = badPadding ? Data(repeating: 0, count: 16) : try message.serializedData()
        var encrypted = Data(count: plain.count + 16)
        var length = 0
        let status = encrypted.withUnsafeMutableBytes { output in
            CCCrypt(CCOperation(kCCEncrypt), CCAlgorithm(kCCAlgorithmAES128), CCOptions(badPadding ? 0 : kCCOptionPKCS7Padding),
                    key, kCCKeySizeAES256, [UInt8](repeating: 0, count: 16), [UInt8](plain), plain.count,
                    output.baseAddress, output.count, &length)
        }
        XCTAssertEqual(status, CCCryptorStatus(kCCSuccess))
        var header = Securemessage_HeaderAndBody()
        header.header.encryptionScheme = .aes256Cbc
        header.header.signatureScheme = .hmacSha256
        header.header.iv = iv
        header.body = encrypted.prefix(length)
        var result = Securemessage_SecureMessage()
        result.headerAndBody = try header.serializedData()
        result.signature = Data(HMAC<SHA256>.authenticationCode(for: result.headerAndBody, using: mac))
        return result
    }

    func testAuthenticationPaddingAndSequence() throws {
        let connection = makeConnection()
        var tampered = try message(sequence: 1)
        tampered.signature = Data(repeating: 0, count: 32)
        XCTAssertThrowsError(try connection.decryptAndProcessReceivedSecureMessage(tampered))
        XCTAssertThrowsError(try connection.decryptAndProcessReceivedSecureMessage(message(sequence: 1, iv: Data())))
        XCTAssertThrowsError(try connection.decryptAndProcessReceivedSecureMessage(message(sequence: 1, badPadding: true)))
        XCTAssertNoThrow(try connection.decryptAndProcessReceivedSecureMessage(message(sequence: 1)))
        XCTAssertThrowsError(try connection.decryptAndProcessReceivedSecureMessage(message(sequence: 1)))
    }
    func testIntroductionDoesNotTouchDestinationOrDeleteExistingFile() throws {
        let existing = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let contents = Data("preserve".utf8)
        try contents.write(to: existing)
        defer { try? FileManager.default.removeItem(at: existing) }
        for isText in [false, true] {
            let endpoint = NWEndpoint.hostPort(host: "127.0.0.1", port: 1)
            let connection = InboundNearbyConnection(connection: NWConnection(to: endpoint, using: .tcp), id: UUID().uuidString)
            connection.destinationDirectory = URL(fileURLWithPath: "/dev/null/unwritable", isDirectory: true)
            var frame = Sharing_Nearby_Frame()
            if isText {
                var meta = Sharing_Nearby_TextMetadata()
                meta.type = .text
                meta.size = 1
                meta.payloadID = 1
                frame.v1.introduction.textMetadata = [meta]
            } else {
                var meta = Sharing_Nearby_FileMetadata()
                meta.name = existing.lastPathComponent
                meta.size = 1
                meta.payloadID = 1
                frame.v1.introduction.fileMetadata = [meta]
            }
            XCTAssertNoThrow(try connection.processIntroductionFrame(frame))
            connection.handleConnectionClosure()
            XCTAssertEqual(try Data(contentsOf: existing), contents)
        }
    }

    #if DEBUG
    func testInboundOptionalControlsRetainStageAndConsentGate() throws {
        let endpoint = NWEndpoint.hostPort(host: "127.0.0.1", port: 1)
        let connection = InboundNearbyConnection(connection: NWConnection(to: endpoint, using: .tcp), id: UUID().uuidString)
        connection.preparePreIntroductionForTesting()
        var frame = Sharing_Nearby_Frame()
        frame.version = .v1
        for type in [Sharing_Nearby_V1Frame.FrameType.certificateInfo, .progressUpdate] {
            frame.v1.type = type
            XCTAssertNoThrow(try connection.processTransferSetupFrame(frame))
        }
        frame.v1.type = .unknownFrameType
        XCTAssertThrowsError(try connection.processTransferSetupFrame(frame))
        frame.v1.type = .response
        frame.v1.introduction = Sharing_Nearby_IntroductionFrame()
        XCTAssertThrowsError(try connection.processTransferSetupFrame(frame))
        frame.v1.type = .certificateInfo
        frame.clearVersion()
        XCTAssertThrowsError(try connection.processTransferSetupFrame(frame))
        let body = Data("https://example.invalid/path".utf8)
        var metadata = Sharing_Nearby_TextMetadata()
        metadata.type = .url; metadata.payloadID = 42; metadata.size = Int64(body.count)
        frame.version = .v1; frame.v1.type = .introduction
        frame.v1.introduction.textMetadata = [metadata]
        XCTAssertNoThrow(try connection.processTransferSetupFrame(frame))
        XCTAssertThrowsError(try connection.processBytesPayload(payload: body, id: 42))
        XCTAssertTrue(connection.completedURLs.isEmpty)
    }
    #endif

    func testIncomingURLMetadataAndConsentBoundary() throws {
        func makeConnection() -> InboundNearbyConnection {
            let endpoint = NWEndpoint.hostPort(host: "127.0.0.1", port: 1)
            return InboundNearbyConnection(connection: NWConnection(to: endpoint, using: .tcp), id: UUID().uuidString)
        }
        func frame(_ metadata: Sharing_Nearby_TextMetadata, mixed: Bool = false) -> Sharing_Nearby_Frame {
            var frame = Sharing_Nearby_Frame()
            frame.v1.introduction.textMetadata = [metadata]
            if mixed { frame.v1.introduction.fileMetadata = [Sharing_Nearby_FileMetadata()] }
            return frame
        }
        let bytes = Data("https://example.invalid/path".utf8)
        var metadata = Sharing_Nearby_TextMetadata()
        metadata.type = .url; metadata.payloadID = 42; metadata.size = Int64(bytes.count)
        let connection = makeConnection()
        XCTAssertNoThrow(try connection.processIntroductionFrame(frame(metadata)))
        XCTAssertThrowsError(try connection.processBytesPayload(payload: bytes, id: 42))
        XCTAssertTrue(connection.completedURLs.isEmpty)
        XCTAssertThrowsError(try connection.processIntroductionFrame(frame(metadata)))
        XCTAssertThrowsError(try makeConnection().processIntroductionFrame(frame(metadata, mixed: true)))
        metadata.clearSize()
        XCTAssertThrowsError(try makeConnection().processIntroductionFrame(frame(metadata)))
        metadata.size = 0
        XCTAssertThrowsError(try makeConnection().processIntroductionFrame(frame(metadata)))
        metadata.size = 4 * 1024 * 1024 + 1
        XCTAssertThrowsError(try makeConnection().processIntroductionFrame(frame(metadata)))
        metadata.size = Int64(bytes.count); metadata.clearPayloadID()
        XCTAssertThrowsError(try makeConnection().processIntroductionFrame(frame(metadata)))
    }

    func testOptionalControlsWhileWaitingDoNotAllowFileData() throws {
        let endpoint = NWEndpoint.hostPort(host: "127.0.0.1", port: 1)
        let connection = InboundNearbyConnection(connection: NWConnection(to: endpoint, using: .tcp), id: UUID().uuidString)
        var introduction = Sharing_Nearby_Frame()
        var meta = Sharing_Nearby_FileMetadata()
        meta.name = "test.txt"
        meta.size = 1
        meta.payloadID = 42
        introduction.v1.introduction.fileMetadata = [meta]
        try connection.processIntroductionFrame(introduction)
        for type in [Sharing_Nearby_V1Frame.FrameType.certificateInfo, .progressUpdate] {
            var control = Sharing_Nearby_Frame()
            control.version = .v1
            control.v1.type = type
            XCTAssertNoThrow(try connection.processTransferSetupFrame(control))
        }
        var response = Sharing_Nearby_Frame()
        response.version = .v1
        response.v1.type = .response
        XCTAssertThrowsError(try connection.processTransferSetupFrame(response))
        response.v1.connectionResponse.status = .accept
        XCTAssertNoThrow(try connection.processTransferSetupFrame(response))
        response.v1.connectionResponse.status = .reject
        XCTAssertThrowsError(try connection.processTransferSetupFrame(response)) { error in
            guard case NearbyError.canceled(reason: .userRejected) = error else {
                return XCTFail("Expected peer rejection, got \(error)")
            }
        }
        var chunk = Location_Nearby_Connections_PayloadTransferFrame()
        chunk.payloadHeader.id = 42
        chunk.payloadChunk.body = Data([1])
        XCTAssertThrowsError(try connection.processFileChunk(frame: chunk))
        var unexpected = Sharing_Nearby_Frame()
        unexpected.version = .v1
        unexpected.v1.type = .introduction
        XCTAssertThrowsError(try connection.processTransferSetupFrame(unexpected)) { error in
            XCTAssertTrue(String(describing: error).contains("type 1"))
        }
    }

    func testOutgoingCancelRejectsUnknownAndFailedStart() {
        let completed = expectation(description: "outgoing-only cancellation fails closed")
        DispatchQueue.main.async {
            let bridge = AQNearbyBridge.shared
            let id = UUID().uuidString
            XCTAssertFalse(bridge.cancelOutgoingTransfer(id))
            bridge.send(to: UUID().uuidString, urls: [URL(fileURLWithPath: "/fixture")], identifier: id)
            XCTAssertFalse(bridge.cancelOutgoingTransfer(id))
            XCTAssertFalse(bridge.cancelOutgoingTransfer(id))
            completed.fulfill()
        }
        wait(for: [completed], timeout: 5)
    }

    func testDiscoveryWaitsForLastConsumerAndIgnoresLateResults() {
        let updated = expectation(description: "two device updates and final removal")
        updated.expectedFulfillmentCount = 3
        var names: [[String]] = []
        let token = NotificationCenter.default.addObserver(forName: .init("AQDevicesChanged"), object: AQNearbyBridge.shared, queue: .main) { notification in
            let devices = notification.userInfo?["devices"] as? [[String: Any]] ?? []
            names.append(devices.compactMap { $0["name"] as? String })
            updated.fulfill()
        }
        defer { NotificationCenter.default.removeObserver(token) }
        DispatchQueue.main.async {
            let bridge = AQNearbyBridge.shared
            let id = UUID().uuidString
            bridge.startDiscovery()
            bridge.startDiscovery()
            bridge.addDevice(device: RemoteDeviceInfo(name: "First", type: .phone, id: id))
            bridge.stopDiscovery()
            XCTAssertEqual(bridge.discoveredDevices.first?["name"] as? String, "First")
            bridge.addDevice(device: RemoteDeviceInfo(name: "Renamed", type: .phone, id: id))
            XCTAssertEqual(bridge.discoveredDevices.first?["name"] as? String, "Renamed")
            bridge.stopDiscovery()
            bridge.stopDiscovery()
            bridge.addDevice(device: RemoteDeviceInfo(name: "Stale", type: .phone, id: id))
            bridge.removeDevice(id: id)
            XCTAssertTrue(bridge.discoveredDevices.isEmpty)
        }
        wait(for: [updated], timeout: 5)
        XCTAssertEqual(names, [["First"], ["Renamed"], []])
    }

}
