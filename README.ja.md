# AirQuickCore

[English](README.md) | 日本語

AirQuickCore は、[AirQuickTweak](https://github.com/yyyywaiwai/AirQuickTweak) と [AirQuickApp](https://github.com/yyyywaiwai/AirQuickApp) が共有する Quick Share 通信コアです。[NearDrop](https://github.com/grishka/NearDrop) から移植した Swift のプロトコルコードと、AirQuick のパッチを適用した固定コミットの Google Nearby Connections で構成しています。

単体の製品ではありません。利用側が `AirQuickCore/` として git submodule で取り込み、下記のスクリプトでビルドします。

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
- **AirQuickApp** は `Sources/AirQuickCore` を target に直接コンパイルし、Nearby SDK は `AirQuickCore/scripts/prepare-nearby-sdk.sh` で準備します。

## スクリプト

- `scripts/prepare-nearby-sdk.sh [--auto|--offline|--online]` — 固定した Google Nearby ソースを再構成して AirQuick のパッチを適用し、検証したツリーを `.build/nearby-sdk-product` に置きます。以前の pin で作ったツリーが変更されずに残っていれば自動で再生成し、変更されたツリーは失敗とします。ソースの場所は `AQ_NEARBY_SOURCE`（既定 `.build/nearby-p2p-prototype/nearby`）。
- `scripts/resolve-packages.sh <dir>` — SDK の準備、Xcode プロジェクト生成、固定した SwiftPM 依存関係の `<dir>` への解決とロック検証を行います。
- `scripts/build-framework.sh` — iOS 向け Release `AirQuickCore.framework` をビルドします。`AQ_CORE_DERIVED_DATA`（既定 `.build/core-p2p`）、`AQ_SOURCE_PACKAGES_DIR`（既定 `$AQ_CORE_DERIVED_DATA/SourcePackages`）。
- `scripts/verify-swiftpm-lock.sh <dir>` — `<dir>` の解決済みパッケージをロックと照合します。
- `scripts/audit-p2p-build-flags.py` — ビルドログに必須の P2P コンパイルフラグがあるか検査します。
- `scripts/test.sh` — ホスト試験一式と Simulator XCTest。`AIRQUICK_HOST_ONLY=1` で Simulator を省略、`SIMULATOR_DESTINATION` で実行先を指定します。

## 動作条件

macOS、Xcode、XcodeGen。初回は Google Nearby ソースと SwiftPM 依存関係の取得にネットワークが必要です。

## 依存コードのライセンス

[THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md) を参照してください。Quick Share と AirDrop はそれぞれの所有者の商標であり、このプロジェクトは Google および Apple とは無関係です。
