#!/bin/sh
set -eu
here=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
root=$(CDPATH= cd -- "$here/../.." && pwd)
sdk="${AQ_NEARBY_SDK:-$root/.build/nearby-sdk-product}"
source="${1:-$sdk/connections/swift/NearbyCoreAdapter/Sources/GNCPayload+CppConversions.mm}"
out=$(mktemp -d "${TMPDIR:-/tmp}/aq-file-utf8.XXXXXX")
trap 'rm -rf "$out"' EXIT HUP INT TERM
python3 - "$source" "$out/file-conversion.inc" <<'PY'
from pathlib import Path
import sys
source = Path(sys.argv[1]).read_text().split('@implementation GNCFilePayload (CppConversions)', 1)[1]
method = source.split('@end', 1)[0].strip()
assert method.startswith('- (Payload)toCpp {')
Path(sys.argv[2]).write_text(method + '\n')
PY
xcrun clang++ -std=c++17 -fobjc-arc -Wall -Wextra -Werror -I "$out" \
  "$here/file-payload-utf8.mm" -framework Foundation -o "$out/check"
"$out/check"
