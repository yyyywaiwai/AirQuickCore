static void RunWifiBandAdvertisement() {
  using ::location::nearby::connections::OfflineFrame;
  using ::location::nearby::connections::MediumRole;
  for (bool five : {false, true}) {
    ConnectionInfo info{}; info.local_endpoint_id = "peer";
    info.supports_5_ghz = five;
    MediumRole role; role.set_support_wifi_hotspot_client(true);
    std::vector<std::string> frames = {
      parser::ForConnectionRequestConnections({}, info),
      parser::ForConnectionRequestPresence({}, info),
      parser::ForBwuPathRequest(Medium::WIFI_HOTSPOT, {Medium::BLE, Medium::WIFI_HOTSPOT}, role, five)
    };
    for (const auto& bytes : frames) {
      OfflineFrame frame; assert(frame.ParseFromString(bytes));
      const auto& metadata = frame.v1().has_connection_request()
          ? frame.v1().connection_request().medium_metadata()
          : frame.v1().bandwidth_upgrade_negotiation().upgrade_path_info().upgrade_path_request().medium_meta_data();
      assert(metadata.supports_5_ghz() == five && !metadata.supports_6_ghz());
      const auto& channels = metadata.available_channels().channels();
      const auto& station = metadata.wifi_hotspot_sta_usable_channels().channels();
      assert(channels.size() == (five ? 15 : 11) && channels.size() == station.size());
      assert(channels[0] == (five ? 5180 : 2412));
      for (int i = 0; i < channels.size(); ++i) {
        assert(channels[i] == station[i]);
        if (i < (five ? 4 : 0)) assert(channels[i] == 5180 + i * 20);
        else assert(channels[i] == 2412 + (i - (five ? 4 : 0)) * 5);
      }
      assert(!metadata.has_wifi_direct_cli_usable_channels());
    }
  }
  puts("real Wi-Fi metadata: connection/presence/BWU prefer common non-DFS 5 GHz; 2.4 fallback; no 6 GHz or Direct claims PASS");
}
