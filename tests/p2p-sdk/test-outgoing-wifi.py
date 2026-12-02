#!/usr/bin/env python3
"""Run the product SDK's file-send wait block with a fake link and clock."""
import os
from pathlib import Path
import subprocess
import sys
import tempfile

root = Path(__file__).resolve().parents[2]
sdk = Path(sys.argv[1]) if len(sys.argv) > 1 else root / '.build/nearby-sdk-product'
source = (sdk / 'connections/implementation/payload_manager.cc').read_text()
send_loop = source.split('int PayloadManager::SendPayloadLoop(', 1)[1]
before_first_chunk = send_loop.split('  if (next_chunk_offset == 0 && resume_offset > 0)', 1)[0]
block = before_first_chunk.split('#if defined(AQ_INGRESS_GATE_EXPERIMENT)', 1)[1].split('#endif', 1)[0]

with tempfile.TemporaryDirectory() as tmp:
    test = Path(tmp) / 'wait.cc'
    test.write_text(r'''
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <string>
#include <vector>

enum class Medium { BLE, BLE_L2CAP, WIFI_LAN, WIFI_HOTSPOT };
struct PayloadTransferFrame {
  struct PayloadHeader { enum Type { FILE, BYTES }; };
};
using Header = PayloadTransferFrame::PayloadHeader;
struct File {
  int64_t size;
  Header::Type type = Header::FILE;
  int64_t GetTotalSize() const { return size; }
  Header::Type GetType() const { return type; }
};
struct Pending {
  uint64_t epoch = 7;
  bool canceled = false;
  uint64_t AQEpoch() const { return epoch; }
  bool IsLocallyCanceled() const { return canceled; }
} pending_payload;
struct Client {
  Medium medium;
  bool wifi_hotspot = true;
  uint64_t epoch = 7;
  Medium GetConnectedMedium(const std::string&) const { return medium; }
  Client GetUpgradeMediums(const std::string&) const { return *this; }
  uint64_t AQConnectionEpoch(const std::string&) const { return epoch; }
} connection;
struct Shutdown {
  bool stopped = false;
  bool load() const { return stopped; }
} shutdown_;
enum class Event { None, Upgrade, Cancel, Reconnect, Shutdown };
Event event;
int now, event_at, errors;
struct SystemClock {
  static int ElapsedRealtime() { return now; }
  static void Sleep(int ms) {
    now += ms;
    if (now != event_at) return;
    switch (event) {
      case Event::None: break;
      case Event::Upgrade: connection.medium = Medium::WIFI_HOTSPOT; break;
      case Event::Cancel: pending_payload.canceled = true; break;
      case Event::Reconnect: ++connection.epoch; break;
      case Event::Shutdown: shutdown_.stopped = true; break;
    }
  }
};
namespace absl {
  using Time = int;
  int Seconds(int s) { return s * 1000; }
  int Milliseconds(int ms) { return ms; }
}
enum class OperationResultCode { CONNECTIVITY_GENERIC_WRITING_CHANNEL_IO_ERROR };
enum class PayloadStatus { LOCAL_ERROR };
void HandleFinishedOutgoingPayload(Client*, const std::vector<std::string>&, int, int,
                                   OperationResultCode, PayloadStatus) { ++errors; }

void check(const char* name, File file, Client link, int expected_wait,
           Event change = Event::None, bool timeout = false,
           int next_chunk_offset = 0, uint64_t payload_epoch = 7,
           std::vector<std::string> available_endpoint_ids = {"peer"}) {
  File* outgoing_payload = &file;
  Client* client = &connection;
  connection = link;
  pending_payload = {payload_epoch, false};
  shutdown_.stopped = false;
  now = errors = 0;
  event = change;
  event_at = expected_wait;
  const int payload_header = 0;
  const int result = [&] {
''' + block + r'''
    return 0;
  }();
  if (now != expected_wait || errors != timeout || result != -static_cast<int>(timeout)) {
    std::fprintf(stderr, "%s: wait=%d ms, errors=%d, result=%d (expected %d ms)\n",
                 name, now, errors, result, expected_wait);
    std::exit(1);
  }
}
int main() {
  const Client ble{Medium::BLE};
  check("small file on L2CAP", {2 * 1024 * 1024}, {Medium::BLE_L2CAP}, 12500, Event::Upgrade);
  check("one-byte file on BLE", {1}, ble, 100, Event::Upgrade);
  check("eight MiB file", {8 * 1024 * 1024}, ble, 100, Event::Upgrade);
  check("timeout", {1}, ble, 60000, Event::None, true);
  check("cancel", {1}, ble, 150, Event::Cancel);
  check("reconnect", {1}, ble, 150, Event::Reconnect);
  check("shutdown", {1}, ble, 150, Event::Shutdown);
  check("no eligible hotspot", {1}, {Medium::BLE, false}, 0);
  check("LAN", {1}, {Medium::WIFI_LAN}, 0);
  check("hotspot", {1}, {Medium::WIFI_HOTSPOT}, 0);
  check("empty file", {0}, ble, 0);
  check("BYTES negotiation or text", {1, Header::BYTES}, ble, 0);
  check("later chunk", {2}, ble, 0, Event::None, false, 1);
  check("unscoped payload", {1}, ble, 0, Event::None, false, 0, 0);
  check("stale payload", {1}, ble, 0, Event::None, false, 0, 6);
  check("multiple endpoints", {1}, ble, 0, Event::None, false, 0, 7, {"a", "b"});
}
''')
    binary = Path(tmp) / 'wait'
    subprocess.run([os.environ.get('CXX', 'c++'), '-std=c++17', '-Wall', '-Wextra',
                    '-Werror', str(test), '-o', str(binary)], check=True)
    subprocess.run([str(binary)], check=True)
print('Outgoing file Wi-Fi wait: 16 cases passed')
