# Nearby Connections の固定ソース

製品 Core は Google Nearby の `b49afe28273ecccb7f6810006acca92a7858e142` と、次の独立 submodule を使用する。

| submodule | commit |
|---|---|
| json | `bc889afb4c5bf1c0d8ee29ef35eaaf4c8bef8a5d` |
| protobuf | `5a5c44c0cfb4926249e2ae6024acdda513cbd3ff` |
| smhasher | `61a0530f28277f2e850bfc39600ce61d02b518de` |
| ukey2 | `34c625a1476cfe04e5372be9af175fec74b6339b` |

`patches/nearby-cumulative.patch` は Nearby 本体に対する累積差分（新規ファイルを含む）、`patches/protobuf-pac.patch` は protobuf submodule に対する別差分。BLE・L2CAP 広告取得、raw token、epoch と受信前 gate、arm64e PAC 対応などを含む。`scripts/prepare-nearby-sdk.sh` は commit と submodule から一時 tree を生成し、両 patch を適用して `source-files.sha256` と `source-symlinks.tsv` を検証した後、`.build/nearby-sdk-product` に配置する。既に生成済みの場合も内容と余分なファイルの有無を確認し、現在の固定入力と異なれば準備時に保存した manifest と照合する。保存時の内容から変更がなければ以前の pin の tree とみなして再生成して置き換え、どちらにも一致しなければ上書きせず失敗する。`git archive` は protobuf upstream の `export-ignore` に従い compatibility / C# compatibility の 26 ファイルを省く。省いたファイルは製品の C++ build 入力には含まれない。展開された 6,080 ファイルを検証する。

通常 `./scripts/build-package.sh` が自動実行する。offline では既存 `.build/nearby-p2p-prototype/nearby` の Git object を再利用するか、`AQ_NEARBY_SOURCE` で同じ各 commit を含む clone を指定する。なければ通常の `--auto` は GitHub から取得する。明示的にネットワークを使わない場合は `./scripts/prepare-nearby-sdk.sh --offline` を先に実行する。認証情報は script に記録しない。

受信登録後は `aqRetainIncoming(endpoint:epoch:)` でローカルの保存・公開用 lease を一度だけ取得する。lease はネットワーク接続を保持せず、相手の切断後も受信済みデータの保存・検証・一括公開を完了できる。対象ファイルは SDK の受信成功と inode・サイズの検査を通過してから公開する。取消・解放・SDK のリセットでは未公開ファイルを削除する。ネットワークからの受信には引き続き接続中の epoch が必要。

BLE の切断後にソケットやストリームの解放が遅れた場合は、Debug ビルドでもプロセスを終了せず警告を記録する。

QR コードを読み取って広告を再開するときは、Swift の `Advertiser.startAdvertising` に `forceNewEndpointID: true` を渡す。Nearby が以前のエンドポイント ID を再利用すると、送信端末が新しい QR 広告を見落とすことがあるため、C++ の `force_new_endpoint_id` で新しい ID を発行する。通常の広告では既定値の `false` を使う。

固定された入力の SHA-256 は次のとおり。

- `patches/nearby-cumulative.patch`: `ca34e73bbe951cd029786e5080df24e38c3979e11441f5e6550e7f6c1d97c10f`
- `patches/protobuf-pac.patch`: `1e406c3b754c03f352cd7c14c17754e6814160aa3d28c06867a94ecd471f9b8b`
- `Package.resolved`: `e62aab630a47d398c1b64b95f846da76d70f52329e4d3475f3dbf02c460e99c9`
- `source-files.sha256`: `bbd14bba768552977575f4077563e3471660911d5c774c8796fa2ed08a006a63`
- `source-symlinks.tsv`: `3ead27cda666a395fafcd05f7b070ab3347f092a2a74d7a5e0adc14efc3c34be`

`Package.resolved` は consumer Xcode project の SwiftPM lock で、abseil、BoringSSL、SwiftProtobuf、SwiftECC、BigInt、ASN1 の 6 件の revision を固定する。build script は XcodeGen 後に生成 project の workspace に lock を配置し、解決後・build 後の checkout HEAD と tracked / untracked 差分を検査する。Xcode の Package.resolved 自動更新や branch 最新版への追従を許可しない。Xcode build は SDK の全 C/C++/ObjC++ に `AQ_INGRESS_GATE_EXPERIMENT=1` と `AQ_P2P_GRAPH_READY=1` を渡し、Swift importer と 4 つの製品条件も検査する。host のコンパイル成功だけでは、実機での互換性や安全性を保証しない。

## 0.1.13の探索修正

Wi-Fi LANの`GNCNWFramework`はpeer-to-peerを含めて初期化する。L2CAP広告取得が失敗した場合はGATTへ戻り、空読み出しは再試行対象にする。Apple形式のlocal nameは、無関係または空のservice dataがあっても探索対象UUIDへ復元する。

探索用のL2CAP／GATTは独立したcentralからperipheralを取り直し、転送中のdelegateを置き換えない。取得期限後のcallbackを無効化し、probe ownerはconnection／GATT clientに保持する。streamにownerを保持するとmedium→client→stream→mediumの循環が生じるため、L2CAPではconnectionを保持先にする。独立アプリ側の`probe-recovered.patch`は共有patchへ統合済みで、二重適用しない。アプリ側のAWDL無効化overlayは維持する。

`licenses/` のテキストと repository root の `THIRD_PARTY_NOTICES.md` は deb に同梱される。Nearby 本体と UKEY2 は Apache-2.0、protobuf C++ は BSD 3-Clause、utf8_range / nlohmann/json は MIT。Abseil と BoringSSL は同梱の各 license に従い、MurmurHash3 の作者による public-domain 表明は元ソースに残す。
