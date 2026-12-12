import Foundation
protocol MainAppDelegate: AnyObject {}
protocol ShareExtensionDelegate: AnyObject {}
enum NearbyError: Error {
    case protocolError(String), requiredFieldMissing(String), ukey2, inputOutput, canceled(reason: CancellationReason)
    enum CancellationReason { case userRejected, userCanceled, notEnoughSpace, unsupportedType, timedOut }
}
public struct RemoteDeviceInfo {
    enum DeviceType: Int {
        case unknown = 0, phone, tablet, computer
        static func fromRawValue(value: Int) -> DeviceType { DeviceType(rawValue: value) ?? .unknown }
    }
    let name: String; let type: DeviceType; let id: String?
}
public struct TransferMetadata {
    enum Kind: String { case files, text, url }
    let kind: Kind
    struct File { let parentFolder = ""; let name: String; let size: Int; let mimeType: String }
    let id: String; let pinCode: String?; let files: [File]; let textDescription: String?
    init(files: [File], id: String, pinCode: String?, textDescription: String? = nil, kind: Kind = .files) {
        self.files = files; self.id = id; self.pinCode = pinCode; self.textDescription = textDescription; self.kind = kind
    }
}
final class NearbyConnectionManager {
    static let shared = NearbyConnectionManager()
    weak var mainAppDelegate: MainAppDelegate?
    var completedIncomingURLs: [String: [URL]] = [:]
    var starts = 0
    var listenStarts = 0, listenStops = 0, discoveryStarts = 0, discoveryStops = 0
    func addShareExtensionDelegate(_ value: ShareExtensionDelegate) {}
    func becomeVisible() { listenStarts += 1 }
    func becomeInvisible() { listenStops += 1 }
    func startDeviceDiscovery() { discoveryStarts += 1 }
    func stopDeviceDiscovery() { discoveryStops += 1 }
    var lastContent: AQOutgoingContent?
    func startOutgoingTransfer(deviceID: String, delegate: ShareExtensionDelegate, content: AQOutgoingContent) { starts += 1; lastContent = content }
    func cancelOutgoingTransfer(id: String) {}
    func cancelIncomingTransfer(id: String) {}
    func submitUserConsent(transferID: String, accept: Bool, destination: URL?) {}
}
