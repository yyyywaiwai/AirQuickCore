#!/bin/sh
set -eu
cd "$(dirname "$0")/../.."
dir=$(mktemp -d "${TMPDIR:-/tmp}/airquick-text-wire.XXXXXX")
trap 'rm -rf "$dir"' EXIT HUP INT TERM
protobuf=${SWIFT_PROTOBUF_SOURCES:-.build/core/SourcePackages/checkouts/swift-protobuf/Sources/SwiftProtobuf}
if [ ! -d "$protobuf" ]; then echo "SwiftProtobuf sources not found: $protobuf" >&2; exit 1; fi
xcrun swiftc -swift-version 5 -emit-library -emit-module -module-name SwiftProtobuf \
  "$protobuf"/*.swift -o "$dir/libSwiftProtobuf.dylib" -emit-module-path "$dir/SwiftProtobuf.swiftmodule"
cat > "$dir/main.swift" <<'SWIFT'
import Foundation
let text = "こんにちは 👋"
let payload = AQOutgoingContent.text(text).textPayload!
let wire = try AQMakeTextMetadata(payload, id: 123).serializedData()
let decoded = try Sharing_Nearby_TextMetadata(serializedData: wire)
precondition(decoded.type == .text && decoded.size == Int64(text.utf8.count) && decoded.payloadID == 123 && decoded.textTitle == "Text")
precondition(decoded.hasID && decoded.id == 123)
precondition(payload.bytes == Data(text.utf8))
let url = URL(string: "https://example.invalid/a")!
let link = AQOutgoingContent.urls([url]).textPayload!
let linkWire = try AQMakeTextMetadata(link, id: 456).serializedData()
let linkDecoded = try Sharing_Nearby_TextMetadata(serializedData: linkWire)
precondition(linkDecoded.type == .url && linkDecoded.size == Int64(url.absoluteString.utf8.count) && linkDecoded.payloadID == 456)
precondition(linkDecoded.hasID && linkDecoded.id == 456)
precondition(link.bytes == Data(url.absoluteString.utf8))
var control = Sharing_Nearby_Frame()
precondition(!AQIsOptionalPreIntroductionControl(control))
control.version = .v1
precondition(!AQIsOptionalPreIntroductionControl(control))
for type in [Sharing_Nearby_V1Frame.FrameType.certificateInfo, .progressUpdate] {
    control.v1.type = type
    let wire = try control.serializedData()
    let decodedControl = try Sharing_Nearby_Frame(serializedData: wire)
    precondition(AQIsOptionalPreIntroductionControl(decodedControl))
}
for type in [Sharing_Nearby_V1Frame.FrameType.unknownFrameType, .introduction, .response, .cancel, .pairedKeyEncryption, .pairedKeyResult] {
    control.v1.type = type
    precondition(!AQIsOptionalPreIntroductionControl(control))
}
control.v1.type = .introduction; precondition(AQIsExpectedIntroductionControl(control))
control.v1.type = .response; control.v1.introduction = Sharing_Nearby_IntroductionFrame()
precondition(!AQIsExpectedIntroductionControl(control))
control.v1.type = .certificateInfo; control.clearVersion()
precondition(!AQIsOptionalPreIntroductionControl(control))
var incoming = Sharing_Nearby_TextMetadata()
incoming.type = .url; incoming.payloadID = 11
let expected = Data("https://example.invalid/path".utf8)
incoming.size = Int64(expected.count)
let verified = AQIncomingURLPayload(incoming)!
precondition(verified.id == 11 && verified.size == expected.count && verified.validatedURL(expected)?.host == "example.invalid")
precondition(verified.validatedURL(expected.dropLast()) == nil)
for invalid in ["https:relative", "file:///tmp/fixture", "javascript:alert(1)", "https:///hostless"] {
    let data = Data(invalid.utf8); incoming.size = Int64(data.count)
    precondition(AQIncomingURLPayload(incoming)?.validatedURL(data) == nil)
}
incoming.size = 1; precondition(AQIncomingURLPayload(incoming)?.validatedURL(Data([0xff])) == nil)
incoming.clearSize(); precondition(AQIncomingURLPayload(incoming) == nil)
incoming.size = 0; precondition(AQIncomingURLPayload(incoming) == nil)
incoming.size = -1; precondition(AQIncomingURLPayload(incoming) == nil)
incoming.size = 4 * 1024 * 1024; precondition(AQIncomingURLPayload(incoming) != nil)
incoming.size = 4 * 1024 * 1024 + 1; precondition(AQIncomingURLPayload(incoming) == nil)
incoming.size = 1; incoming.clearPayloadID(); precondition(AQIncomingURLPayload(incoming) == nil)
print("real SwiftProtobuf text/URL metadata, incoming URL and optional control validation PASS")
SWIFT
xcrun swiftc -swift-version 5 -I "$dir" -L "$dir" -lSwiftProtobuf -Xlinker -rpath -Xlinker "$dir" \
  tests/core/OutgoingBridgeMocks.swift Sources/AirQuickCore/AQNearbyBridge.swift Sources/AirQuickCore/AQOutgoingWire.swift Sources/AirQuickCore/AQIncomingURLValidation.swift Sources/AirQuickCore/AQIncomingControl.swift \
  Sources/AirQuickCore/Protobuf/wire_format.pb.swift Sources/AirQuickCore/Protobuf/sharing_enums.pb.swift \
  "$dir/main.swift" -o "$dir/check"
"$dir/check"
