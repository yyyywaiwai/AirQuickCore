#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p .build/tests
./scripts/prepare-nearby-sdk.sh --auto
[[ -d .build/core/SourcePackages/checkouts/swift-protobuf ]] || ./scripts/resolve-packages.sh .build/core/SourcePackages
swiftc Sources/AirQuickCore/EndpointInfo.swift tests/core/EndpointInfoTests.swift -o .build/tests/endpoint
.build/tests/endpoint
./tests/core/test-device-name.sh
swiftc Sources/AirQuickCore/AQPayloadBuffer.swift tests/core/PayloadBufferTests.swift -o .build/tests/payload
.build/tests/payload
./tests/core/test-transfer-io.sh
./tests/core/test-nw-loopback.sh
./tests/core/test-outgoing-shapes.sh
./tests/core/test-outgoing-text-wire.sh
./tests/core/test-p2p-bridge.sh
./tests/core/test-p2p-session.sh
./tests/core/test-p2p-adapter.sh
./tests/p2p-sdk/test-l2cap-disconnection.sh
python3 ./tests/p2p-sdk/test-discovery-recovery.py
python3 ./tests/p2p-sdk/test-outgoing-wifi.py
./tests/p2p-sdk/test-file-payload-utf8.sh
./tests/p2p-sdk/test-publication-lease.sh
./tests/p2p-sdk/test-channel-framing.sh
./tests/p2p-sdk/test-wifi-stream-memory.sh
./tests/p2p-sdk/test-socket-write-deadline.sh
if [[ ${AIRQUICK_HOST_ONLY:-0} == 1 ]]; then
  echo "HOST SUITE PASSED (Simulator skipped by AIRQUICK_HOST_ONLY=1)"
  exit 0
fi
if [[ -z ${SIMULATOR_DESTINATION:-} ]]; then
  simulator_id=$(xcrun simctl list devices available -j | python3 -c 'import json,sys
r = json.load(sys.stdin)["devices"]
ids = [d["udid"] for k, devices in r.items() if "SimRuntime.iOS-17-" in k for d in devices if d.get("isAvailable")]
if not ids: sys.exit("No iOS 17 simulator; set SIMULATOR_DESTINATION")
print(ids[0])')
  SIMULATOR_DESTINATION="platform=iOS Simulator,id=$simulator_id"
fi
simulator_packages="${AQ_SIM_SOURCE_PACKAGES_DIR:-$PWD/.build/test-simulator-packages}"
./scripts/resolve-packages.sh "$simulator_packages"
xcodebuild -project AirQuickCore.xcodeproj -scheme AirQuickCore -configuration Debug -sdk iphonesimulator \
  -destination "$SIMULATOR_DESTINATION" -destination-timeout 30 \
  -derivedDataPath "$PWD/.build/test-simulator" \
  -clonedSourcePackagesDirPath "$simulator_packages" -disableAutomaticPackageResolution CODE_SIGNING_ALLOWED=NO \
  'OTHER_CFLAGS=$(inherited) -DAQ_INGRESS_GATE_EXPERIMENT=1 -DAQ_P2P_GRAPH_READY=1' \
  'OTHER_CPLUSPLUSFLAGS=$(inherited) -DAQ_INGRESS_GATE_EXPERIMENT=1 -DAQ_P2P_GRAPH_READY=1' \
  'OTHER_SWIFT_FLAGS=$(inherited) -Xcc -DAQ_INGRESS_GATE_EXPERIMENT=1 -Xcc -DAQ_P2P_GRAPH_READY=1' test
./scripts/prepare-nearby-sdk.sh --offline
cmp vendor/google-nearby/Package.resolved AirQuickCore.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved
./scripts/verify-swiftpm-lock.sh "$simulator_packages"
