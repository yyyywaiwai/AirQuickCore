#!/bin/sh
set -eu
here=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
root=$(CDPATH= cd -- "$here/../.." && pwd)
sdk="${AQ_NEARBY_SDK:-$root/.build/nearby-sdk-product}"
[ $# -ne 0 ] || set -- "$sdk/internal/platform/implementation/apple/wifi_lan.mm" "$sdk/internal/platform/implementation/apple/wifi_hotspot.mm"
out=$(mktemp -d "${TMPDIR:-/tmp}/aq-wifi-memory.XXXXXX")
trap 'rm -rf "$out"' EXIT HUP INT TERM
for source do
python3 - "$source" "$out/wifi-streams.inc" <<'PY'
from pathlib import Path
import sys
s = Path(sys.argv[1]).read_text()
kind = 'WifiHotspot' if '#pragma mark - WifiHotspotInputStream' in s else 'WifiLan'
body = s.split('#pragma mark - ' + kind + 'InputStream', 1)[1].split('#pragma mark - ' + kind + 'Socket', 1)[0]
Path(sys.argv[2]).write_text(body.replace(kind + 'InputStream', 'WifiLanInputStream').replace(kind + 'OutputStream', 'WifiLanOutputStream'))
PY
common="$sdk/internal/platform/implementation/apple/Mediums/WiFiCommon"
xcrun clang++ -x objective-c++ -std=c++17 -fobjc-arc -fblocks -Wno-nullability-completeness \
  -I "$sdk" -I "$out" "$here/wifi-stream-memory.mm" "$common/GNCNWFrameworkSocket.mm" \
  "$common/GNCNWFrameworkError.m" -framework Foundation -framework Network -o "$out/check"
"$out/check"
done
