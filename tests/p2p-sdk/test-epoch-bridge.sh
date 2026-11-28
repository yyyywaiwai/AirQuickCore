#!/bin/sh
set -eu
here=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
out=$(mktemp -d "${TMPDIR:-/tmp}/aq-epoch-test.XXXXXX")
trap 'rm -rf "$out"' EXIT HUP INT TERM
root=$(CDPATH= cd -- "$here/../.." && pwd)
G="${AQ_NEARBY_SDK:-$root/.build/nearby-p2p-prototype/nearby}"
src="$G/connections/swift/NearbyConnections/Sources"
xcrun swiftc -swift-version 5 -emit-library -emit-module -module-name NearbyCoreAdapter "$here/NearbyCoreAdapterMock.swift" -emit-module-path "$out/NearbyCoreAdapter.swiftmodule" -o "$out/libNearbyCoreAdapter.dylib"
xcrun swiftc -swift-version 5 -I "$out" -L "$out" -lNearbyCoreAdapter -Xlinker -rpath -Xlinker "$out" \
 "$src/ConnectionManager.swift" "$src/Discoverer.swift" "$src/Medium.swift" "$src/Internal/Connection.swift" "$src/Internal/Discovery.swift" "$src/Internal/Payload.swift" "$src/TransferUpdate.swift" "$src/CancellationToken.swift" "$src/EndpointID.swift" "$src/PayloadID.swift" "$here/main.swift" -o "$out/check"
"$out/check"
