#include "connections/implementation/base_endpoint_channel.h"
#include "connections/implementation/endpoint_channel_manager.h"
#include "connections/implementation/endpoint_manager.h"
#include "connections/implementation/client_proxy.h"
#include "internal/platform/pipe.h"
#include <cassert>
#include <thread>
#include <vector>
#include <cstdio>
using namespace nearby::connections;
using ::location::nearby::proto::connections::Medium;
class Channel final : public BaseEndpointChannel {
 public:
  Channel(nearby::InputStream* in, nearby::OutputStream* out, Medium medium = Medium::BLE)
      : BaseEndpointChannel("fixture", "fixture", in, out), medium_(medium) {}
  Medium GetMedium() const override { return medium_; }
  Medium medium_;
  void CloseImpl() override {}
};
#include "file_close_race_part.inc"
#include "bwu_epoch_part.inc"
#include "pcp_race_part.inc"
#include "send_race_part.inc"
#include "retired_channel_part.inc"
#include "wifi_band_part.inc"
int main(int argc, char **argv) {
  if (argc > 1 && std::string(argv[1]) == "wifi-band") { RunWifiBandAdvertisement(); return 0; }
  if (argc > 1 && std::string(argv[1]) == "retired-channel") { nearby::connections::AQEndpointLoopFixture::Run(); return 0; }
  if (argc > 1 && std::string(argv[1]) == "upgrade-write") { RunUpgradeWriteRetry(); return 0; }
  if (argc > 1 && std::string(argv[1]) == "bandwidth-wait") RunLargeFileBandwidthWait();
  if (argc > 1 && std::string(argv[1]) == "file") { RunFileCloseRace(); return 0; }
  if (argc > 1 && std::string(argv[1]) == "bwu") RunBwuEpoch();
  if (argc > 1 && std::string(argv[1]) == "pcp") RunPcpRace();
  if (argc > 1 && std::string(argv[1]) == "send") RunSendRace();
  if (argc > 1 && std::string(argv[1]) == "reconnect") RunReconnectRace();
  auto pipe1=nearby::CreatePipe(), pipe2=nearby::CreatePipe();
  ClientProxy client; EndpointChannelManager channels; EndpointManager endpoints(&channels);
  ConnectionResponseInfo info; ConnectionOptions options; ConnectionListener listener;
  options.keep_alive_interval_millis = 60000; options.keep_alive_timeout_millis = 120000;
  auto first=std::make_shared<Channel>(pipe1.first.get(),pipe1.second.get());
  uint64_t oldEpoch=0;
  endpoints.RegisterEndpoint(&client,"peer",info,options,first,listener,"one",&oldEpoch);
  assert(oldEpoch != 0 && channels.AQGetChannelForEndpoint("peer",oldEpoch)==first);
  assert(!endpoints.AQUnregisterEndpoint(&client,"peer",oldEpoch+1));
  assert(endpoints.AQUnregisterEndpoint(&client,"peer",oldEpoch));
  auto second=std::make_shared<Channel>(pipe2.first.get(),pipe2.second.get());
  uint64_t newEpoch=0;
  endpoints.RegisterEndpoint(&client,"peer",info,options,second,listener,"two",&newEpoch);
  assert(newEpoch>oldEpoch && channels.AQGetChannelForEndpoint("peer",newEpoch)==second);
  std::vector<std::thread> threads;
  for (int i=0;i<64;i++) threads.emplace_back([&] { assert(!endpoints.AQUnregisterEndpoint(&client,"peer",oldEpoch)); });
  for (auto& t:threads) t.join();
  assert(channels.AQGetChannelForEndpoint("peer",newEpoch)==second);
  assert(endpoints.AQUnregisterEndpoint(&client,"peer",newEpoch));
  assert(!endpoints.AQUnregisterEndpoint(&client,"peer",newEpoch));
  std::puts("real EndpointManager stale concurrent disconnect/reconnect PASS");
}
