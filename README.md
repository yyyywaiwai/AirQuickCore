# AirQuickCore

English | [日本語](README.ja.md)

AirQuickCore is the shared Quick Share transport used by [AirQuickTweak](https://github.com/yyyywaiwai/AirQuickTweak) and [AirQuickApp](https://github.com/yyyywaiwai/AirQuickApp): Swift protocol code adapted from [NearDrop](https://github.com/grishka/NearDrop) plus Google Nearby Connections at a pinned commit with AirQuick patches.

It is not a standalone product. Consumers add it as a git submodule at `AirQuickCore/` and build it with the scripts below.

## Layout

| Path | Contents |
|---|---|
| `Sources/AirQuickCore/` | the Swift transport sources |
| `vendor/google-nearby/` | patches, checksums, lock and licenses for the pinned Nearby source — see [its README](vendor/google-nearby/README.md) |
| `vendor/NearDrop/` | the NearDrop submodule the Swift code was adapted from |
| `scripts/` | SDK preparation, package resolution, framework build and tests |
| `tests/` | host tests for the transport (`tests/core`, `tests/p2p-sdk`) |
| `project.yml` | XcodeGen project generating `AirQuickCore.xcodeproj` |

## Using it

```sh
git submodule add https://github.com/yyyywaiwai/AirQuickCore.git AirQuickCore
git submodule update --init --recursive
```

Two consumption modes exist today:

- **AirQuickTweak** runs `AirQuickCore/scripts/build-framework.sh` to produce `AirQuickCore.framework`.
- **AirQuickApp** compiles `Sources/AirQuickCore` directly into its targets, with the Nearby SDK source prepared by `AirQuickCore/scripts/prepare-nearby-sdk.sh`.

## Scripts

- `scripts/prepare-nearby-sdk.sh [--auto|--offline|--online]` — reconstructs the pinned Google Nearby source, applies the AirQuick patches and verifies the resulting tree in `.build/nearby-sdk-product`. An unmodified tree left by an earlier pin is rebuilt automatically; a modified tree still fails. Source tree: `AQ_NEARBY_SOURCE` (default `.build/nearby-p2p-prototype/nearby`).
- `scripts/resolve-packages.sh <dir>` — prepares the SDK, generates the Xcode project and resolves the pinned SwiftPM dependencies into `<dir>`, verifying the lock.
- `scripts/build-framework.sh` — Release `AirQuickCore.framework` build for iOS. `AQ_CORE_DERIVED_DATA` (default `.build/core-p2p`), `AQ_SOURCE_PACKAGES_DIR` (default `$AQ_CORE_DERIVED_DATA/SourcePackages`).
- `scripts/verify-swiftpm-lock.sh <dir>` — checks the resolved packages in `<dir>` against the lock.
- `scripts/audit-p2p-build-flags.py` — audits a build log for the required P2P compile flags.
- `scripts/test.sh` — host test suite plus a Simulator XCTest run; `AIRQUICK_HOST_ONLY=1` skips the Simulator part, `SIMULATOR_DESTINATION` overrides the destination.

## Requirements

macOS, Xcode, XcodeGen, and network access on the first run (Google Nearby source and SwiftPM dependencies).

## Third-party notices

See [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md). Quick Share and AirDrop are trademarks of their respective owners; this project is not affiliated with Google or Apple.
