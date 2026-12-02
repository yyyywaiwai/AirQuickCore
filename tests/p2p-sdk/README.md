# P2P SDK のホスト回帰

実機や無線を使わず、以下を macOS / Xcode で実行する。

```sh
tests/p2p-sdk/test-epoch-bridge.sh
tests/p2p-sdk/test-reservation-holder.sh
tests/p2p-sdk/test-publication-lease.sh
tests/p2p-sdk/test-l2cap-disconnection.sh
python3 tests/p2p-sdk/test-discovery-recovery.py
python3 tests/p2p-sdk/test-outgoing-wifi.py
tests/p2p-sdk/test-file-payload-utf8.sh
tests/p2p-sdk/test-channel-framing.sh
tests/p2p-sdk/test-wifi-stream-memory.sh
tests/p2p-sdk/test-epoch-control.sh
tests/p2p-sdk/test-receive-sdk.sh
tests/p2p-sdk/test-default-deny-full-sdk.sh
```

SDK の作業ツリーは既定で `.build/nearby-p2p-prototype/nearby`。別の場所にある場合は
`AQ_NEARBY_SDK` にその場所を設定する。Google Nearby upstream `b49afe2` に本プロジェクトの
実験用 patch を適用したソースと、その固定版依存 checkout が必要。patch の組立てと
完全ビルドは packaging 側の手順に従う。
`receive-sdk` と `publication-lease` の既定は製品ソースの `.build/nearby-sdk-product`。

- bridge は実 Swift `ConnectionManager` / `Discoverer` と mock SDK の結合試験。
- discovery-recovery は製品のL2CAP広告取得分岐・Apple広告デコード・LAN初期化を抽出して実行し、失敗時のGATT切替、空または別サービスのデータとlocal nameの併存、peer-to-peer有効化を検査する。探索用centralと転送用centralの分離・遅延callbackの無効化はソース検査で、実際の無線接続は対象外。
- outgoing-wifi は製品 SDK の送信待機処理を抽出し、BLE と BLE L2CAP からの切り替え、タイムアウト、取消、再接続、待機しない条件を検査する。既定は `.build/nearby-sdk-product`。引数で AirQuickApp の生成済み SDK も指定できる。
- reservation は実 ObjC holder と dispatch queue の所有期間試験。
- publication-lease は実 ObjC lease と C++ policy を使い、所有権の一度限りの取得、SDK の受信成功を伴わない公開の拒否、数値の検査、解放時の未公開ファイル削除を確認する。
- file-payload-utf8 は製品のファイル変換メソッドを抽出し、ASCII 既定環境で Unicode 名と欠損値を検査する。C++ payload とファイル IO は mock。
- channel-framing は製品 Read の媒体判定を抽出し、BLE 専用処理が TCP に適用されないことと、無効な BWU の Wi-Fi capability を通知しないことを検査する。無線転送は実行しない。
- wifi-stream-memory は製品 Wi-Fi LAN Read/Write と実 `GNCNWFrameworkSocket` を使用し、768 MiB 送信・両 copy mode の受信でメモリ増加が 32 MiB 未満に収まること、バイナリの一致、EOF・切断時のエラーを検査する。NW connection のみ mock。実機のメモリ上限や無線は別途検証する。
- l2cap-disconnection は製品 SDK の実 `openL2CAPChannelWithPSM` と client の `disconnect` メソッドを抽出・コンパイルする。A/B の順に open した後、保持された切断 callback を B/A/B の順で配送して対象を取り違えないこと、実 `disconnect` が元 peer の delegate と client の参照を消し、別 peer の delegate を維持すること、空状態や連続呼出しで nil callback・余計な切断を発生させないことを検証する。それ以外の client と CoreBluetooth は mock で、無線や channel の open/close 自体は検証しない。既定は `.build/nearby-sdk-product`（`AQ_NEARBY_SDK` で変更可）、第一・第二引数には比較用の `GNCBLEMedium.m`・`GNCBLEL2CAPClient.m` も指定できる。
- control は SDK の変更済み C++ 16 unit をコンパイルし、以前の macOS SDK build
  `.build/nearby-p2p-prototype/sdk-build/out` の残りの object とリンクする。SDK の
  prebuilt objects、abseil checkout、protobuf 等が必要で、完全な macro 一致ビルドの
  代替ではない。テスト専用の `AQ_CONTROL_TEST_HOOKS` を定義し、production には含めない。

receive-sdk は実 SDK 受信・budget・同一 pending identity・disconnect の 34 ケース。受信成功後の切断、BYTES の保存前後の切断、取消、SDK のリセット、未完の複数ファイルを含む。
こちらも共通の prebuilt objects を利用するため完全ビルドではない。ここでの成功は iOS
device、transport 完走、権限、受信側保存を保証しない。SDK 本体にはテスト専用の
epoch seed 以外、fixture のための radio 操作を入れていない。

完全 macro 一致の SDK build の object を使う場合、以下をその build のパスに設定する。

```sh
export AQ_NEARBY_COMMON_OBJECTS=/path/to/NearbyCommon-t.build/Objects-normal/arm64
export AQ_NEARBY_PRODUCTS=/path/to/Build/Products/Release
export AQ_ABSEIL_SOURCES=/path/to/abseil-cpp-SwiftPM
```

fixture は hook が必要な unit を再コンパイルし、残りの object を指定先からリンクする。
`internal/platform/file.cc` の object は名前の hash を固定せず、公開 symbol
`nearby::OutputFile::Close()` で特定する。0 件または複数件なら中止する。
`AQ_NEARBY_SDK` とこれらの object は同じ SDK revision、アーキテクチャ、
`AQ_INGRESS_GATE_EXPERIMENT=1` で作成したものを使う。

`test-default-deny-full-sdk.sh` は独立 macOS full graph の実 framework を使い、
Swift → Objective-C → C++ 経路で未知 endpoint の登録・保存・公開が拒否され、
一時ディレクトリが空のままであることを確認する。mock と無線開始 API は使わない。
現在の固定出力先は `.build/p2p-sdk-full-macos`。capability は graph-ready 未指定の
`false` を期待し、ready=1 の候補、接続後の受信、実機転送を代替しない。

## 2026-11-02 の追加回帰

- `test-epoch-control.sh`: epoch を保持した BWU、WPA 保護 Hotspot 用のモード選択、旧接続の操作拒否、同じ epoch 内でのデータ・制御フレーム再送、共有 InputFile の Read/Close 競合 256 回、2 MiB ファイルの Wi-Fi 待機・キャンセル・再開を確認する。共有 file.cc とプラットフォーム wrapper の両 object を製品ソースから置き換える。
- `test-epoch-bridge.sh`: 発行済み epoch のあるキャンセルでも callback を無期限に待たず、期限後に次の要求を開始できることと、遅延 callback が新 epoch を消さないことを確認する。
- `test-l2cap-disconnection.sh`: 探索で転送用チャネルを置き換えないことと、BLE 一時停止・再開が探索 callback と UUID を保持することを実メソッドで確認する。
- `test-socket-write-deadline.sh`: 実 TCP send メソッドを使用し、6 秒後に完了する書き込みが成功することを確認する。実 Wi-Fi の転送試験ではない。
- `test-wifi-stream-memory.sh`: Wi-Fi LAN / Hotspot の両経路を製品ソースから抽出し、768 MiB のチャンク送受信後に一時メモリが溜まらないことを確認する。
- `tests/wifi-helper/test.sh`（AirQuickTweak リポジトリ）: IPC の境界検査と、実 joiner を mock MobileWiFi に接続した資格情報保護・WPA 検査・復帰処理を確認する。実機の AP 参加を置き換える試験ではない。
