#!/bin/sh
set -eu
cd "$(dirname "$0")/../.."
repo=$PWD
dir=$(mktemp -d "${TMPDIR:-/tmp}/airquick-nw-loopback.XXXXXX")
trap 'rm -rf "$dir"' EXIT HUP INT TERM
mkdir -p "$dir/Sources"
cp -R Sources/AirQuickCore "$dir/Sources/Fixture"
cp tests/core/NWConnectionLoopbackTests.swift "$dir/Sources/Fixture/LoopbackMain.swift"
for name in BigInt ASN1 SwiftECC; do
  ln -s "$repo/.build/core/SourcePackages/checkouts/$name/Sources/$name" "$dir/Sources/$name"
done
ln -s "$repo/.build/core/SourcePackages/checkouts/swift-protobuf/Sources/SwiftProtobuf" "$dir/Sources/SwiftProtobuf"
cat > "$dir/Package.swift" <<'MANIFEST'
// swift-tools-version: 5.9
import PackageDescription
let package = Package(name: "AirQuickLoopback", platforms: [.macOS(.v12)], targets: [
    .target(name: "BigInt"),
    .target(name: "ASN1", dependencies: ["BigInt"]),
    .target(name: "SwiftECC", dependencies: ["ASN1", "BigInt"]),
    .target(name: "SwiftProtobuf"),
    .executableTarget(name: "Fixture", dependencies: ["SwiftECC", "BigInt", "SwiftProtobuf"]),
])
MANIFEST
(cd "$dir" && xcrun swift run --scratch-path "$dir/build" Fixture)
