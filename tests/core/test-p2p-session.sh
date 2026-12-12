#!/bin/sh
set -eu
cd "$(dirname "$0")/../.."
dir=$(mktemp -d "${TMPDIR:-/tmp}/airquick-p2p-session.XXXXXX")
trap 'rm -rf "$dir"' EXIT HUP INT TERM
protobuf=${SWIFT_PROTOBUF_SOURCES:-.build/core/SourcePackages/checkouts/swift-protobuf/Sources/SwiftProtobuf}
test -d "$protobuf" || { echo "SwiftProtobuf sources not found: $protobuf" >&2; exit 1; }
xcrun swiftc -swift-version 5 -emit-library -emit-module -module-name SwiftProtobuf "$protobuf"/*.swift -o "$dir/libSwiftProtobuf.dylib" -emit-module-path "$dir/SwiftProtobuf.swiftmodule"
xcrun swiftc -swift-version 5 -I "$dir" -L "$dir" -lSwiftProtobuf -Xlinker -rpath -Xlinker "$dir" \
 tests/core/OutgoingBridgeMocks.swift Sources/AirQuickCore/AQNearbyBridge.swift Sources/AirQuickCore/AQOutgoingWire.swift Sources/AirQuickCore/AQP2PSession.swift Sources/AirQuickCore/AQFolderTransfer.swift \
 Sources/AirQuickCore/AQQRPairing.swift Sources/AirQuickCore/EndpointInfo.swift Sources/AirQuickCore/Data+Extensions.swift \
 Sources/AirQuickCore/Protobuf/wire_format.pb.swift Sources/AirQuickCore/Protobuf/sharing_enums.pb.swift tests/core/AQP2PSessionTests.swift -o "$dir/check"
"$dir/check"
