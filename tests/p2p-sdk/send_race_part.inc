#include <condition_variable>
#include <mutex>
#include <chrono>
#include "connections/implementation/payload_manager.h"
class BlockingChannel final : public BaseEndpointChannel {
 public:
  BlockingChannel(nearby::InputStream* in, nearby::OutputStream* out)
      : BaseEndpointChannel("fixture", "fixture", in, out) {}
  Medium GetMedium() const override { return Medium::BLE; }
  Exception Write(absl::string_view) override {
    std::unique_lock<std::mutex> lock(mu);
    ++writes;
    if (writes == 1) { entered = true; cv.notify_all(); cv.wait(lock,[this]{return released;}); }
    return {Exception::kSuccess};
  }
  void CloseImpl() override {}
  void WaitEntered() { std::unique_lock<std::mutex> lock(mu); assert(cv.wait_for(lock,std::chrono::seconds(5),[this]{return entered;})); }
  void Release() { std::lock_guard<std::mutex> lock(mu); released = true; cv.notify_all(); }
  std::mutex mu; std::condition_variable cv; bool entered=false,released=false; int writes=0;
};
static void RunSendRace() {
  auto *pipe = new decltype(nearby::CreatePipe())(nearby::CreatePipe());
  auto *client = new ClientProxy();
  auto *channels = new EndpointChannelManager();
  auto *endpoints = new EndpointManager(channels);
  auto *manager = new PayloadManager(*endpoints);
  auto channel=std::make_shared<BlockingChannel>(pipe->first.get(),pipe->second.get());
  channels->RegisterChannelForEndpoint(client,"peer",channel,22);
  ConnectionResponseInfo info; ConnectionOptions options; ConnectionListener connection;
  client->OnConnectionInitiated("peer",info,options,connection,"token",22);
  std::atomic<int> success{0}, canceled{0}, other{0};
  PayloadListener listener;
  listener.aq_progress_cb=[&](absl::string_view,const PayloadProgressInfo& p,uint64_t epoch) {
    assert(epoch==22 && (p.payload_id==42 || p.payload_id==43));
    if(p.status==PayloadProgressInfo::Status::kSuccess) ++success;
    else if(p.status==PayloadProgressInfo::Status::kCanceled) ++canceled;
    else ++other;
  };
  client->LocalEndpointAcceptedConnection("peer",std::move(listener));
  client->RemoteEndpointAcceptedConnection("peer");
  client->OnConnectionAccepted("peer");
  assert(!manager->AQSendPayload(client,"peer",11,Payload(41,nearby::ByteArray("x"))).Ok());
  assert(manager->AQSendPayload(client,"peer",22,Payload(42,nearby::ByteArray("x"))).Ok());
  channel->WaitEntered();
  assert(!manager->AQCancelOutgoingPayload(client,"peer",11,42).Ok());
  assert(manager->AQCancelOutgoingPayload(client,"peer",22,42).Ok());
  channel->Release();
  for (int i=0;i<500 && !canceled.load();i++) std::this_thread::sleep_for(std::chrono::milliseconds(10));
  assert(canceled==1 && success==0);
  assert(!manager->AQSendPayload(client,"peer",22,Payload(42,nearby::ByteArray("y"))).Ok());
  assert(!manager->AQCancelOutgoingPayload(client,"peer",11,42).Ok());
  assert(manager->AQSendPayload(client,"peer",22,Payload(43,nearby::ByteArray("z"))).Ok());
  for (int i=0;i<500 && !success.load();i++) std::this_thread::sleep_for(std::chrono::milliseconds(10));
  assert(success==1 && canceled==1);
  puts("real PayloadManager epoch send/cancel, blocked-write cancel, ID reuse PASS");
  fflush(stdout); std::_Exit(0);
}
static void RunReconnectRace() {
  auto *pipe1 = new decltype(nearby::CreatePipe())(nearby::CreatePipe());
  auto *pipe2 = new decltype(nearby::CreatePipe())(nearby::CreatePipe());
  auto *client = new ClientProxy();
  auto *channels = new EndpointChannelManager();
  auto *endpoints = new EndpointManager(channels);
  auto *manager = new PayloadManager(*endpoints);
  auto oldChannel=std::make_shared<BlockingChannel>(pipe1->first.get(),pipe1->second.get());
  channels->RegisterChannelForEndpoint(client,"peer",oldChannel,11);
  ConnectionResponseInfo info; ConnectionOptions options; ConnectionListener connection;
  auto connect=[&](uint64_t epoch) {
    client->OnConnectionInitiated("peer",info,options,connection,"token",epoch);
    PayloadListener listener;
    listener.aq_progress_cb=[](absl::string_view,const PayloadProgressInfo&,uint64_t) {};
    client->LocalEndpointAcceptedConnection("peer",std::move(listener));
    client->RemoteEndpointAcceptedConnection("peer"); client->OnConnectionAccepted("peer");
  };
  connect(11);
  assert(manager->AQSendPayload(client,"peer",11,Payload(84,nearby::ByteArray("x"))).Ok());
  oldChannel->WaitEntered();
  assert(channels->UnregisterChannelForEndpoint("peer",location::nearby::proto::connections::DisconnectionReason::LOCAL_DISCONNECTION,nearby::analytics::SafeDisconnectionResult::kSafeDisconnection));
  client->OnDisconnected("peer",false);
  auto newChannel=std::make_shared<CountingChannel>(pipe2->first.get(),pipe2->second.get());
  channels->RegisterChannelForEndpoint(client,"peer",newChannel,22); connect(22);
  assert(!manager->AQCancelOutgoingPayload(client,"peer",22,84).Ok());
  assert(!manager->AQCancelOutgoingPayload(client,"peer",11,84).Ok());
  oldChannel->Release();
  std::this_thread::sleep_for(std::chrono::milliseconds(250));
  assert(newChannel->writes==0 && channels->AQGetChannelForEndpoint("peer",22)==newChannel);
  puts("real blocked old send and cancel cannot touch reconnected channel PASS");
  fflush(stdout); std::_Exit(0);
}

class UpgradeWriteChannel final : public BaseEndpointChannel {
 public:
  std::function<Exception(absl::string_view)> write;
  UpgradeWriteChannel(nearby::InputStream* in, nearby::OutputStream* out)
      : BaseEndpointChannel("fixture", "fixture", in, out) {}
  Medium GetMedium() const override { return Medium::BLE; }
  Exception Write(absl::string_view bytes) override { return write(bytes); }
  void CloseImpl() override {}
};
static void RunUpgradeWriteRetry() {
  for (bool reconnect : {false, true}) for (bool control : {false, true}) {
    auto pipe1=nearby::CreatePipe(), pipe2=nearby::CreatePipe();
    ClientProxy client; EndpointChannelManager channels; EndpointManager endpoints(&channels);
    auto old=std::make_shared<UpgradeWriteChannel>(pipe1.first.get(),pipe1.second.get());
    auto next=std::make_shared<UpgradeWriteChannel>(pipe2.first.get(),pipe2.second.get());
    std::string original; int oldWrites=0, nextWrites=0; bool checking=true, replacing=false;
    next->write=[&](absl::string_view bytes) { if (checking) { ++nextWrites; assert(bytes==original); } return Exception{Exception::kSuccess}; };
    old->write=[&](absl::string_view bytes) {
      if (!checking || replacing) return Exception{Exception::kSuccess};
      ++oldWrites; original=std::string(bytes); replacing=true;
      if (reconnect) {
        channels.UnregisterChannelForEndpoint("peer",location::nearby::proto::connections::DisconnectionReason::LOCAL_DISCONNECTION,
            nearby::analytics::SafeDisconnectionResult::kSafeDisconnection);
        channels.RegisterChannelForEndpoint(&client,"peer",next,102);
      } else channels.ReplaceChannelForEndpoint(&client,"peer",next,true);
      replacing=false;
      return Exception{Exception::kIo};
    };
    channels.RegisterChannelForEndpoint(&client,"peer",old,101);
    location::nearby::connections::PayloadTransferFrame::PayloadHeader header;
    location::nearby::connections::PayloadTransferFrame::PayloadChunk chunk;
    location::nearby::connections::PayloadTransferFrame::ControlMessage message;
    bool sent=control?endpoints.AQSendControlMessage(header,message,"peer",101)
                     :endpoints.AQSendPayloadChunk(header,chunk,"peer",101);
    assert(sent != reconnect && oldWrites==1 && nextWrites==(reconnect?0:1));
    assert(!endpoints.AQWriteFrame("peer",100,"stale"));
    assert(nextWrites==(reconnect?0:1)); checking=false;
  }
  puts("real epoch-bound write retries identical data/control on one BWU replacement; reconnect and stale epoch reject PASS");
}

static void RunLargeFileBandwidthWait() {
  char path[]="/tmp/aq-bandwidth-wait.XXXXXX"; int fd=mkstemp(path); assert(fd>=0);
  assert(!ftruncate(fd,8*1024*1024)); close(fd);
  auto *pipe=new decltype(nearby::CreatePipe())(nearby::CreatePipe());
  auto *client=new ClientProxy(); auto *channels=new EndpointChannelManager();
  auto *endpoints=new EndpointManager(channels); auto *manager=new PayloadManager(*endpoints);
  auto channel=std::make_shared<CountingChannel>(pipe->first.get(),pipe->second.get());
  channels->RegisterChannelForEndpoint(client,"peer",channel,44);
  ConnectionResponseInfo info; ConnectionOptions options; ConnectionListener connection;
  options.allowed.wifi_hotspot=true;
  client->OnConnectionInitiated("peer",info,options,connection,"token",44);
  std::atomic<int> success{0}, canceled{0}; PayloadListener listener;
  listener.aq_progress_cb=[&](absl::string_view,const PayloadProgressInfo& p,uint64_t epoch) {
    assert(epoch==44);
    if(p.status==PayloadProgressInfo::Status::kSuccess) ++success;
    if(p.status==PayloadProgressInfo::Status::kCanceled) ++canceled;
  };
  client->LocalEndpointAcceptedConnection("peer",std::move(listener));
  client->RemoteEndpointAcceptedConnection("peer"); client->OnConnectionAccepted("peer");
  assert(client->AQOnBandwidthChanged("peer",Medium::BLE,44));
  assert(manager->AQSendPayload(client,"peer",44,Payload(701,nearby::InputFile(path))).Ok());
  std::this_thread::sleep_for(std::chrono::milliseconds(150)); assert(channel->writes==0);
  assert(manager->AQCancelOutgoingPayload(client,"peer",44,701).Ok());
  for(int i=0;i<200&&!canceled;i++) std::this_thread::sleep_for(std::chrono::milliseconds(10));
  assert(canceled==1); int cancelControlWrites=channel->writes;
  assert(manager->AQSendPayload(client,"peer",44,Payload(702,nearby::InputFile(path))).Ok());
  std::this_thread::sleep_for(std::chrono::milliseconds(150)); assert(channel->writes==cancelControlWrites);
  assert(client->AQOnBandwidthChanged("peer",Medium::WIFI_HOTSPOT,44));
  for(int i=0;i<500&&!success;i++) std::this_thread::sleep_for(std::chrono::milliseconds(10));
  assert(success==1 && channel->writes>cancelControlWrites); assert(!unlink(path));
  puts("real large-file scheduler waits for agreed Wi-Fi; cancellation stays responsive; next file resumes PASS");
  fflush(stdout); std::_Exit(0);
}
