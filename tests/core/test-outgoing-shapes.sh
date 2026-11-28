#!/bin/sh
set -eu
cd "$(dirname "$0")/../.."
dir=$(mktemp -d "${TMPDIR:-/tmp}/airquick-outgoing-shapes.XXXXXX")
trap 'rm -rf "$dir"' EXIT HUP INT TERM
cat > "$dir/main.swift" <<'SWIFT'
import Foundation
precondition(AQSafeIncomingError(NearbyError.protocolError("Invalid file metadata")) == "file_metadata")
precondition(AQSafeIncomingError(NearbyError.protocolError("File payload ID PRIVATE is not known")) == "unknown_file_payload")
precondition(AQSafeIncomingError(NearbyError.protocolError("PRIVATE filename or PIN")) == "protocol_other")
precondition(AQSafeIncomingError(NearbyError.requiredFieldMissing("PRIVATE")) == "missing_field_other")
precondition(AQSafeIncomingError(NSError(domain: "PRIVATE", code: 1)) == "other")
let bridge = AQNearbyBridge.shared
let manager = NearbyConnectionManager.shared
let file = URL(fileURLWithPath: "/fixture")
let local = URL(string: "file://localhost/fixture")!
let remote = URL(string: "file://remote-host/fixture")!
let https = URL(string: "https://example.invalid/a")!
let http = URL(string: "http://example.invalid/b")!
let tel = URL(string: "tel:123")!
let missingHost = URL(string: "https:relative")!
let urlPrefix = "https://example.invalid/"
let limit = 4 * 1024 * 1024
let boundaryURL = URL(string: urlPrefix + String(repeating: "a", count: limit - urlPrefix.utf8.count))!
let overURL = URL(string: urlPrefix + String(repeating: "a", count: limit + 1 - urlPrefix.utf8.count))!
for valid in [[file], [file, local], [https], [http], [boundaryURL]] {
    precondition(AQOutgoingURLsAreSupported(valid), "valid URL shape rejected")
}
bridge.startDiscovery()
bridge.addDevice(device: RemoteDeviceInfo(name: "test", type: .phone, id: "device"))
for invalid in [[], [remote], [file, remote], [file, https], [https, http], [tel], [missingHost], [overURL]] {
    precondition(!AQOutgoingURLsAreSupported(invalid), "invalid URL shape accepted")
    bridge.send(to: "device", urls: invalid, identifier: UUID().uuidString)
}
precondition(manager.starts == 0, "invalid input reached manager")
bridge.send(to: "device", urls: [file], identifier: "valid")
precondition(manager.starts == 1, "valid input did not reach manager")
precondition(bridge.cancelOutgoingTransfer("valid"))
let sample = "こんにちは 👋"
let text = AQOutgoingContent.text(sample)
let payload = text.textPayload!
precondition(text.isValid && payload.kind == .plain && payload.title == "Text")
precondition(payload.bytes == Data(sample.utf8) && payload.bytes.count > sample.count)
precondition(!AQOutgoingContent.text("").isValid)
precondition(AQOutgoingContent.text(String(repeating: "a", count: 4 * 1024 * 1024)).isValid)
precondition(!AQOutgoingContent.text(String(repeating: "a", count: 4 * 1024 * 1024 + 1)).isValid)
let urlPayload = AQOutgoingContent.urls([https]).textPayload!
precondition(urlPayload.kind == .url && urlPayload.bytes == Data(https.absoluteString.utf8))
bridge.send(to: "device", text: "", identifier: "empty")
precondition(manager.starts == 1, "empty text reached manager")
bridge.send(to: "device", text: sample, identifier: "text")
precondition(manager.starts == 2 && manager.lastContent?.textPayload?.bytes == Data(sample.utf8), "text not passed to manager")
var kinds: [String] = []
let observer = NotificationCenter.default.addObserver(forName: .init("AQTransferChanged"), object: bridge, queue: .main) { event in
    if event.userInfo?["state"] as? String == "consent", let kind = event.userInfo?["kind"] as? String { kinds.append(kind) }
}
let sender = RemoteDeviceInfo(name: "test", type: .phone, id: "device")
for kind in [TransferMetadata.Kind.files, .text, .url] {
    bridge.obtainUserConsent(for: TransferMetadata(files: [], id: "test", pinCode: nil, textDescription: "title", kind: kind), from: sender)
}
let deadline = Date(timeIntervalSinceNow: 2)
while kinds.count < 3 && Date() < deadline { RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.01)) }
NotificationCenter.default.removeObserver(observer)
precondition(kinds == ["files", "text", "url"], "consent kind missing or reordered")
bridge.stopDiscovery()
print("outgoing guards and incoming consent kind PASS")
SWIFT
xcrun swiftc tests/core/OutgoingBridgeMocks.swift Sources/AirQuickCore/AQNearbyBridge.swift "$dir/main.swift" -o "$dir/check"
"$dir/check"
