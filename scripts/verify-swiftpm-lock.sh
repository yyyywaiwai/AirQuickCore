#!/bin/bash
# Validate both SwiftPM's resolution and the checked-out source before compiling.
set -euo pipefail
[[ $# == 1 && -d "$1" ]] || { echo 'Usage: verify-swiftpm-lock.sh SOURCE_PACKAGES_DIR' >&2; exit 2; }
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
python3 - "$ROOT/vendor/google-nearby/Package.resolved" "$1" <<'PY'
import json, pathlib, subprocess, sys
lock = pathlib.Path(sys.argv[1])
root = pathlib.Path(sys.argv[2])
pins = {p['identity']: p for p in json.loads(lock.read_text())['pins']}
dependencies = json.loads((root / 'workspace-state.json').read_text())['object']['dependencies']
actual = {d['packageRef']['identity']: d for d in dependencies}
if set(actual) != set(pins):
    raise SystemExit(f'Unexpected dependency identities: expected {sorted(pins)}, got {sorted(actual)}')
for identity, pin in pins.items():
    item = actual.get(identity)
    if not item:
        raise SystemExit(f'Missing pinned dependency: {identity}')
    if item['packageRef']['location'] != pin['location']:
        raise SystemExit(f'Dependency source mismatch: {identity}')
    recorded = item['state']['checkoutState']['revision']
    expected = pin['state']['revision']
    checkout = root / 'checkouts' / item['subpath']
    head = subprocess.check_output(['git', '-C', str(checkout), 'rev-parse', 'HEAD'], text=True).strip()
    dirty = subprocess.check_output(['git', '-C', str(checkout), 'status', '--porcelain', '--untracked-files=all'], text=True).strip()
    if recorded != expected or head != expected or dirty:
        raise SystemExit(f'Dependency revision mismatch or tracked changes: {identity}')
    print(f'{identity}: {head}')
PY
