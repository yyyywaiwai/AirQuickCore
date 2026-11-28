#!/usr/bin/env python3
"""Fail closed if the clean SDK graph or Swift importer missed required flags."""
import pathlib
import sys

if len(sys.argv) != 3:
    raise SystemExit('Usage: audit-p2p-build-flags.py DERIVED_DATA BUILD_LOG')
base, log_path = map(pathlib.Path, sys.argv[1:])
responses = list((base / 'Build' / 'Intermediates.noindex').rglob('*common-args.resp'))
if not responses:
    raise SystemExit('No C/C++/ObjC++ compiler response files found')
required = ('-DAQ_INGRESS_GATE_EXPERIMENT=1', '-DAQ_P2P_GRAPH_READY=1')
for path in responses:
    args = path.read_text()
    if any(flag not in args for flag in required) or any(x in args for x in ('AQ_INGRESS_GATE_TEST_HOOKS', 'AQ_CONTROL_TEST_HOOKS')):
        raise SystemExit(f'P2P SDK flag mismatch: {path}')
lines = [line.replace('\\=', '=') for line in log_path.read_text(errors='replace').splitlines() if 'swiftc ' in line]
for module in ('AirQuickCore', 'NearbyConnections'):
    commands = [line for line in lines if f'-module-name {module} ' in line]
    if not commands or not all('-Xcc -DAQ_INGRESS_GATE_EXPERIMENT=1' in line and '-Xcc -DAQ_P2P_GRAPH_READY=1' in line for line in commands):
        raise SystemExit(f'P2P Swift importer flags missing: {module}')
    if module == 'AirQuickCore' and not all(all(flag in line for flag in (
        'AIRQUICK_P2P_TRANSPORT', 'AIRQUICK_P2P_SDK_GATE', 'AIRQUICK_P2P_PUBLISH_ACK', 'AIRQUICK_P2P_EPOCH_OPERATIONS'
    )) for line in commands):
        raise SystemExit('P2P Swift capability flags missing: AirQuickCore')
print(f'P2P graph flags verified: {len(responses)} C/C++/ObjC++ response files; both Swift importers')
