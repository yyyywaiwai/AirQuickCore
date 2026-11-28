#!/bin/sh
set -eu
cd "$(dirname "$0")/../.."
sdk="${AQ_NEARBY_SDK:-$PWD/.build/nearby-sdk-product}"
out=$(mktemp -d "${TMPDIR:-/tmp}/aq-socket-deadline.XXXXXX")
trap 'rm -rf "$out"' EXIT HUP INT TERM
python3 - "$sdk/internal/platform/implementation/apple/Mediums/WiFiCommon/GNCNWFrameworkSocket.mm" "$out" <<'PY'
from pathlib import Path
import re,sys
s=Path(sys.argv[1]).read_text();out=Path(sys.argv[2])
constant=re.search(r'static const NSTimeInterval kConnectionWriteTimeout = [0-9.]+;',s)
assert constant
out.joinpath('deadline.inc').write_text(constant[0])
a=s.index('- (BOOL)sendData:');b=s.index('{',a);end=b+1;depth=1
while depth:
 depth+=(s[end]=='{')-(s[end]=='}');end+=1
out.joinpath('socket-send.inc').write_text(s[a:end])
PY
xcrun clang++ -std=c++17 -fobjc-arc -Wno-unused-parameter -I "$out" tests/p2p-sdk/socket-write-deadline.mm -framework Foundation -framework Network -o "$out/check"
"$out/check"
