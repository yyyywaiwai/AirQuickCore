#!/bin/sh
set -eu
cd "$(dirname "$0")/../.."
products="$PWD/.build/p2p-sdk-full-macos/Build/Products/Release"
modules="$PWD/.build/p2p-sdk-full-macos/Build/Intermediates.noindex/GeneratedModuleMaps"
[ -f "$products/SDKGraphMac.framework/SDKGraphMac" ] || { echo 'Missing fresh macro-on Mac SDK graph' >&2; exit 1; }
dir=$(mktemp -d "${TMPDIR:-/tmp}/airquick-sdk-deny.XXXXXX")
trap 'rm -rf "$dir"' EXIT HUP INT TERM
xcrun swiftc -I "$products" -F "$products" -framework SDKGraphMac \
  -Xlinker -rpath -Xlinker "$products" -Xcc -DAQ_INGRESS_GATE_EXPERIMENT=1 \
  -Xcc "-fmodule-map-file=$modules/NearbyCoreAdapter.modulemap" \
  -Xcc "-I$PWD/.build/nearby-p2p-prototype/nearby/connections/swift/NearbyCoreAdapter/Sources/Public" \
  tests/p2p-sdk/default_deny_smoke.swift -o "$dir/check"
"$dir/check"
