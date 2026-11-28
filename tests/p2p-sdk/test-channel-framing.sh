#!/bin/sh
set -eu
here=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
root=$(CDPATH= cd -- "$here/../.." && pwd)
sdk="${AQ_NEARBY_SDK:-$root/.build/nearby-sdk-product}"
source="${1:-$sdk/connections/implementation/base_endpoint_channel.cc}"
out=$(mktemp -d "${TMPDIR:-/tmp}/aq-channel-framing.XXXXXX")
trap 'rm -rf "$out"' EXIT HUP INT TERM
python3 - "$source" "$out/check.cc" "$sdk/connections/implementation/base_pcp_handler.cc" <<'PY'
from pathlib import Path
import sys
s = Path(sys.argv[1]).read_text().split('ExceptionOr<ByteArray> BaseEndpointChannel::Read() {', 1)[1]
condition = s.split('if (', 1)[1].split(') {', 1)[0]
assert 'kRefactorBleL2cap' in condition
pcp = Path(sys.argv[3]).read_text().split('ConnectionInfo BasePcpHandler::FillConnectionInfo(', 1)[1]
assert 'connection_info.supported_mediums = {Medium::BLE};\n  if (mediums_->GetWifiHotspot().IsClientAvailable())\n    connection_info.supported_mediums.push_back(Medium::WIFI_HOTSPOT);' in pcp, 'Only advertise Hotspot when the local helper is available'
Path(sys.argv[2]).write_text('''
#include <cassert>
#include <cstdio>
#include <initializer_list>
enum Medium { BLE, BLE_L2CAP, WIFI_LAN, WIFI_HOTSPOT, BLUETOOTH, AWDL };
namespace config_package_nearby::nearby_connections_feature { constexpr int kRefactorBleL2cap = 1; }
struct NearbyFlags {
  bool enabled = false;
  static NearbyFlags& GetInstance() { static NearbyFlags f; return f; }
  bool GetBoolFlag(int) const { return enabled; }
};
Medium current;
Medium GetMedium() { return current; }
bool usesBleFraming() { return ''' + condition + '''; }
int main() {
  for (bool enabled : {false, true}) {
    NearbyFlags::GetInstance().enabled = enabled;
    for (Medium medium : {BLE, BLE_L2CAP, WIFI_LAN, WIFI_HOTSPOT, BLUETOOTH, AWDL}) {
      current = medium;
      assert(usesBleFraming() == (enabled && (medium == BLE || medium == BLE_L2CAP)));
    }
  }
  puts("PASS production channel Read framing: BLE-only flag never consumes TCP bytes");
}
''')
PY
xcrun clang++ -std=c++17 -Wall -Wextra -Werror "$out/check.cc" -o "$out/check"
"$out/check"
