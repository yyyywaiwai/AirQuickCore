#!/bin/sh
set -eu
cd "$(dirname "$0")/../.."
dir=$(mktemp -d "${TMPDIR:-/tmp}/airquick-device-name.XXXXXX")
trap 'rm -rf "$dir"' EXIT HUP INT TERM
for variant in tweak app; do
    set --
    if [ "$variant" = app ]; then set -- -D AIRQUICK_APP_PUBLIC_TRANSPORT; fi
    xcrun swiftc "$@" Sources/AirQuickCore/EndpointInfo.swift tests/core/DeviceNameTests.swift -o "$dir/$variant"
    "$dir/$variant"
done
