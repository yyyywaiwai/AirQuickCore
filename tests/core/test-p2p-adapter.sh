#!/bin/sh
set -eu
cd "$(dirname "$0")/../.."
repo=$PWD
dir=$(mktemp -d "${TMPDIR:-/tmp}/airquick-p2p-adapter.XXXXXX")
trap 'rm -rf "$dir"' EXIT HUP INT TERM
mkdir -p "$dir/Sources/NearbyConnections"
cp tests/core/P2PMockNearby.swift "$dir/Sources/NearbyConnections/Mock.swift"
cp -R Sources/AirQuickCore "$dir/Sources/Fixture"
cp tests/core/P2PAdapterTests.swift "$dir/Sources/Fixture/AdapterTests.swift"
for name in BigInt ASN1 SwiftECC; do ln -s "$repo/.build/core/SourcePackages/checkouts/$name/Sources/$name" "$dir/Sources/$name"; done
ln -s "$repo/.build/core/SourcePackages/checkouts/swift-protobuf/Sources/SwiftProtobuf" "$dir/Sources/SwiftProtobuf"
cat > "$dir/Package.swift" <<'MANIFEST'
// swift-tools-version: 5.9
import PackageDescription
let package = Package(name: "AirQuickAdapter", platforms: [.macOS(.v12)], targets: [
 .target(name: "BigInt"), .target(name: "ASN1", dependencies: ["BigInt"]),
 .target(name: "SwiftECC", dependencies: ["ASN1", "BigInt"]), .target(name: "SwiftProtobuf"),
 .target(name: "NearbyConnections"),
 .executableTarget(name: "Fixture", dependencies: ["SwiftECC", "BigInt", "SwiftProtobuf", "NearbyConnections"], swiftSettings: [.define("AIRQUICK_P2P_TRANSPORT"), .define("AIRQUICK_P2P_SDK_GATE"), .define("AIRQUICK_P2P_PUBLISH_ACK"), .define("AIRQUICK_P2P_EPOCH_OPERATIONS")]),
])
MANIFEST
(cd "$dir" && xcrun swift run --scratch-path "$dir/build" Fixture) > "$dir/adapter.log" 2>&1 || { cat "$dir/adapter.log"; exit 1; }
cat "$dir/adapter.log"
grep -Eq 'AirQuick: p2p phase phase=3$' "$dir/adapter.log"
grep -Eq 'AirQuick: p2p failure phase=5 site=[1-9][0-9]*$' "$dir/adapter.log"
(cd "$dir" && xcrun swift run --scratch-path "$dir/build" Fixture --factory-unavailable)

# Exercise app-only stop behavior separately; the normal run retains tweak flags.
(cd "$dir" && xcrun swift run --scratch-path "$dir/build" -Xswiftc -DAIRQUICK_APP_PUBLIC_TRANSPORT Fixture --app-stop-receiving-test)
# The full app configuration must also exercise advertising, discovery and requests.
(cd "$dir" && xcrun swift run --scratch-path "$dir/build" -Xswiftc -DAIRQUICK_APP_PUBLIC_TRANSPORT Fixture)
(cd "$dir" && xcrun swift run --scratch-path "$dir/build" -Xswiftc -DAIRQUICK_APP_PUBLIC_TRANSPORT -Xswiftc -DAIRQUICK_APP_EXTENSION Fixture)
