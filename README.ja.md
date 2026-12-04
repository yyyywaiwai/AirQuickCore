# AirQuickCore

[English](README.md) | 日本語

AirQuickCore は、[AirQuickTweak](https://github.com/yyyywaiwai/AirQuickTweak) と [AirQuickApp](https://github.com/yyyywaiwai/AirQuickApp) が共有する Quick Share 通信コアです。[NearDrop](https://github.com/grishka/NearDrop) から移植した Swift のプロトコルコードと、AirQuick のパッチを適用した固定コミットの Google Nearby Connections で構成しています。

単体の製品ではありません。利用側が `AirQuickCore/` として git submodule で取り込み、下記のスクリプトでビルドします。

## 仕組み

AirQuickCore は製品と無線の間に位置します。製品（tweak またはアプリ）が、受信を始める、端末を探す、このファイルをこの端末へ送る、利用者が承認した、といった利用者の操作を伝えると、AirQuickCore は近くにある端末の一覧と、承認待ち、進捗、完了、失敗、キャンセルといった転送のイベントを返します。AirQuickCore 自体は画面を持ちません。

### 層の構成

```mermaid
flowchart TB
    TWEAK["AirQuickTweak<br/>sharingd と AirDrop 拡張の中で動く tweak のコード"]
    APPL["AirQuickApp<br/>アプリと共有拡張の AirQuickTransport"]
    BRIDGE["AQNearbyBridge<br/>製品から操作を受け取り、端末と転送の変化を通知する"]
    P2P["AQP2PTransport<br/>SDK を動かす（広告、探索、接続、送信、受信）"]
    SESSION["AQP2PSession<br/>Quick Share のやり取りを表す状態機械"]
    SDK["Google Nearby Connections SDK<br/>固定コミットに AirQuick のパッチを適用。探索、接続、UKEY2 の鍵交換、帯域の切り替え、ペイロード、受信前 gate"]
    LEGACY["NearDrop 由来の旧経路<br/>NearbyConnectionManager、InboundNearbyConnection、OutboundNearbyConnection（Swift による mDNS と TCP。LAN のみ）"]
    BLE["Bluetooth LE"]
    LAN["Wi-Fi LAN"]
    HOTSPOT["Wi-Fi ホットスポット"]
    TWEAK --> BRIDGE
    APPL --> BRIDGE
    BRIDGE -->|"製品のビルド"| P2P
    BRIDGE -.->|"P2P のフラグなしのビルド"| LEGACY
    P2P --> SESSION
    P2P --> SDK
    SDK --> BLE
    SDK --> LAN
    SDK --> HOTSPOT
```

- `AQNearbyBridge` は、製品が転送を操作するときに呼び出すクラスです。Objective-C から見えるクラスで、tweak は Objective-C から呼び出します。アプリは `AirQuickTransport` を通じて Swift から呼び出します。`AQNearbyBridge` は送信する内容を検査し、見つかった端末の一覧と進行中の転送を保持して、変化を通知（`AQDevicesChanged`、`AQTransferChanged`）で知らせます。
- `AQP2PTransport` は両方の製品が使うバックエンドです。サービス ID `NearbySharing`、point-to-point の strategy、3 つの媒体、つまり Bluetooth Low Energy（BLE）、Wi-Fi LAN、Wi-Fi ホットスポットを指定して、Nearby Connections のオブジェクトを作ります。広告と探索の開始・停止、接続の要求と受け入れ、SDK へのペイロードの受け渡し、SDK からの callback の処理を受け持ちます。扱う転送は一度に 1 つで、タイムアウトもここで管理します。
- `AQP2PSession` は Quick Share のやり取りを、I/O をしない状態機械として持ちます。「このフレームが届いた」「利用者が承認した」と伝えると、「このフレームを送る」「利用者に確認する」「ファイルを送る」「完了」のように次の動作を返します。確認コードもここで計算します。
- Nearby Connections SDK は無線の処理を受け持ちます。BLE での広告とスキャン、Bonjour（mDNS。同じローカルネットワークの機器がサーバーなしで互いを探す方法）、接続要求、UKEY2 の鍵交換（互いに公開鍵を送り、秘密の値そのものは送らずに同じ秘密の値を得る方法）、帯域の切り替え（bandwidth upgrade。確立した接続を BLE から Wi-Fi のような速い経路へ移すこと）、ペイロードの分割です。鍵交換と、接続で使われる暗号化は SDK が担当し、Swift のコードは扱いません。

コードの出どころは次の 3 つです。

- [NearDrop](https://github.com/grishka/NearDrop) 由来のコードは、旧経路（`NearbyConnectionManager`、`NearbyConnection`、`InboundNearbyConnection`、`OutboundNearbyConnection`）と、Quick Share のメッセージを定義する `Sources/AirQuickCore/Protobuf/` の生成済み protocol buffer ソースです。メッセージの定義と、端末情報やエラーなどの共通の型は、両方の経路で使います。
- Google Nearby 由来のコードは、固定コミットの Nearby Connections SDK で、ソースからビルドします。
- AirQuick のために書いたコードは、`AQ…` で始まる Swift ソースと、`vendor/google-nearby/patches/` にある SDK へのパッチです。パッチでは[受信時の安全対策](#受信時の安全対策)で説明する受信前 gate や接続の epoch などを追加しています。

`AQNearbyBridge` がどちらのバックエンドを使うかは、コンパイル時に決まります。コンパイル条件 `AIRQUICK_P2P_TRANSPORT` があり、Nearby Connections のモジュールを利用できる場合は `AQP2PTransport` を使い、そうでない場合は NearDrop 由来の旧経路を使います。旧経路は mDNS と TCP の上で Quick Share を Swift で実装しているため、LAN でしか動作しません。両方の製品がこの条件を設定しており（tweak 用の framework はこのリポジトリの `project.yml`、アプリは `iosApp/project.yml`）、実行時に切り替わることはありません。P2P のバックエンドを作れなかった場合は、旧経路へ切り替えずに送信を失敗とします。現在、旧経路のクラスを実行しているのは試験です（`tests/core/NWConnectionLoopbackTests.swift`、`tests/core/CoreSecurityTests.swift`）。

### プロトコルの流れ

```mermaid
sequenceDiagram
    participant S as 送信側
    participant R as 受信側
    Note over S,R: Nearby Connections SDK の内部
    R-->>S: 端末名と種別を含む広告
    S->>R: 接続要求
    S->>R: UKEY2 の鍵交換
    R->>S: UKEY2 の鍵交換
    Note over S,R: 両側が同じ 32 バイトの認証トークンを得る
    Note over S,R: AirQuickCore がトークンから 4 桁の確認コードを計算し、<br/>接続を受け入れる
    Note over S,R: 共有フレーム<br/>（Swift の AQP2PSession が処理し、BYTES ペイロードとして送る）
    S->>R: PAIRED_KEY_ENCRYPTION
    R->>S: PAIRED_KEY_ENCRYPTION
    S->>R: PAIRED_KEY_RESULT
    R->>S: PAIRED_KEY_RESULT
    S->>R: INTRODUCTION（ファイルの名前とサイズ、または 1 件のテキストか URL）
    Note over R: 製品が確認コードを表示して<br/>利用者に確認する
    alt 利用者が承認した場合
        Note over R: 承認された項目を<br/>SDK の受信前 gate に登録する
        R->>S: RESPONSE（状態は ACCEPT）
        S->>R: ペイロード（ファイルは FILE、テキストと URL は BYTES）
        Note over R: すべてのファイルを検査してから、<br/>まとめて公開する
        R->>S: 切断
        Note over S: 送信側が成功を報告する
    else 利用者が拒否した場合
        R->>S: RESPONSE（状態は REJECT）
    end
    Note over S,R: どちらの側からもいつでも CANCEL を送れる。<br/>送ると接続は閉じられる
```

- 探索、接続要求、UKEY2、帯域の切り替えは SDK の内部で進みます。Swift のコードが受け取るのはその結果だけで、見つかった端末の名前と種別、続いて新しい接続の 32 バイトの認証トークンです。
- 確認コードは `AQP2PSession` がこのトークンから計算します。32 バイトを先頭から順に処理して 9973 を法とするハッシュ値を求め、それを 4 桁で表示します。旧経路も自前の UKEY2 の結果から同じ方法で計算します。
- 共有フレームは protocol buffer のメッセージ（`Sharing_Nearby_Frame`。定義は `Protobuf/wire_format.pb.swift`）で、1 つずつ Nearby の接続の BYTES ペイロードとして送ります。
- AirQuickCore は `PAIRED_KEY_ENCRYPTION` にランダムなバイト列を入れて送り、`PAIRED_KEY_RESULT` では状態 `UNABLE` を返します。
- `INTRODUCTION` にはファイルの一覧（それぞれの名前、サイズ、MIME タイプ、ペイロード ID）か、テキストまたは URL の項目をちょうど 1 件入れます。受信した `CERTIFICATE_INFO` と `PROGRESS_UPDATE` は無視します。
- 受信側のとき、AirQuickCore は `RESPONSE` で `ACCEPT` か `REJECT` を送ります。送信側のときは、`REJECT`、`NOT_ENOUGH_SPACE`、`UNSUPPORTED_ATTACHMENT_TYPE`、`TIMED_OUT` を拒否として扱います。
- ファイルは FILE ペイロード、テキストと URL は 1 つの BYTES ペイロードで送ります。Wi-Fi ホットスポットへ切り替えられる間は、8 MiB 以上のファイルを BLE で送り始めません。パッチを適用した SDK が切り替えを最大 60 秒待ち、切り替わらなければそのペイロードを失敗とします。
- 「保存した」ことを伝えるメッセージはありません。受信側はすべてを検査して公開したあとで切断し、送信側は全ペイロードを送り終えたあとに受信側が切断すると成功を報告します。この切断は完了の合図であり、受信側のアプリが内容を保存したことの証明ではありません。
- `CANCEL` はどちらの側からもいつでも送ることができ、転送はキャンセルとして終わります。
- 接続要求の期限は 1 回の自動再試行を含めて 60 秒です。送信側はペイロードを送り終えたあと、切断を最大 60 秒待ちます。

### 受信時の安全対策

受信側の設計は 1 つの決まりに基づいています。利用者が承認する前に、近くの機器が端末にファイルを置くことも、製品にファイルを扱わせることもできないようにする、という決まりです。

- 転送が承認されるまで、何も書き込みません。パッチを適用した SDK は受信ファイルを既定ですべて拒否します。これが受信前 gate です。利用者が承認して初めて、AirQuickCore がその接続に限って、項目の一覧（ペイロード ID、名前、サイズ）と、製品が指定した保存先フォルダーを登録します。登録にない ID、サイズの違うデータ、承認前に送られたファイルは、ファイルを作らずに拒否します。
- ファイルを作るのは保存先フォルダーの中だけで、名前は通知されたものに限ります。既存のファイルは上書きせず、シンボリックリンクはたどりません。保存先フォルダーは、グループやほかのユーザーが書き込めないものに限ります。パス区切りを含む名前は、転送の内容が通知された時点で拒否します。
- 製品にファイルを知らせるのは、転送全体が完了してからです。各ファイルについて、SDK が受信完了を報告していること、サイズが通知どおりであること、ディスク上で同じファイルのままであることを確かめます。そのうえで転送の全ファイルをまとめて公開し、製品へ `finished` イベントでファイルの場所を渡します。それまでもファイルは保存先フォルダーにありますが、AirQuickCore はまだ製品へ渡していません。
- 公開の前にキャンセル、失敗、切断が起きると、登録を取り消し、書き込み済みで未公開のファイルを削除します。削除するのは AirQuickCore が作ったファイルだけで、パスが同じファイルを指していることを先に確かめます。ファイルの公開と同時に届いたキャンセルは、どちらを採るかを一度だけ決め、転送がキャンセルか完了のどちらか一方で終わるようにしています。
- 全データの受信後、ローカルの検査が終わる前に送信側が切断しても、AirQuickCore は 60 秒以内であれば検査と公開を最後まで進めます。受信済みのファイルの保持はネットワーク接続に依存しません。
- 接続ごとの世代番号を使い、遅れて届いた callback が新しい転送に作用しないようにしています。パッチを適用した SDK は接続ごとに 0 以外の番号（epoch）を発行します。接続に対する操作と、接続についての callback にはこの番号が付き、番号が古い callback や番号のない callback は無視するか拒否します。

次の制限を設けています。

- 扱う転送は一度に 1 つです。
- 1 回の転送のファイルは 1,024 件までです。受信では合計 4 GiB までで、保存先のボリュームに 64 MiB の空きを残す必要があります。
- テキストと URL は 1 件だけで、4 MiB までです。URL は host のある `http` か `https` に限ります。ファイルとテキストを 1 回の転送に混ぜることはできません。
- ファイル名は 1〜255 バイトで、`.` と `..` は使えず、`/`、`\`、NUL バイトを含められません。
- 共有フレームは 1 MiB までです。

旧経路の対策は `AQTransferIO.swift` と `AQIncomingURLValidation.swift` にあります。長さの接頭辞を検査するフレーム処理（5 MiB 未満）、無通信のタイムアウト（既定 30 秒）、パスが自分の作ったファイルを指している場合だけ書きかけのファイルを削除する後始末、同じ URL の規則です。

これらの対策は `tests/` のホスト試験で確認しています。ただし、ホスト試験に通るだけでは実機での動作の証明にはなりません。

### ビルドの流れ

```mermaid
flowchart TB
    PIN["固定した入力<br/>Nearby のコミット、4 つの submodule のコミット、2 つのパッチ、ファイルのチェックサム、SwiftPM のロック"]
    PREP["prepare-nearby-sdk.sh<br/>ソースツリーを再構成してパッチを適用し、全ファイルをチェックサムと照合する"]
    PIN --> PREP
    subgraph TW["AirQuickTweak"]
        TREE[".build/nearby-sdk-product<br/>検証済みの Nearby ソースツリー"]
        RESOLVE["resolve-packages.sh<br/>SwiftPM パッケージを解決し、ロックと照合する"]
        FW["build-framework.sh<br/>Release ビルドのあと、ソースとロックをもう一度検証する"]
        OUT["AirQuickCore.framework"]
        TREE --> RESOLVE
        RESOLVE --> FW
        FW --> OUT
    end
    subgraph AP["AirQuickApp"]
        APPPREP["prepare-nearby-app.sh<br/>アプリのリポジトリにある。アプリ専用の変更を加え、結果を検証する"]
        APPTREE[".build/airquick-app/<br/>nearby-sdk-product"]
        APPBUILD["Xcode のビルド<br/>Sources/AirQuickCore をアプリと共有拡張にコンパイルする"]
        APPPREP --> APPTREE
        APPTREE --> APPBUILD
    end
    PREP --> TREE
    PREP -->|"一時ディレクトリで実行"| APPPREP
```

Nearby のソースはこのリポジトリに含めず、再構成に使う入力を固定しています。Nearby のコミットと 4 つの submodule のコミットは `scripts/prepare-nearby-sdk.sh` に、2 つのパッチ、再構成したツリーの全ファイルのチェックサム、SwiftPM のロックは `vendor/google-nearby/` にあり、値は[このディレクトリの README](vendor/google-nearby/README.md)にまとめています。

`scripts/prepare-nearby-sdk.sh` は、これらのコミットからツリーを再構成して 2 つのパッチを適用し、全ファイルとシンボリックリンクを記録した値と照合してから `.build/nearby-sdk-product` に置きます。すでにあるツリーも実行のたびに検証し直します。

SwiftPM の依存関係はリポジトリにあるロック `vendor/google-nearby/Package.resolved` だけから解決します。`scripts/verify-swiftpm-lock.sh` は、各 checkout がロックの revision と一致し、ローカルの変更がないことを確かめるスクリプトで、`scripts/build-framework.sh` がコンパイルの前後に実行します。

tweak が使うのは、`scripts/build-framework.sh` でビルドした arm64 と arm64e 向けの Release の `AirQuickCore.framework` です。アプリには専用の `scripts/prepare-nearby-app.sh` があり、同じ準備を一時ディレクトリで実行したあと、アプリ専用の変更を加えて結果を検証し、`.build/airquick-app/nearby-sdk-product` に置きます。続いて Xcode が `Sources/AirQuickCore` をアプリと共有拡張にコンパイルします。アプリの `scripts/build.sh` が検証する SwiftPM のロックも同じものです。

### Android の転送用 Wi-Fi への参加

2 台が使える共通の LAN がない場合、接続は BLE で始まり、SDK が Android 端末の作る Wi-Fi ネットワークへ切り替えます。Android 端末はネットワークの名前とパスワードを接続中の経路で送ります。2 つの製品で異なるのは、このネットワークに参加する方法だけです。

- AirQuickApp は SDK のホットスポット接続の実装を独自のもの（アプリのリポジトリの `scripts/nearby-app/GNCHotspotMedium.m`）に置き換え、公開 API の `NEHotspotConfiguration` を使います。iOS がネットワークへの参加確認を表示し、30 秒応答がなければ試行を打ち切ります。アプリが追加した設定は、転送が終わると削除します。Hotspot Configuration の権限を付けるのはアプリ本体だけです。共有拡張にも権限を付けて試しましたが、iPadOS 27.0.1 では参加確認が表示されず、エラー 11 で接続できませんでした。
- AirQuickTweak はこの API を使いません。パッチを適用した SDK は実行時に `AQHotspotConnection` という名前のクラスを探します。このクラスは tweak が提供し、要求をローカルの UNIX ソケット経由で tweak の root ヘルパー `AirQuickWiFiHelper` へ渡します。ヘルパーは MobileWiFi を使ってネットワークに参加し、WPA で保護されたネットワークだけを受け付け、終了後に元のネットワークへ戻します。

この経路について調査記録から言えるのは、Wi-Fi のリンクが WPA で保護されていることです。ファイルのデータが UKEY2 の鍵でさらに暗号化されていることまでは、記録から確認できていません。

## 構成

| パス | 内容 |
|---|---|
| `Sources/AirQuickCore/` | Swift の通信ソース |
| `vendor/google-nearby/` | 固定した Nearby ソース用のパッチ・チェックサム・ロック・ライセンス。詳しくは [同梱の README](vendor/google-nearby/README.md) |
| `vendor/NearDrop/` | 移植元の NearDrop submodule |
| `scripts/` | SDK 準備、依存解決、framework ビルド、試験 |
| `tests/` | 通信のホスト試験（`tests/core`、`tests/p2p-sdk`） |
| `project.yml` | `AirQuickCore.xcodeproj` を生成する XcodeGen プロジェクト |

## 取り込み方

```sh
git submodule add https://github.com/yyyywaiwai/AirQuickCore.git AirQuickCore
git submodule update --init --recursive
```

現在の利用形態は 2 つです。

- **AirQuickTweak** は `AirQuickCore/scripts/build-framework.sh` で `AirQuickCore.framework` をビルドします。
- **AirQuickApp** は `Sources/AirQuickCore` を target に直接コンパイルします。Nearby SDK のソースはアプリの `scripts/prepare-nearby-app.sh` で準備します。このスクリプトは `AirQuickCore/scripts/prepare-nearby-sdk.sh` を実行したあと、アプリ専用の変更を加えます。

## スクリプト

- `scripts/prepare-nearby-sdk.sh [--auto|--offline|--online]` — 固定した Google Nearby ソースを再構成して AirQuick のパッチを適用し、検証したツリーを `.build/nearby-sdk-product` に置きます。以前の pin で作ったツリーが変更されずに残っていれば自動で再生成し、変更されたツリーは失敗とします。ソースの場所は `AQ_NEARBY_SOURCE`（既定 `.build/nearby-p2p-prototype/nearby`）。
- `scripts/resolve-packages.sh <dir>` — SDK の準備、Xcode プロジェクト生成、固定した SwiftPM 依存関係の `<dir>` への解決とロック検証を行います。
- `scripts/build-framework.sh` — iOS 向け Release `AirQuickCore.framework` をビルドします。`AQ_CORE_DERIVED_DATA`（既定 `.build/core-p2p`）、`AQ_SOURCE_PACKAGES_DIR`（既定 `$AQ_CORE_DERIVED_DATA/SourcePackages`）。
- `scripts/verify-swiftpm-lock.sh <dir>` — `<dir>` の解決済みパッケージをロックと照合します。
- `scripts/audit-p2p-build-flags.py` — ビルドログに必須の P2P コンパイルフラグがあるか検査します。
- `scripts/test.sh` — ホスト試験一式と Simulator XCTest。`AIRQUICK_HOST_ONLY=1` で Simulator を省略、`SIMULATOR_DESTINATION` で実行先を指定します。

## 動作条件

macOS、Xcode、XcodeGen。初回は Google Nearby ソースと SwiftPM 依存関係の取得にネットワークが必要です。

## ライセンス

AirQuickCore の独自部分には [GNU Affero General Public License v3.0（AGPL-3.0-only）](LICENSE) が適用されます。第三者のコードや素材には、それぞれのライセンスが適用されます。

[THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md) を参照してください。Quick Share と AirDrop はそれぞれの所有者の商標であり、このプロジェクトは Google および Apple とは無関係です。
