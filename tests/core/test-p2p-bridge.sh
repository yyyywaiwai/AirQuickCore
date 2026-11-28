#!/bin/sh
set -eu
cd "$(dirname "$0")/../.."
dir=$(mktemp -d "${TMPDIR:-/tmp}/airquick-p2p-bridge.XXXXXX")
trap 'rm -rf "$dir"' EXIT HUP INT TERM
cp tests/core/P2PBridgeTests.swift "$dir/main.swift"
xcrun swiftc tests/core/OutgoingBridgeMocks.swift Sources/AirQuickCore/AQNearbyBridge.swift "$dir/main.swift" -o "$dir/check"
"$dir/check"

if xcrun swiftc -typecheck -DAIRQUICK_P2P_TRANSPORT tests/core/OutgoingBridgeMocks.swift Sources/AirQuickCore/AQNearbyBridge.swift > "$dir/incomplete.log" 2>&1; then
  echo "P2P transport without SDK capability flags unexpectedly built" >&2; exit 1
fi
grep -q 'P2P transport requires the complete Nearby SDK gate' "$dir/incomplete.log"
echo 'P2P incomplete graph compile guard PASS'
