#include "securegcm/ukey2_handshake.h"
#include "connections/implementation/bwu_manager.h"
#include "connections/implementation/fake_bwu_handler.h"
#include "connections/implementation/offline_frames.h"
static void RunBwuEpoch() {
  auto pipe1 = nearby::CreatePipe(), pipe2 = nearby::CreatePipe();
  ClientProxy client; EndpointChannelManager channels; EndpointManager endpoints(&channels);
  Mediums mediums;
  auto handler = std::make_unique<FakeBwuHandler>(Medium::WIFI_HOTSPOT);
  FakeBwuHandler* observed = handler.get();
  absl::flat_hash_map<Medium, std::unique_ptr<BwuHandler>> handlers;
  handlers.emplace(Medium::WIFI_HOTSPOT, std::move(handler));
  BwuManager bwu(mediums, endpoints, channels, std::move(handlers), {});
  bwu.MakeSingleThreadedForTesting();
  ConnectionResponseInfo info; ConnectionOptions options; ConnectionListener listener;
  options.keep_alive_interval_millis = 60000; options.keep_alive_timeout_millis = 120000;
  auto first = std::make_shared<Channel>(pipe1.first.get(), pipe1.second.get());
  uint64_t oldEpoch = 0;
  endpoints.RegisterEndpoint(&client, "peer", info, options, first, listener, "one", &oldEpoch);
  client.OnConnectionAccepted("peer");
  location::nearby::connections::OfflineFrame frame;
  frame.set_version(location::nearby::connections::OfflineFrame::V1);
  frame.mutable_v1()->set_type(location::nearby::connections::V1Frame::BANDWIDTH_UPGRADE_NEGOTIATION);
  auto* negotiation = frame.mutable_v1()->mutable_bandwidth_upgrade_negotiation();
  negotiation->set_event_type(location::nearby::connections::BandwidthUpgradeNegotiationFrame::UPGRADE_PATH_AVAILABLE);
  negotiation->mutable_upgrade_path_info()->set_medium(location::nearby::connections::BandwidthUpgradeNegotiationFrame::UpgradePathInfo::WIFI_HOTSPOT);
  // An epoch-less BWU frame is rejected, even on an otherwise current connection.
  bwu.OnIncomingFrame(frame, "peer", &client, Medium::BLE);
  assert(observed->create_calls().empty());
  bwu.AQOnIncomingFrame(frame, "peer", &client, Medium::BLE, oldEpoch);
  assert(observed->create_calls().size() == 1);
  assert(endpoints.AQUnregisterEndpoint(&client, "peer", oldEpoch));
  auto second = std::make_shared<Channel>(pipe2.first.get(), pipe2.second.get());
  uint64_t nextEpoch = 0;
  endpoints.RegisterEndpoint(&client, "peer", info, options, second, listener, "two", &nextEpoch);
  auto calls = observed->create_calls().size(), disconnects = observed->disconnect_calls().size();
  bwu.AQOnIncomingFrame(frame, "peer", &client, Medium::BLE, oldEpoch);
  bwu.AQInitiateBwuForEndpoint(&client, "peer", oldEpoch);
  nearby::CountDownLatch barrier(1);
  bwu.AQOnEndpointDisconnect(&client, "fixture", "peer", barrier,
      location::nearby::proto::connections::DisconnectionReason::IO_ERROR, oldEpoch);
  barrier.Await();
  assert(observed->create_calls().size() == calls && observed->disconnect_calls().size() == disconnects);
  // Replacement never accepts stale epochs or a channel without an established encryption context.
  assert(!channels.AQReplaceChannelForEndpoint(&client, "peer", first, oldEpoch));
  assert(!channels.AQReplaceChannelForEndpoint(&client, "peer", first, nextEpoch));
  assert(channels.AQGetChannelForEndpoint("peer", nextEpoch) == second);
  assert(endpoints.AQUnregisterEndpoint(&client, "peer", nextEpoch));
  // The encrypted BLE origin authenticates the WPA-protected Hotspot path, not arbitrary plaintext media.
  auto a = securegcm::UKey2Handshake::ForInitiator(securegcm::UKey2Handshake::HandshakeCipher::P256_SHA512);
  auto b = securegcm::UKey2Handshake::ForResponder(securegcm::UKey2Handshake::HandshakeCipher::P256_SHA512);
  assert(b->ParseHandshakeMessage(*a->GetNextHandshakeMessage()).success);
  assert(a->ParseHandshakeMessage(*b->GetNextHandshakeMessage()).success);
  assert(b->ParseHandshakeMessage(*a->GetNextHandshakeMessage()).success);
  assert(*a->GetVerificationString(32) == *b->GetVerificationString(32));
  assert(a->VerifyHandshake() && b->VerifyHandshake());
  auto originPipe = nearby::CreatePipe(), hotspotPipe = nearby::CreatePipe();
  ClientProxy securedClient; EndpointChannelManager securedChannels;
  auto origin = std::make_shared<Channel>(originPipe.first.get(), originPipe.second.get());
  auto hotspot = std::make_shared<Channel>(hotspotPipe.first.get(), hotspotPipe.second.get(), Medium::WIFI_HOTSPOT);
  securedChannels.RegisterChannelForEndpoint(&securedClient, "secured", origin, 500);
  assert(!securedChannels.AQReplaceChannelForEndpoint(&securedClient, "secured", hotspot, 500, false));
  assert(securedChannels.EncryptChannelForEndpoint("secured", a->ToConnectionContext()));
  assert(origin->IsEncrypted());
  assert(!securedChannels.AQReplaceChannelForEndpoint(&securedClient, "secured", origin, 500, false));
  assert(!securedChannels.AQReplaceChannelForEndpoint(&securedClient, "secured", hotspot, 499, false));
  assert(securedChannels.AQReplaceChannelForEndpoint(&securedClient, "secured", hotspot, 500, false));
  assert(!hotspot->IsEncrypted() && securedChannels.AQCurrentEpoch("secured") == 500);
  puts("real BWU WPA-path mode: established UKEY2 origin and current epoch required; other media reject plaintext PASS");
  puts("real BWU epoch: legacy/stale frame, stale initiation/disconnect and plaintext replacement denied PASS");
}
