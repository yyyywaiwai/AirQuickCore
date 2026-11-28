#!/bin/bash
set -eu -o pipefail
cd "$(dirname "$0")/../.."
root=$PWD
G="${AQ_NEARBY_SDK:-$root/.build/nearby-sdk-product}"
A="${AQ_ABSEIL_SOURCES:-$root/.build/nearby-p2p-prototype/sdk-build/checkouts/abseil-cpp-SwiftPM}"
P="${AQ_NEARBY_COMMON_OBJECTS:-$root/.build/nearby-p2p-prototype/sdk-build/out/Intermediates.noindex/NearbyConnections.build/Debug/NearbyCommon-t.build/Objects-normal/arm64}"
B="${AQ_NEARBY_PRODUCTS:-$root/.build/nearby-p2p-prototype/sdk-build/out/Products/Debug}"
D=$(mktemp -d "${TMPDIR:-/tmp}/aq-receive.XXXXXX")
trap 'rm -rf "$D"' EXIT HUP INT TERM
mkdir -p "$D/multiobj"
flags=(-fno-exceptions -std=c++20 -DAQ_INGRESS_GATE_EXPERIMENT -DAQ_INGRESS_GATE_TEST_HOOKS -Wno-defaulted-function-deleted -I "$G" -I "$G/compiled_proto" -I "$G/third_party/protobuf/src" -I "$G/third_party/protobuf/third_party/utf8_range" -I "$G/third_party/json/json/include" -I "$G/third_party/ukey2/compiled_proto/src/main/proto" -I "$G/third_party/ukey2/ukey2/src/main/cpp/include" -I "$G/third_party/ukey2/ukey2" -I "$A")
units=(payload_manager internal_payload_factory client_proxy endpoint_manager endpoint_channel_manager aq_ingress_policy aq_ingress_file_adapters base_pcp_handler core offline_service_controller pcp_manager service_controller_router)
for unit in "${units[@]}"; do
 echo "COMPILE $unit"
 src="$G/connections/implementation/$unit.cc"; [ "$unit" != core ] || src="$G/connections/core.cc"
 xcrun clang++ "${flags[@]}" -c "$src" -o "$D/multiobj/$unit.o"
done
xcrun clang++ "${flags[@]}" -c "$G/internal/platform/file.cc" -o "$D/multiobj/aq_file.o"
xcrun clang++ "${flags[@]}" -c "$root/tests/p2p-sdk/receive_fixture.cc" -o "$D/multiobj/fixture.o"
files=()
file_replacements=0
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
 [ "$skip" != 1 ] || continue
 files+=("$f")
done
[ "$file_replacements" = 1 ] || { echo "Expected one internal/platform/file.cc object, found $file_replacements in $P" >&2; exit 1; }
xcrun clang++ -Wl,-dead_strip "$D"/multiobj/*.o "${files[@]}" "$B/abseil.o" "$B/protobuf.o" "$B/protobuf-utf8.o" "$B/ukey2.o" "$B/openssl_grpc.o" "$B/smhasher.o" \
 -framework Foundation -framework CoreBluetooth -framework Network -framework NetworkExtension -framework CoreLocation -framework Security -framework SystemConfiguration -framework CoreWLAN -framework CoreServices -framework IOKit -framework AppKit -framework CFNetwork -framework CoreFoundation -framework UserNotifications -o "$D/multi-sdk-test"
for mode in publication publicationbytes publicationbyteslate publicationcancel publicationshutdown publicationpartial success wrong wrongid offset cancel remotecancel shutdown collision owner duplicate typechange symlink existing closeerror stream byteslarge bytesnormal multi multicancel tamper oldepoch idzero acceptedbytes channel quota pendingquota callbackquota identity; do
  if ! "$D/multi-sdk-test" "$mode" > "$D/multi-$mode.log" 2>&1; then
    echo "FAIL: $mode"; tail -30 "$D/multi-$mode.log"; exit 1
  fi
  echo "PASS: $mode"
done
# closeerror closes the known first O_EXCL sink FD in this isolated process.
