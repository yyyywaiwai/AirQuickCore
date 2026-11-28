#include "internal/platform/implementation/apple/wifi.h"
#include <cassert>
#include <cstdio>
int main() {
  nearby::apple::WifiMedium wifi;
  assert(wifi.IsInterfaceValid());
  assert(wifi.GetCapability().supports_5_ghz && !wifi.GetCapability().supports_6_ghz);
  assert(wifi.GetInformation().ap_frequency == -1);
  assert(!wifi.GetInformation().is_connected && wifi.GetInformation().bssid.empty());
  puts("real Apple Wi-Fi capability: 5 GHz client; no invented AP frequency or 6 GHz support PASS");
}
