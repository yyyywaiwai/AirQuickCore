#!/bin/sh
set -eu
cd "$(dirname "$0")/../.."
root=$PWD
G="${AQ_NEARBY_SDK:-$root/.build/nearby-sdk-product}"
dir=$(mktemp -d "${TMPDIR:-/tmp}/aq-publication-lease.XXXXXX")
trap 'rm -rf "$dir"' EXIT HUP INT TERM
python3 - "$G" "$dir/lease.mm" <<'PY'
from pathlib import Path
import sys
root, output = Path(sys.argv[1]), Path(sys.argv[2])
source = (root / 'connections/swift/NearbyCoreAdapter/Sources/GNCCoreAdapter.mm').read_text()
start = source.index('#if defined(AQ_INGRESS_GATE_EXPERIMENT)\nstatic bool AQPublicationIDs(')
end = source.index('@interface GNCCoreAdapter () {', start)
output.write_text('''#include <algorithm>
#include <memory>
#include <vector>
#include "connections/implementation/aq_ingress_policy.h"
#import "connections/swift/NearbyCoreAdapter/Sources/Public/NearbyCoreAdapter/GNCCoreAdapter.h"
''' + source[start:end] + Path('tests/p2p-sdk/publication-lease.mm').read_text())
PY
xcrun clang++ -std=c++20 -fobjc-arc -fblocks -DAQ_INGRESS_GATE_EXPERIMENT=1 -I "$G" \
  "$dir/lease.mm" "$G/connections/implementation/aq_ingress_policy.cc" -framework Foundation -o "$dir/check"
"$dir/check"
