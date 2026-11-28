#!/bin/sh
set -eu
here=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
root=$(CDPATH= cd -- "$here/../.." && pwd)
sdk="${AQ_NEARBY_SDK:-$root/.build/nearby-sdk-product}"
source="${1:-$sdk/internal/platform/implementation/apple/Mediums/BLE/GNCBLEMedium.m}"
client="${2:-$sdk/internal/platform/implementation/apple/Mediums/BLE/GNCBLEL2CAPClient.m}"
out=$(mktemp -d "${TMPDIR:-/tmp}/aq-l2cap-disconnect.XXXXXX")
trap 'rm -rf "$out"' EXIT HUP INT TERM
python3 - "$source" "$client" "$out" <<'PY'
from pathlib import Path
import sys

def extract(path, marker):
    source = Path(path).read_text()
    assert source.count(marker) == 1, f'expected one production {marker} method'
    start = source.index(marker)
    body = source.index('{', start)
    depth = 1
    end = body + 1
    while depth and end < len(source):
        depth += (source[end] == '{') - (source[end] == '}')
        end += 1
    assert depth == 0, f'unbalanced production {marker} method'
    return source[start:end] + '\n'

method = extract(sys.argv[1], '- (void)openL2CAPChannelWithPSM:')
assert method.count('initWithRequestDisconnectionHandler:') == 1
assert method.count('cancelPeripheralConnection:') == 1
assert method.count('connectToPeripheral:remotePeripheral') == 1
Path(sys.argv[3], 'medium-open.inc').write_text(method)
Path(sys.argv[3], 'medium-pause.inc').write_text(extract(sys.argv[1], '- (void)pauseMediumScanning:'))
Path(sys.argv[3], 'medium-resume.inc').write_text(extract(sys.argv[1], '- (void)resumeMediumScanning:'))
cxx = Path(sys.argv[1]).parents[2] / 'ble_medium.mm'
pause = extract(cxx, 'bool BleMedium::PauseMediumScanning()')
assert 'pauseMediumScanning:' in pause and 'StopScanning()' not in pause

method = extract(sys.argv[2], '- (void)disconnect {')
assert method.count('_requestDisconnectionHandler(localPeripheral)') == 1
assert method.count('_peripheral = nil;') == 1
assert method.count('.peripheralDelegate = nil;') == 1
Path(sys.argv[3], 'client-disconnect.inc').write_text(method)
Path(sys.argv[3], 'client-open.inc').write_text(extract(sys.argv[2], '- (void)openL2CAPChannelWithPSM:'))
Path(sys.argv[3], 'client-did-open.inc').write_text(extract(sys.argv[2], '- (void)gnc_peripheral:'))
Path(sys.argv[3], 'client-close.inc').write_text(extract(sys.argv[2], '- (void)closeL2CAPChannel {'))
PY
xcrun clang -fobjc-arc -fblocks -Wall -Wextra -Werror -Wno-unused-parameter \
  -Wno-nullability-completeness -I "$out" \
  "$here/l2cap-disconnection.m" -framework Foundation -o "$out/check"
"$out/check"
