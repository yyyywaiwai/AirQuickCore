#include "connections/implementation/payload_manager.h"
#include "connections/implementation/base_endpoint_channel.h"
#include "internal/platform/pipe.h"
#include "connections/implementation/endpoint_channel_manager.h"
#include "connections/implementation/endpoint_manager.h"
#include "connections/implementation/client_proxy.h"
#include "connections/implementation/aq_ingress_policy.h"
#include <atomic>
#include <array>
#include <vector>
#include <cassert>
#include <chrono>
#include <fcntl.h>
#include <string>
#include <thread>
#include <sys/stat.h>
#include <unistd.h>

extern "C" void *objc_autoreleasePoolPush(void);
extern "C" void objc_autoreleasePoolPop(void *);
namespace nearby::connections {
struct AQIngressTestAccess {
  using Pending = PayloadManager::IncomingPendingPayload;
  static std::shared_ptr<Pending> get(PayloadManager& p, int64_t id) { return p.GetIncomingPayload(id); }
  static bool stop(PayloadManager& p, int64_t id, const std::shared_ptr<Pending>& value) { return p.incoming_pending_payloads_.AQStopIfMatches(id,value); }
  static void queueOldSuccess(PayloadManager& p, ClientProxy& c, const std::string& endpoint,
      const location::nearby::connections::PayloadTransferFrame::PayloadHeader& header,
      const std::shared_ptr<Pending>& value) { p.HandleSuccessfulIncomingChunk(&c,endpoint,header,1,header.total_size(),0,value); }
  static void queueOldError(PayloadManager& p, ClientProxy& c, const std::string& endpoint,
      const location::nearby::connections::PayloadTransferFrame::PayloadHeader& header,
      const std::shared_ptr<Pending>& value) { p.HandleIncomingPayloadError(&c,endpoint,header,0,
        location::nearby::proto::connections::PayloadStatus::LOCAL_ERROR,
        location::nearby::proto::connections::OperationResultCode::IO_FILE_WRITING_ERROR,value); }
};
}
using namespace nearby::connections;
using ::location::nearby::connections::OfflineFrame;
using ::location::nearby::connections::PayloadTransferFrame;
using ::location::nearby::proto::connections::Medium;
static bool exists(int d, const char* n) { struct stat s{}; return fstatat(d,n,&s,AT_SYMLINK_NOFOLLOW)==0; }
static OfflineFrame frame(int64_t id, int64_t size, int64_t offset, std::string body, bool last, PayloadTransferFrame::PayloadHeader::PayloadType type = PayloadTransferFrame::PayloadHeader::FILE) {
  OfflineFrame out; auto *f=out.mutable_v1()->mutable_payload_transfer();
  f->set_packet_type(PayloadTransferFrame::DATA);
  auto *h=f->mutable_payload_header(); h->set_id(id); h->set_type(type); h->set_total_size(size); h->set_file_name("untrusted_remote_name");
  auto *c=f->mutable_payload_chunk(); c->set_offset(offset); c->set_flags(last?1:0); c->set_body(body);
  return out;
}
class FixtureChannel final : public BaseEndpointChannel {
 public:
  FixtureChannel(nearby::InputStream* in, nearby::OutputStream* out)
      : BaseEndpointChannel("fixture", "fixture", in, out) {}
  Medium GetMedium() const override { return Medium::BLE; }
  void CloseImpl() override {}
};
int main(int argc,char**argv) {
  std::string mode=argc>1?argv[1]:"success";
  if (mode=="channel") {
    auto pipe1=nearby::CreatePipe(), pipe2=nearby::CreatePipe(), pipe3=nearby::CreatePipe();
    ClientProxy client;
    EndpointChannelManager channels;
    auto a=std::make_shared<FixtureChannel>(pipe1.first.get(),pipe1.second.get());
    auto b=std::make_shared<FixtureChannel>(pipe2.first.get(),pipe2.second.get());
    auto c=std::make_shared<FixtureChannel>(pipe3.first.get(),pipe3.second.get());
    channels.RegisterChannelForEndpoint(&client,"peer",a,5);
    assert(channels.AQGetChannelForEndpoint("peer",5)==a);
    assert(!channels.AQGetChannelForEndpoint("peer",0) && !channels.AQGetChannelForEndpoint("peer",6));
    channels.ReplaceChannelForEndpoint(&client,"peer",b,false);
    assert(channels.AQGetChannelForEndpoint("peer",5)==b && !channels.AQGetChannelForEndpoint("peer",6));
    assert(channels.UnregisterChannelForEndpoint("peer",location::nearby::proto::connections::DisconnectionReason::LOCAL_DISCONNECTION,nearby::analytics::SafeDisconnectionResult::kSafeDisconnection));
    channels.RegisterChannelForEndpoint(&client,"peer",c,6);
    assert(!channels.AQGetChannelForEndpoint("peer",5) && channels.AQGetChannelForEndpoint("peer",6)==c);
    return 0;
  }
  if (mode=="quota") {
    ClientProxy a, b;
    auto connect=[](ClientProxy& client, const char* peer, uint64_t epoch) {
      ConnectionResponseInfo info; ConnectionOptions options; ConnectionListener listener;
      client.OnConnectionInitiated(peer,info,options,listener,"fixture-token",epoch);
      PayloadListener payload; client.LocalEndpointAcceptedConnection(peer,std::move(payload));
      client.RemoteEndpointAcceptedConnection(peer); client.OnConnectionAccepted(peer);
    };
    connect(a,"a",1); connect(b,"b",2);
    for(int i=1;i<=8;i++) {
      auto& c=i%2?a:b; const char* peer=i%2?"a":"b"; uint64_t epoch=i%2?1:2;
      assert(c.AQBytesBegin(peer,epoch,i,1024*1024));
    }
    assert(!a.AQBytesBegin("a",1,9,1));
    auto held=a.AQBytesRetain("a",1,1); assert(held);
    a.AQBytesFinish("a",1,1);
    assert(!a.AQBytesBegin("a",1,9,1));
    held.reset(); assert(a.AQBytesBegin("a",1,9,1));
    a.AQBytesFinish("a",1,9);
    for(int i=2;i<=8;i++) { auto& c=i%2?a:b; c.AQBytesFinish(i%2?"a":"b",i%2?1:2,i); }
    for(int i=1;i<=16;i++) { auto& c=i%2?a:b; assert(c.AQBytesBegin(i%2?"a":"b",i%2?1:2,100+i,1)); }
    assert(!a.AQBytesBegin("a",1,200,1));
    for(int i=1;i<=16;i++) { auto& c=i%2?a:b; c.AQBytesFinish(i%2?"a":"b",i%2?1:2,100+i); }
    assert(a.AQBytesBegin("a",1,201,1)); a.AQBytesFinish("a",1,201);
    assert(!a.AQBytesBegin("a",1,201,1));
    assert(a.AQFileBegin("a",1,202)); assert(!a.AQFileBegin("a",1,202));
    assert(!a.AQBytesBegin("a",1,202,1));
    assert(a.AQBytesBegin("a",1,203,1)); a.AQBytesFinish("a",1,203); assert(!a.AQFileBegin("a",1,203));
    std::atomic<bool> go{false}; std::atomic<int> acquired{0};
    std::array<bool,12> accepted{}; std::vector<std::thread> threads;
    for(int i=0;i<12;i++) threads.emplace_back([&,i] {
      while(!go.load()) std::this_thread::yield();
      auto& c=i%2?a:b; bool ok=c.AQBytesBegin(i%2?"a":"b",i%2?1:2,300+i,1024*1024);
      accepted[i]=ok; if(ok) acquired.fetch_add(1);
    });
    go=true; for(auto& t:threads)t.join(); assert(acquired==8);
    for(int i=0;i<12;i++) if(accepted[i]) { auto& c=i%2?a:b; c.AQBytesFinish(i%2?"a":"b",i%2?1:2,300+i); }
    assert(a.AQBytesBegin("a",1,400,1)); a.AQBytesFinish("a",1,400);
    return 0;
  }
  if (mode=="identity") {
    void* pool=objc_autoreleasePoolPush();
    ClientProxy client; EndpointChannelManager channels; EndpointManager endpoints(&channels); PayloadManager pm(endpoints);
    std::atomic<int> newSuccess{0};
    auto connect=[&](const char* peer, uint64_t epoch) {
      ConnectionResponseInfo info; ConnectionOptions options; ConnectionListener listener;
      client.OnConnectionInitiated(peer,info,options,listener,"fixture-token",epoch);
      PayloadListener payload;
      payload.aq_payload_cb=[](absl::string_view, Payload, uint64_t,std::shared_ptr<AQBytesReservation>) {};
      payload.aq_progress_cb=[&](absl::string_view endpoint,const PayloadProgressInfo& info,uint64_t e) {
        if(endpoint=="new" && e==2 && info.status==PayloadProgressInfo::Status::kSuccess) ++newSuccess;
      };
      client.LocalEndpointAcceptedConnection(peer,std::move(payload)); client.RemoteEndpointAcceptedConnection(peer); client.OnConnectionAccepted(peer);
    };
    connect("old",1); connect("new",2);
    auto first=frame(7,1,0,"x",false,PayloadTransferFrame::PayloadHeader::BYTES);
    pm.AQOnIncomingFrame(first,"old",&client,Medium::BLE,1);
    auto old=AQIngressTestAccess::get(pm,7); assert(old && AQIngressTestAccess::stop(pm,7,old));
    client.AQBytesFinish("old",1,7);
    auto next=frame(7,1,0,"y",false,PayloadTransferFrame::PayloadHeader::BYTES);
    pm.AQOnIncomingFrame(next,"new",&client,Medium::BLE,2);
    auto current=AQIngressTestAccess::get(pm,7); assert(current && current!=old);
    assert(!AQIngressTestAccess::stop(pm,7,old) && AQIngressTestAccess::get(pm,7)==current);
    nearby::CountDownLatch oldDisconnect(1);
    pm.AQOnEndpointDisconnect(&client,"service","new",oldDisconnect,
      location::nearby::proto::connections::DisconnectionReason::IO_ERROR,1);
    oldDisconnect.Await();
    assert(AQIngressTestAccess::get(pm,7)==current);
    auto header=first.v1().payload_transfer().payload_header();
    AQIngressTestAccess::queueOldError(pm,client,"old",header,old);
    AQIngressTestAccess::queueOldSuccess(pm,client,"old",header,old);
    auto last=frame(7,1,1,"",true,PayloadTransferFrame::PayloadHeader::BYTES);
    pm.AQOnIncomingFrame(last,"new",&client,Medium::BLE,2);
    for(int i=0;i<200 && !newSuccess.load();i++) std::this_thread::sleep_for(std::chrono::milliseconds(10));
    assert(newSuccess==1);
    auto partial=frame(8,1,0,"z",false,PayloadTransferFrame::PayloadHeader::BYTES);
    pm.AQOnIncomingFrame(partial,"new",&client,Medium::BLE,2); assert(AQIngressTestAccess::get(pm,8));
    nearby::CountDownLatch liveDisconnect(1);
    pm.AQOnEndpointDisconnect(&client,"service","new",liveDisconnect,
      location::nearby::proto::connections::DisconnectionReason::IO_ERROR,2);
    liveDisconnect.Await(); assert(!AQIngressTestAccess::get(pm,8));
    assert(!client.AQBytesRetain("new",2,8));
    objc_autoreleasePoolPop(pool); return 0;
  }
  if (mode=="callbackquota") {
    void* pool=objc_autoreleasePoolPush();
    ClientProxy client; EndpointChannelManager channels;
    ConnectionResponseInfo info; ConnectionOptions options; ConnectionListener listener;
    client.OnConnectionInitiated("peer",info,options,listener,"fixture-token",1);
    std::vector<std::shared_ptr<AQBytesReservation>> holds; std::atomic<int> received{0},completed{0};
    PayloadListener payload;
    payload.aq_payload_cb=[&](absl::string_view, Payload p,uint64_t epoch,std::shared_ptr<AQBytesReservation> r) {
      assert(p.GetType()==PayloadType::kBytes && epoch==1 && r); holds.push_back(std::move(r)); ++received;
    };
    payload.aq_progress_cb=[&](absl::string_view,const PayloadProgressInfo& info,uint64_t) {
      if(info.status==PayloadProgressInfo::Status::kSuccess) ++completed;
    };
    client.LocalEndpointAcceptedConnection("peer",std::move(payload)); client.RemoteEndpointAcceptedConnection("peer"); client.OnConnectionAccepted("peer");
    {
      EndpointManager endpoints(&channels); PayloadManager pm(endpoints);
      std::string body(1024*1024,'x');
      for(int i=1;i<=8;i++) {
        auto incoming=frame(i,body.size(),0,body,false,PayloadTransferFrame::PayloadHeader::BYTES);
        auto last=frame(i,body.size(),body.size(),"",true,PayloadTransferFrame::PayloadHeader::BYTES);
        pm.AQOnIncomingFrame(incoming,"peer",&client,Medium::BLE,1); pm.AQOnIncomingFrame(last,"peer",&client,Medium::BLE,1);
      }
      for(int i=0;i<200 && completed.load()!=8;i++) std::this_thread::sleep_for(std::chrono::milliseconds(10));
      assert(received==8 && completed==8);
    }
    objc_autoreleasePoolPop(pool);
    assert(!client.AQBytesBegin("peer",1,100,1));
    holds.clear(); assert(client.AQBytesBegin("peer",1,100,1)); client.AQBytesFinish("peer",1,100);
    return 0;
  }
  if (mode=="pendingquota") {
    void* pool=objc_autoreleasePoolPush();
    ClientProxy client; EndpointChannelManager channels;
    ConnectionResponseInfo info; ConnectionOptions options; ConnectionListener listener;
    client.OnConnectionInitiated("peer",info,options,listener,"fixture-token",1);
    PayloadListener payload; payload.payload_cb=[](absl::string_view, Payload) {};
    payload.payload_progress_cb=[](absl::string_view,const PayloadProgressInfo&) {};
    client.LocalEndpointAcceptedConnection("peer",std::move(payload)); client.RemoteEndpointAcceptedConnection("peer"); client.OnConnectionAccepted("peer");
    {
      EndpointManager endpoints(&channels); PayloadManager pm(endpoints);
      std::string body(1024*1024,'x');
      for(int i=1;i<=8;i++) { auto incoming=frame(i,body.size(),0,body,false,PayloadTransferFrame::PayloadHeader::BYTES); pm.AQOnIncomingFrame(incoming,"peer",&client,Medium::BLE,1); }
      for(int i=1;i<=8;i++) client.AQBytesFinish("peer",1,i);
      assert(!client.AQBytesBegin("peer",1,100,1));
    }
    objc_autoreleasePoolPop(pool);
    assert(client.AQBytesBegin("peer",1,100,1)); client.AQBytesFinish("peer",1,100);
    return 0;
  }
  char folder[]="/tmp/aq-sdk-ingress-XXXXXX"; assert(mkdtemp(folder));
  int d=open(folder,O_RDONLY|O_DIRECTORY|O_NOFOLLOW|O_CLOEXEC); assert(d>=0);
  std::atomic<int> fileCallbacks{0}, byteCallbacks{0}, successCallbacks{0}, failureCallbacks{0};
  {
    ClientProxy client; EndpointChannelManager channels; EndpointManager endpoints(&channels); PayloadManager pm(endpoints);
    ConnectionResponseInfo info; ConnectionOptions options; ConnectionListener listener;
    client.OnConnectionInitiated("peer",info,options,listener,"fixture-token",1);
    PayloadListener payload;
    payload.payload_cb=[&](absl::string_view, Payload p) { if (p.GetType()==PayloadType::kFile) fileCallbacks++; else if (p.GetType()==PayloadType::kBytes) byteCallbacks++; };
    payload.aq_payload_cb=[&](absl::string_view, Payload p, uint64_t epoch, std::shared_ptr<AQBytesReservation> reservation) {
      assert(epoch==1);
      if (p.GetType()==PayloadType::kFile) { assert(!reservation); fileCallbacks++; }
      else if (p.GetType()==PayloadType::kBytes) { assert(reservation); byteCallbacks++; }
    };
    payload.payload_progress_cb=[&](absl::string_view,const PayloadProgressInfo& p) { if (p.status==PayloadProgressInfo::Status::kSuccess) successCallbacks++; else if (p.status==PayloadProgressInfo::Status::kFailure) failureCallbacks++; };
    client.LocalEndpointAcceptedConnection("peer",std::move(payload));
    client.RemoteEndpointAcceptedConnection("peer"); client.OnConnectionAccepted("peer");
    assert(client.IsConnectedToEndpoint("peer"));
    assert(client.AQConnectionEpoch("peer")==1);
    const std::string data="012345678901234567890123456789012345678901234567890"; assert(data.size()==51);
    if (mode=="collision") {
      auto bytes=frame(7,1,0,"x",false,PayloadTransferFrame::PayloadHeader::BYTES);
      pm.AQOnIncomingFrame(bytes,"peer",&client,Medium::BLE,1);
    }
    auto before=frame(7,51,0,data,false); pm.AQOnIncomingFrame(before,"peer",&client,Medium::BLE,1); assert(!exists(d,"approved"));
    if (mode=="idzero") {
      assert(!client.AQRegisterIncomingFiles("peer",1,d,folder,{{0,51,"approved"}}));
      auto zeroFile=frame(0,51,0,data,false), zeroBytes=frame(0,1,0,"x",false,PayloadTransferFrame::PayloadHeader::BYTES);
      pm.AQOnIncomingFrame(zeroFile,"peer",&client,Medium::BLE,1);
      pm.AQOnIncomingFrame(zeroBytes,"peer",&client,Medium::BLE,1);
      assert(fileCallbacks==0 && byteCallbacks==0 && !exists(d,"approved"));
    }
    assert(!client.AQRegisterIncomingFiles("peer",2,d,folder,{{7,51,"approved"}}));
    if (mode=="multi" || mode=="multicancel" || mode=="tamper" || mode=="publicationpartial") {
      assert(client.AQRegisterIncomingFiles("peer",1,d,folder,{{7,51,"approved"},{8,51,"approved2"}}));
    } else if (mode=="acceptedbytes") {
      assert(client.AQRegisterIncomingFiles("peer",1,d,folder,{{7,4*1024*1024,"approved",AQContentKind::kFile}}));
    } else {
      assert(client.AQRegisterIncomingFiles("peer",1,d,folder,{{7,51,"approved"}}));
    }
    if (mode.rfind("publication", 0) == 0) {
      assert(!client.AQRetainIncoming("missing",1) && !client.AQRetainIncoming("peer",0) && !client.AQRetainIncoming("peer",2));
      auto owner = client.AQRetainIncoming("peer",1);
      assert(owner && !client.AQRetainIncoming("peer",1));
      const bool bytes = mode == "publicationbytes" || mode == "publicationbyteslate";
      const bool late = mode == "publicationbyteslate";
      auto incoming = frame(7,51,0,data,false,bytes ? PayloadTransferFrame::PayloadHeader::BYTES : PayloadTransferFrame::PayloadHeader::FILE);
      pm.AQOnIncomingFrame(incoming,"peer",&client,Medium::BLE,1);
      if (bytes) {
        for (int i=0;i<200 && byteCallbacks.load()==0;i++) std::this_thread::sleep_for(std::chrono::milliseconds(10));
        assert(byteCallbacks == 1);
        if (!late) assert(owner->WriteApprovedBytes(7,data));
        assert(!owner->AcknowledgePublished({7})); // Local storage is not SDK payload success.
      }
      auto last = frame(7,51,51,"",true,bytes ? PayloadTransferFrame::PayloadHeader::BYTES : PayloadTransferFrame::PayloadHeader::FILE);
      pm.AQOnIncomingFrame(last,"peer",&client,Medium::BLE,1);
      for (int i=0;i<200 && successCallbacks.load()==0;i++) std::this_thread::sleep_for(std::chrono::milliseconds(10));
      assert(successCallbacks == 1 && owner->VerifyCommitted(7) == !late);
      if (mode == "publicationpartial") {
        auto partial = frame(8,51,0,"partial",false); pm.AQOnIncomingFrame(partial,"peer",&client,Medium::BLE,1);
        nearby::CountDownLatch barrier(1);
        pm.AQOnEndpointDisconnect(&client,"service","peer",barrier,location::nearby::proto::connections::DisconnectionReason::IO_ERROR,1);
        assert(barrier.Await(absl::Seconds(2)).result());
        assert(!exists(d,"approved2"));
      }
      client.OnDisconnected("peer",true);
      assert(!client.AQIngress("peer",1) && !client.AQVerifyCommitted("peer",1,7));
      if (late) assert(owner->WriteApprovedBytes(7,data));
      assert(owner->VerifyCommitted(7));
      if (mode == "publicationcancel" || mode == "publicationpartial") {
        if (mode == "publicationpartial") assert(!owner->AcknowledgePublished({7}));
        owner->Revoke(); assert(!owner->VerifyCommitted(7) && !owner->AcknowledgePublished({7}) && !exists(d,"approved"));
      } else if (mode == "publicationshutdown") {
        client.Reset(); assert(!owner->VerifyCommitted(7) && !owner->AcknowledgePublished({7}) && !exists(d,"approved"));
      } else {
        client.OnConnectionInitiated("peer",info,options,listener,"fixture-token",2);
        PayloadListener next; next.payload_cb=[](absl::string_view,Payload) {}; next.payload_progress_cb=[](absl::string_view,const PayloadProgressInfo&) {};
        client.LocalEndpointAcceptedConnection("peer",std::move(next)); client.RemoteEndpointAcceptedConnection("peer"); client.OnConnectionAccepted("peer");
        assert(client.AQRegisterIncomingFiles("peer",2,d,folder,{{8,1,"next"}}));
        auto newer = client.AQRetainIncoming("peer",2);
        assert(newer && !newer->VerifyCommitted(7) && !owner->VerifyCommitted(8));
        assert(owner->AcknowledgePublished({7})); owner->Revoke();
        assert(exists(d,"approved")); assert(unlinkat(d,"approved",0)==0);
        newer->Revoke();
      }
    } else if (mode=="idzero") {
      assert(!exists(d,"approved"));
    } else if (mode=="multi" || mode=="multicancel" || mode=="tamper") {
      auto a=frame(7,51,0,data,false), b=frame(8,51,0,data,false);
      auto al=frame(7,51,51,"",true), bl=frame(8,51,51,"",true);
      pm.AQOnIncomingFrame(a,"peer",&client,Medium::BLE,1); pm.AQOnIncomingFrame(b,"peer",&client,Medium::BLE,1);
      pm.AQOnIncomingFrame(al,"peer",&client,Medium::BLE,1); pm.AQOnIncomingFrame(bl,"peer",&client,Medium::BLE,1);
      for(int i=0;i<200 && successCallbacks.load()<2;i++) std::this_thread::sleep_for(std::chrono::milliseconds(10));
      assert(fileCallbacks==2 && successCallbacks==2); assert(client.AQVerifyCommitted("peer",1,7)); assert(client.AQVerifyCommitted("peer",1,8));
      assert(!client.AQAcknowledgePublished("peer",1,{7}));
      assert(!client.AQAcknowledgePublished("peer",1,{7,7}));
      assert(!client.AQAcknowledgePublished("peer",2,{7,8}));
      if (mode=="tamper") {
        assert(unlinkat(d,"approved2",0)==0);
        int replacement=openat(d,"approved2",O_WRONLY|O_CREAT|O_EXCL|O_NOFOLLOW,0600); assert(replacement>=0);
        assert(write(replacement,"replacement",11)==11); close(replacement);
        assert(!client.AQAcknowledgePublished("peer",1,{7,8}));
      }
      if (mode=="multi") assert(client.AQAcknowledgePublished("peer",1,{7,8}));
      client.AQRevokeIncoming("peer",1);
      if (mode=="tamper") {
        assert(!exists(d,"approved") && exists(d,"approved2"));
        int replacement=openat(d,"approved2",O_RDONLY|O_NOFOLLOW); assert(replacement>=0);
        char marker[12]{}; assert(read(replacement,marker,sizeof marker)==11 && std::string(marker)=="replacement"); close(replacement);
        assert(unlinkat(d,"approved2",0)==0);
      } else if (mode=="multi") {
        assert(exists(d,"approved") && exists(d,"approved2"));
        assert(unlinkat(d,"approved",0)==0 && unlinkat(d,"approved2",0)==0);
      } else { assert(!exists(d,"approved") && !exists(d,"approved2")); }
    } else if (mode=="oldepoch") {
      auto incoming=frame(7,51,0,data,false); pm.AQOnIncomingFrame(incoming,"peer",&client,Medium::BLE,2);
      assert(!exists(d,"approved") && fileCallbacks==0);
    } else if (mode=="acceptedbytes") {
      std::string body(4*1024*1024,'x');
      auto incoming=frame(7,body.size(),0,body,false,PayloadTransferFrame::PayloadHeader::BYTES);
      pm.AQOnIncomingFrame(incoming,"peer",&client,Medium::BLE,1);
      for(int i=0;i<200 && byteCallbacks.load()==0;i++) std::this_thread::sleep_for(std::chrono::milliseconds(10));
      assert(byteCallbacks==1 && !exists(d,"approved"));
      assert(client.AQWriteApprovedBytes("peer",1,7,body)); assert(client.AQVerifyCommitted("peer",1,7));
      assert(!client.AQWriteApprovedBytes("peer",1,7,body)); assert(unlinkat(d,"approved",0)==0);
    } else if (mode=="stream" || mode=="byteslarge" || mode=="bytesnormal") {
      std::string body = mode=="byteslarge" ? std::string(1024*1024+1,'x') : "control";
      auto type = mode=="stream" ? PayloadTransferFrame::PayloadHeader::STREAM : PayloadTransferFrame::PayloadHeader::BYTES;
      auto incoming=frame(8,body.size(),0,body,false,type); pm.AQOnIncomingFrame(incoming,"peer",&client,Medium::BLE,1);
      if (mode=="bytesnormal") {
        for(int i=0;i<200 && byteCallbacks.load()==0;i++) std::this_thread::sleep_for(std::chrono::milliseconds(10));
        assert(byteCallbacks==1);
      } else { std::this_thread::sleep_for(std::chrono::milliseconds(50)); assert(byteCallbacks==0); }
      assert(fileCallbacks==0 && !exists(d,"approved"));
    } else if (mode=="symlink" || mode=="existing") {
      int target=openat(d,"target",O_WRONLY|O_CREAT|O_EXCL|O_NOFOLLOW,0600); assert(target>=0); assert(write(target,"keep",4)==4); close(target);
      if (mode=="symlink") assert(symlinkat("target",d,"approved")==0);
      else assert(linkat(d,"target",d,"approved",0)==0);
      auto attempt=frame(7,51,0,data,false); pm.AQOnIncomingFrame(attempt,"peer",&client,Medium::BLE,1);
      int check=openat(d,"target",O_RDONLY|O_NOFOLLOW); assert(check>=0); char keep[5]={}; assert(read(check,keep,5)==4 && std::string(keep)=="keep"); close(check);
      assert(unlinkat(d,"approved",0)==0 && unlinkat(d,"target",0)==0);
    } else if (mode=="wrong" || mode=="offset" || mode=="wrongid") {
      auto invalid=frame(mode=="wrongid"?8:7,mode=="wrong"?52:51,mode=="offset"?1:0,data,false); pm.AQOnIncomingFrame(invalid,"peer",&client,Medium::BLE,1);
      assert(!exists(d,"approved"));
    } else if (mode=="collision") {
      auto incoming=frame(7,51,0,data,false); pm.AQOnIncomingFrame(incoming,"peer",&client,Medium::BLE,1); assert(!exists(d,"approved"));
    } else if (mode=="cancel" || mode=="remotecancel" || mode=="shutdown") {
      auto partial=frame(7,51,0,data.substr(0,10),false); pm.AQOnIncomingFrame(partial,"peer",&client,Medium::BLE,1);
      assert(exists(d,"approved"));
      if (mode=="cancel") { assert(pm.CancelPayload(&client,7).Ok()); assert(!exists(d,"approved")); }
      if (mode=="remotecancel") {
        OfflineFrame cancellation; auto *f=cancellation.mutable_v1()->mutable_payload_transfer();
        f->set_packet_type(PayloadTransferFrame::CONTROL); f->mutable_payload_header()->set_id(7);
        f->mutable_control_message()->set_event(PayloadTransferFrame::ControlMessage::PAYLOAD_CANCELED);
        pm.AQOnIncomingFrame(cancellation,"peer",&client,Medium::BLE,1); assert(!exists(d,"approved"));
      }
    } else {
      if (mode=="owner") {
        ConnectionResponseInfo otherInfo; ConnectionListener otherListener;
        client.OnConnectionInitiated("other",otherInfo,options,otherListener,"other-fixture",2);
        PayloadListener otherPayload; client.LocalEndpointAcceptedConnection("other",std::move(otherPayload));
        client.RemoteEndpointAcceptedConnection("other"); client.OnConnectionAccepted("other");
        auto other=frame(7,51,0,data,false); pm.AQOnIncomingFrame(other,"other",&client,Medium::BLE,2); assert(!exists(d,"approved"));
      }
      auto first=frame(7,51,0,data,false); pm.AQOnIncomingFrame(first,"peer",&client,Medium::BLE,1);
      if (mode=="duplicate" || mode=="typechange") {
        auto again=frame(7,51,mode=="duplicate"?0:51,mode=="duplicate"?data:"",false,
                         mode=="duplicate"?PayloadTransferFrame::PayloadHeader::FILE:PayloadTransferFrame::PayloadHeader::BYTES);
        pm.AQOnIncomingFrame(again,"peer",&client,Medium::BLE,1); assert(!exists(d,"approved"));
      } else {
      if (mode=="closeerror") {
        struct stat target{}; assert(fstatat(d,"approved",&target,AT_SYMLINK_NOFOLLOW)==0);
        bool closed=false;
        // The file is O_EXCL-created: the first (lowest) matching descriptor
        // is the sink; the factory's F_DUPFD_CLOEXEC duplicate is later.
        for(int fd=3;fd<1024;fd++) { struct stat st{}; int flags=fcntl(fd,F_GETFL); if (flags>=0 && (flags&O_ACCMODE)==O_RDWR && !fstat(fd,&st) && st.st_dev==target.st_dev && st.st_ino==target.st_ino) { assert(close(fd)==0); closed=true; break; } }
        assert(closed);
      }
      auto last=frame(7,51,51,"",true); pm.AQOnIncomingFrame(last,"peer",&client,Medium::BLE,1);
      if (mode=="closeerror") {
        for(int i=0;i<200 && failureCallbacks.load()==0;i++) std::this_thread::sleep_for(std::chrono::milliseconds(10));
        assert(failureCallbacks==1 && successCallbacks==0 && !exists(d,"approved"));
      } else {
      for(int i=0;i<200 && successCallbacks.load()==0;i++) std::this_thread::sleep_for(std::chrono::milliseconds(10));
      assert(fileCallbacks==1 && successCallbacks==1); assert(exists(d,"approved"));
      int fd=openat(d,"approved",O_RDONLY|O_NOFOLLOW); assert(fd>=0); char buf[52]={}; assert(read(fd,buf,sizeof buf)==51 && std::string(buf)==data); close(fd);
      assert(unlinkat(d,"approved",0)==0);
      }
      }
    }
  }
  assert(!exists(d,"approved")); close(d); assert(rmdir(folder)==0);
}
