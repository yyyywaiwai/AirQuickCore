#!/bin/bash
set -eu -o pipefail
cd "$(dirname "$0")/../.."
root=$PWD
G="${AQ_NEARBY_SDK:-$root/.build/nearby-p2p-prototype/nearby}"
A="${AQ_ABSEIL_SOURCES:-$root/.build/nearby-p2p-prototype/sdk-build/checkouts/abseil-cpp-SwiftPM}"
P="${AQ_NEARBY_COMMON_OBJECTS:-$root/.build/nearby-p2p-prototype/sdk-build/out/Intermediates.noindex/NearbyConnections.build/Debug/NearbyCommon-t.build/Objects-normal/arm64}"
B="${AQ_NEARBY_PRODUCTS:-$root/.build/nearby-p2p-prototype/sdk-build/out/Products/Debug}"
D=$(mktemp -d "${TMPDIR:-/tmp}/aq-control.XXXXXX")
trap 'rm -rf "$D"' EXIT HUP INT TERM
flags=(-fno-exceptions -std=c++20 -DAQ_INGRESS_GATE_EXPERIMENT -DAQ_CONTROL_TEST_HOOKS -Wno-defaulted-function-deleted -Wno-nullability-completeness -Wno-deprecated-declarations -I "$G" -I "$G/compiled_proto" -I "$G/third_party/protobuf/src" -I "$G/third_party/protobuf/third_party/utf8_range" -I "$G/third_party/json/json/include" -I "$G/third_party/ukey2/compiled_proto/src/main/proto" -I "$G/third_party/ukey2/ukey2/src/main/cpp/include" -I "$G/third_party/ukey2/ukey2" -I "$A")
units=(bwu_manager payload_manager internal_payload_factory client_proxy endpoint_manager endpoint_channel_manager aq_ingress_policy aq_ingress_file_adapters base_pcp_handler core offline_service_controller pcp_manager service_controller_router p2p_cluster_pcp_handler p2p_star_pcp_handler p2p_point_to_point_pcp_handler offline_frames)
for unit in "${units[@]}"; do
 echo "COMPILE $unit"
 src="$G/connections/implementation/$unit.cc"; [ "$unit" != core ] || src="$G/connections/core.cc"
 xcrun clang++ "${flags[@]}" -c "$src" -o "$D/$unit.o"
done
xcrun clang++ "${flags[@]}" -c "$G/internal/platform/file.cc" -o "$D/aq_file.o"
xcrun clang++ "${flags[@]}" -c "$G/internal/platform/implementation/shared/file.cc" -o "$D/aq_shared_file.o"
xcrun clang++ "${flags[@]}" -c "$root/tests/p2p-sdk/control_race.cc" -o "$D/fixture.o"
files=()
file_replacements=0
shared_file_replacements=0
for f in "$P"/*.o; do
 [ -f "$f" ] || { echo "No NearbyCommon objects in $P" >&2; exit 1; }
 name="${f##*/}"; skip=0
 for unit in "${units[@]}"; do [ "$name" != "$unit.o" ] || skip=1; done
 if [[ "$name" == file.o || "$name" == file-*.o ]]; then
   if xcrun nm -gU "$f" | grep -F '__ZN6nearby10OutputFile5CloseEv' >/dev/null; then
     skip=1
     file_replacements=$((file_replacements + 1))
   fi
 fi
 if [[ "$name" == file.o || "$name" == file-*.o ]]; then
   if xcrun nm -gU "$f" | grep -F 'IOFile15CreateInputFile' >/dev/null; then
     skip=1
     shared_file_replacements=$((shared_file_replacements + 1))
   fi
 fi
 [ "$skip" != 1 ] || continue
 files+=("$f")
done
[ "$file_replacements" = 1 ] || { echo "Expected one internal/platform/file.cc object, found $file_replacements in $P" >&2; exit 1; }
[ "$shared_file_replacements" = 1 ] || { echo "Expected one shared file.cc object" >&2; exit 1; }
xcrun clang++ -Wl,-dead_strip "$D"/*.o "${files[@]}" "$B/abseil.o" "$B/protobuf.o" "$B/protobuf-utf8.o" "$B/ukey2.o" "$B/openssl_grpc.o" "$B/smhasher.o" \
 -framework Foundation -framework CoreBluetooth -framework Network -framework NetworkExtension -framework CoreLocation -framework Security -framework SystemConfiguration -framework CoreWLAN -framework CoreServices -framework IOKit -framework AppKit -framework CFNetwork -framework CoreFoundation -framework UserNotifications -o "$D/control-test"
"$D/control-test"
"$D/control-test" pcp
"$D/control-test" send
"$D/control-test" reconnect
"$D/control-test" bwu

"$D/control-test" file

"$D/control-test" upgrade-write

"$D/control-test" bandwidth-wait
"$D/control-test" retired-channel
"$D/control-test" wifi-band
xcrun clang++ -std=c++17 -fobjc-arc -I "$G" -I "$A" "$root/tests/p2p-sdk/wifi-capability.mm" \
  -framework Foundation -framework Network -o "$D/wifi-capability"
"$D/wifi-capability"
