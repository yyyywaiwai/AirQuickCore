namespace nearby::connections {
struct AQEndpointLoopFixture {
  static void Run() {
    // Even a same-medium replacement is a new physical channel, not a reconnect.
    for (int outcome = 0; outcome < 4; ++outcome) for (int replacement = 0; replacement < 3; ++replacement) {
      auto pipe1 = nearby::CreatePipe(), pipe2 = nearby::CreatePipe();
      ClientProxy client; EndpointChannelManager channels; EndpointManager endpoints(&channels);
      auto old = std::make_shared<::Channel>(pipe1.first.get(), pipe1.second.get());
      auto next = std::make_shared<::Channel>(pipe2.first.get(), pipe2.second.get());
      channels.RegisterChannelForEndpoint(&client, "peer", old, 101);
      int calls = 0;
      endpoints.EndpointChannelLoopRunnable("fixture", &client, "peer",
          [&](std::shared_ptr<EndpointChannel> channel) -> ExceptionOr<bool> {
            ++calls;
            if (calls == 1) {
              assert(channel == old);
              if (replacement == 1) channels.ReplaceChannelForEndpoint(&client, "peer", next, true);
              if (replacement == 2) {
                channels.UnregisterChannelForEndpoint("peer", DisconnectionReason::LOCAL_DISCONNECTION,
                    nearby::analytics::SafeDisconnectionResult::kSafeDisconnection);
                channels.RegisterChannelForEndpoint(&client, "peer", next, 102);
              }
              if (outcome == 0) return ExceptionOr<bool>(false);
              if (outcome == 1) return ExceptionOr<bool>(Exception::kNoData);
              if (outcome == 2) return ExceptionOr<bool>(Exception::kInterrupted);
              return ExceptionOr<bool>(Exception::kIo);
            }
            assert(calls == 2 && channel == next && replacement == 1);
            return ExceptionOr<bool>(false);
          }, 101);
      assert(calls == (replacement == 1 ? 2 : 1));
      if (replacement == 2) assert(channels.AQGetChannelForEndpoint("peer", 102) == next);
    }
    puts("real endpoint loop: retired EOF/interruption re-fetches replacement; same-channel failure and reconnect stay isolated PASS");
  }
};
}
