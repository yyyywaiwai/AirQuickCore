#include "connections/implementation/base_pcp_handler.h"
#include <atomic>
using ::nearby::ByteArray;
using ::nearby::Exception;
class CountingChannel final : public BaseEndpointChannel {
 public:
  std::atomic<int> writes{0};
  CountingChannel(nearby::InputStream* in, nearby::OutputStream* out)
      : BaseEndpointChannel("fixture", "fixture", in, out) {}
  Medium GetMedium() const override { return Medium::BLE; }
  Exception Write(absl::string_view) override { ++writes; return {Exception::kSuccess}; }
  void CloseImpl() override {}
};
class TestPcp final : public BasePcpHandler {
 public:
  TestPcp(EndpointManager* em, EndpointChannelManager* cm)
      : BasePcpHandler(nullptr, em, cm, nullptr, Pcp::kP2pCluster) {}
 protected:
  StartOperationResult StartAdvertisingImpl(ClientProxy*,const std::string&,const std::string&,const ByteArray&,const AdvertisingOptions&) override { return {{Status::kError},{},{}}; }
  Status StopAdvertisingImpl(ClientProxy*) override { return {Status::kError}; }
  StartOperationResult StartDiscoveryImpl(ClientProxy*,const std::string&,const DiscoveryOptions&) override { return {{Status::kError},{},{}}; }
  Status StopDiscoveryImpl(ClientProxy*) override { return {Status::kError}; }
  StartOperationResult StartListeningForIncomingConnectionsImpl(ClientProxy*,absl::string_view,absl::string_view,v3::ConnectionListeningOptions) override { return {{Status::kError},{},{}}; }
  void StopListeningForIncomingConnectionsImpl(ClientProxy*) override {}
  Status InjectEndpointImpl(ClientProxy*,const std::string&,const OutOfBandConnectionMetadata&) override { return {Status::kError}; }
  ConnectImplResult ConnectImpl(ClientProxy*,DiscoveredEndpoint*) override { return {}; }
  StartOperationResult UpdateAdvertisingOptionsImpl(ClientProxy*,absl::string_view,absl::string_view,absl::string_view,const AdvertisingOptions&) override { return {{Status::kError},{},{}}; }
  StartOperationResult UpdateDiscoveryOptionsImpl(ClientProxy*,absl::string_view,absl::string_view,absl::string_view,const DiscoveryOptions&) override { return {{Status::kError},{},{}}; }
  std::vector<Medium> GetConnectionMediumsByPriority() override { return {}; }
  Medium GetDefaultUpgradeMedium() override { return Medium::BLE; }
};
static void RunPcpRace() {
  auto *p = new decltype(nearby::CreatePipe())(nearby::CreatePipe());
  auto *client = new ClientProxy();
  auto *channels = new EndpointChannelManager();
  auto *endpoints = new EndpointManager(channels);
  auto *handler = new TestPcp(endpoints, channels);
  auto channel=std::make_shared<CountingChannel>(p->first.get(),p->second.get());
  channels->RegisterChannelForEndpoint(client,"peer",channel,22);
  ConnectionResponseInfo info; ConnectionOptions options; ConnectionListener listener;
  client->OnConnectionInitiated("peer",info,options,listener,"token",22);
  assert(handler->AQSeedPendingForTesting(client,"peer",22));
  std::vector<std::thread> threads;
  for (int i=0;i<32;i++) threads.emplace_back([&,i] {
    Status r = i%2 ? handler->AQAcceptConnection(client,"peer",11,PayloadListener{})
                   : handler->AQRejectConnection(client,"peer",11);
    assert(!r.Ok());
  });
  for (auto &t:threads) t.join();
  assert(channel->writes==0 && !client->HasLocalEndpointResponded("peer"));
  location::nearby::connections::OfflineFrame stale;
  stale.mutable_v1()->mutable_connection_response()->set_response(
      location::nearby::connections::ConnectionResponseFrame::ACCEPT);
  handler->AQOnIncomingFrame(stale, "peer", client, Medium::BLE, 11);
  assert(!client->HasRemoteEndpointResponded("peer"));
  nearby::CountDownLatch staleDisconnect(1);
  handler->AQOnEndpointDisconnect(client, "fixture", "peer", staleDisconnect,
      location::nearby::proto::connections::DisconnectionReason::IO_ERROR, 11);
  assert(staleDisconnect.Await(absl::Seconds(2)).result());
  assert(!client->HasLocalEndpointResponded("peer"));
  assert(handler->AQAcceptConnection(client,"peer",22,PayloadListener{}).Ok());
  assert(channel->writes==1 && client->HasLocalEndpointResponded("peer"));
  assert(!handler->AQRejectConnection(client,"peer",11).Ok());
  assert(channel->writes==1);
  puts("real BasePcpHandler stale accept/reject concurrency and exact-channel PASS");
  fflush(stdout);
  // This isolated fixture intentionally leaks null-medium handler; no radio manager is created.
  std::_Exit(0);
}
