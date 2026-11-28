#!/bin/sh
set -eu
here=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
out=$(mktemp -d "${TMPDIR:-/tmp}/aq-holder.XXXXXX")
trap 'rm -rf "$out"' EXIT HUP INT TERM
root=$(CDPATH= cd -- "$here/../.." && pwd)
G="${AQ_NEARBY_SDK:-$root/.build/nearby-p2p-prototype/nearby}"
xcrun clang++ -std=c++20 -fobjc-arc -fblocks -I "$G" "$here/reservation-lifetime.mm" -framework Foundation -o "$out/check"
"$out/check"
