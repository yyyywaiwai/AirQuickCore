#!/bin/sh
set -eu
cd "$(dirname "$0")/../.."
dir=$(mktemp -d "${TMPDIR:-/tmp}/airquick-transfer-io.XXXXXX")
trap 'rm -rf "$dir"' EXIT HUP INT TERM
cp tests/core/TransferIOTests.swift "$dir/main.swift"
xcrun swiftc Sources/AirQuickCore/AQTransferIO.swift "$dir/main.swift" -o "$dir/test"
"$dir/test"
