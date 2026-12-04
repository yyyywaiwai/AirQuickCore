# AirQuickCore

English | [日本語](README.ja.md)

AirQuickCore is the shared Quick Share transport used by [AirQuickTweak](https://github.com/yyyywaiwai/AirQuickTweak) and [AirQuickApp](https://github.com/yyyywaiwai/AirQuickApp): Swift protocol code adapted from [NearDrop](https://github.com/grishka/NearDrop) plus Google Nearby Connections at a pinned commit with AirQuick patches.

It is not a standalone product. Consumers add it as a git submodule at `AirQuickCore/` and build it with the scripts below.

## How it works

AirQuickCore sits between a product and the radios. The product (the tweak or the app) tells it what the user wants: start receiving, look for devices, send these files to that device, the user accepted. AirQuickCore answers with the list of nearby devices and with transfer events such as waiting for consent, progress, finished, failed and cancelled. It has no user interface of its own.

### Layers

```mermaid
flowchart TB
    TWEAK["AirQuickTweak<br/>tweak code inside sharingd and the AirDrop extension"]
    APPL["AirQuickApp<br/>AirQuickTransport in the app and in its share extension"]
    BRIDGE["AQNearbyBridge<br/>entry point for the products: commands in, device and transfer notifications out"]
    P2P["AQP2PTransport<br/>drives the SDK: advertise, discover, connect, send, receive"]
    SESSION["AQP2PSession<br/>the Quick Share conversation as a state machine"]
    SDK["Google Nearby Connections SDK<br/>pinned commit with AirQuick patches: discovery, connection, UKEY2 key exchange, bandwidth upgrade, payloads, ingress gate"]
    LEGACY["Legacy NearDrop path<br/>NearbyConnectionManager, InboundNearbyConnection, OutboundNearbyConnection: mDNS and TCP in Swift, LAN only"]
    BLE["Bluetooth LE"]
    LAN["Wi-Fi LAN"]
    HOTSPOT["Wi-Fi hotspot"]
    TWEAK --> BRIDGE
    APPL --> BRIDGE
    BRIDGE -->|"product builds"| P2P
    BRIDGE -.->|"builds without the P2P flag"| LEGACY
    P2P --> SESSION
    P2P --> SDK
    SDK --> BLE
    SDK --> LAN
    SDK --> HOTSPOT
```

- `AQNearbyBridge` is the entry point the products call to control transfers. It is visible from Objective-C, which is how the tweak calls it; the app calls it from Swift through its `AirQuickTransport`. It checks what is to be sent, keeps the list of found devices and the transfers in progress, and reports changes as notifications (`AQDevicesChanged`, `AQTransferChanged`).
- `AQP2PTransport` is the backend both products use. It creates the Nearby Connections objects with the service ID `NearbySharing`, the point-to-point strategy and three mediums: Bluetooth Low Energy (BLE), Wi-Fi LAN and Wi-Fi hotspot. It starts and stops advertising and discovery, requests and accepts connections, hands payloads to the SDK and reacts to its callbacks. It handles one transfer at a time and applies the timeouts.
- `AQP2PSession` holds the Quick Share conversation as a state machine that does no I/O. It is told "this frame arrived" or "the user accepted" and answers "send this frame", "ask the user", "send the files" or "finished". It also computes the confirmation code.
- The Nearby Connections SDK does the radio work: advertising and scanning over BLE, Bonjour (mDNS, the way devices on one local network look each other up without a server), the connection request, the UKEY2 key exchange (each side sends a public key, and both arrive at the same secret without sending the secret itself), the bandwidth upgrade (moving an established connection to a faster link, for example from BLE to Wi-Fi) and cutting payloads into chunks. The key exchange and whatever encryption the connection uses belong to the SDK, not to the Swift code.

The code has three origins:

- From [NearDrop](https://github.com/grishka/NearDrop): the legacy path (`NearbyConnectionManager`, `NearbyConnection`, `InboundNearbyConnection`, `OutboundNearbyConnection`) and the generated protocol-buffer sources in `Sources/AirQuickCore/Protobuf/`, which define the Quick Share messages. The message definitions and a few shared types (device information, errors) are used by both paths.
- From Google Nearby: the Nearby Connections SDK at the pinned commit, built from source.
- Written for AirQuick: the `AQ…` Swift sources and the patches to the SDK in `vendor/google-nearby/patches/`. The patches add, among other things, the ingress gate and the connection epoch described under [Safety when receiving](#safety-when-receiving).

`AQNearbyBridge` chooses its backend when it is compiled. With the `AIRQUICK_P2P_TRANSPORT` compilation condition and the Nearby Connections module present, it uses `AQP2PTransport`. Without them it uses the legacy NearDrop path, which implements Quick Share in Swift over mDNS and TCP and therefore works on a LAN only. Both products set the condition (`project.yml` in this repository for the tweak's framework, `iosApp/project.yml` in the app), and nothing switches at run time: if the P2P transport cannot be created, sending fails instead of falling back. Today the legacy classes are exercised by the tests (`tests/core/NWConnectionLoopbackTests.swift`, `tests/core/CoreSecurityTests.swift`).

### Protocol sequence

```mermaid
sequenceDiagram
    participant S as Sender
    participant R as Receiver
    Note over S,R: Inside the Nearby Connections SDK
    R-->>S: Advertisement with the device name and type
    S->>R: Connection request
    S->>R: UKEY2 key exchange
    R->>S: UKEY2 key exchange
    Note over S,R: Each side gets the same 32-byte authentication token
    Note over S,R: AirQuickCore computes the 4-digit confirmation code<br/>from the token and accepts the connection
    Note over S,R: Sharing frames, handled in Swift by AQP2PSession<br/>and sent as BYTES payloads
    S->>R: PAIRED_KEY_ENCRYPTION
    R->>S: PAIRED_KEY_ENCRYPTION
    S->>R: PAIRED_KEY_RESULT
    R->>S: PAIRED_KEY_RESULT
    S->>R: INTRODUCTION with file names and sizes, or one text or URL
    Note over R: The product asks the user<br/>and shows the code
    alt The user accepts
        Note over R: The accepted items are registered<br/>with the SDK ingress gate
        R->>S: RESPONSE with status ACCEPT
        S->>R: Payloads, files as FILE and text or a URL as BYTES
        Note over R: Every file is verified,<br/>then all are published together
        R->>S: Disconnect
        Note over S: The sender reports success
    else The user declines
        R->>S: RESPONSE with status REJECT
    end
    Note over S,R: Either side can send CANCEL at any time,<br/>and the connection is then closed
```

- Discovery, the connection request, UKEY2 and the bandwidth upgrade happen inside the SDK. The Swift code sees only the results: a found device with its name and type, and then a 32-byte authentication token for the new connection.
- The confirmation code is computed from that token in `AQP2PSession`: a running hash of the 32 bytes modulo 9973, printed as four digits. The legacy path computes the code the same way from its own UKEY2 result.
- The sharing frames are protocol-buffer messages (`Sharing_Nearby_Frame`, defined in `Protobuf/wire_format.pb.swift`). Each one is sent as a BYTES payload of the Nearby connection.
- AirQuickCore sends random bytes in `PAIRED_KEY_ENCRYPTION` and answers with the status `UNABLE` in `PAIRED_KEY_RESULT`.
- `INTRODUCTION` carries either a list of files (name, size, MIME type and payload ID each) or exactly one text or URL item. Received `CERTIFICATE_INFO` and `PROGRESS_UPDATE` frames are ignored.
- As a receiver, AirQuickCore sends `RESPONSE` with `ACCEPT` or `REJECT`. As a sender, it treats `REJECT`, `NOT_ENOUGH_SPACE`, `UNSUPPORTED_ATTACHMENT_TYPE` and `TIMED_OUT` as a decline.
- Files travel as FILE payloads, a text or a URL as one BYTES payload. A file of 8 MiB or more is not started over BLE while an upgrade to the Wi-Fi hotspot is possible: the patched SDK waits up to 60 seconds for the upgrade and fails the payload if it does not happen.
- There is no "saved" message. The receiver disconnects after it has verified and published everything, and the sender reports success when the receiver disconnects after all payloads were delivered. That disconnect is the completion signal, not proof that the receiving application stored the content.
- `CANCEL` can be sent by either side at any time and ends the transfer as cancelled.
- A connection request, including one automatic retry, has 60 seconds. After its payloads are delivered, the sender waits up to 60 seconds for the disconnect.

### Safety when receiving

The receiving side is designed around one rule: a nearby device must not be able to put files on the device, or make the product act on them, before the user has consented.

- Nothing is written unless a transfer was accepted. The patched SDK refuses every incoming file by default; this is its ingress gate. Only after the user accepts does AirQuickCore register, for that one connection, the exact list of items (payload ID, name and size) and the destination folder supplied by the product. Data for anything else is rejected without creating a file: an unknown ID, a different size, or a file sent before consent.
- Files are created only inside that folder and only under the announced names. An existing file is never overwritten, a symbolic link is never followed, and the folder must not be writable by group or others. A name that contains a path separator is refused when the transfer is announced.
- The product is told about the files only when the whole transfer is complete. Each file must be reported as received by the SDK, have exactly the announced size and still be the same file on disk. Then all files of the transfer are published in one step, and the product gets the `finished` event with their locations. Until then the files exist in the destination folder, but AirQuickCore has not handed them over.
- On a cancel, a failure or a disconnect before that point, the registration is revoked and the files that were written but not published are deleted. AirQuickCore deletes only what it created: it checks that the path still refers to the same file first. A cancel that arrives just as the files are being published is decided once, so that a transfer ends either as cancelled or as finished and not as a mixture.
- If the sender disconnects after all data has arrived but before the local checks are done, AirQuickCore still finishes checking and publishing, within 60 seconds. Holding the received files does not depend on the network connection.
- A connection generation number keeps late callbacks from touching a newer transfer. The patched SDK gives every connection a non-zero number, the epoch. The operations on a connection and the callbacks about it carry that number, and a callback with an old or missing number is ignored or refused.

The limits it enforces:

- one transfer at a time;
- at most 1,024 files in a transfer; an incoming transfer may total at most 4 GiB and must leave 64 MiB free on the destination volume;
- a text or a URL is a single item of at most 4 MiB, a URL must be `http` or `https` with a host, and files and text cannot be mixed in one transfer;
- a file name must be 1 to 255 bytes long, must not be `.` or `..` and must not contain `/`, `\` or a NUL byte;
- a sharing frame may be at most 1 MiB.

The legacy path has its own guards in `AQTransferIO.swift` and `AQIncomingURLValidation.swift`: frames with a checked length prefix (below 5 MiB), an idle timeout (30 seconds by default), cleanup that deletes a partial file only when the path still refers to the file it created, and the same URL rule.

These mechanisms are covered by the host tests in `tests/`. Passing them does not by itself prove the behaviour on a device.

### Build pipeline

```mermaid
flowchart TB
    PIN["Pinned inputs<br/>Nearby commit, four submodule commits, two patches, file checksums, SwiftPM lock"]
    PREP["prepare-nearby-sdk.sh<br/>rebuilds the source tree, applies the patches, checks every file against the checksums"]
    PIN --> PREP
    subgraph TW["AirQuickTweak"]
        TREE[".build/nearby-sdk-product<br/>verified Nearby source tree"]
        RESOLVE["resolve-packages.sh<br/>resolves the SwiftPM packages and verifies the lock"]
        FW["build-framework.sh<br/>Release build, then verifies sources and lock again"]
        OUT["AirQuickCore.framework"]
        TREE --> RESOLVE
        RESOLVE --> FW
        FW --> OUT
    end
    subgraph AP["AirQuickApp"]
        APPPREP["prepare-nearby-app.sh<br/>in the app repository: adds the app-only changes and verifies the result"]
        APPTREE[".build/airquick-app/<br/>nearby-sdk-product"]
        APPBUILD["Xcode build<br/>Sources/AirQuickCore compiled into the app and the share extension"]
        APPPREP --> APPTREE
        APPTREE --> APPBUILD
    end
    PREP --> TREE
    PREP -->|"run in a temporary directory"| APPPREP
```

The Nearby source is not kept in this repository. What to rebuild is pinned instead: the Nearby commit and four submodule commits in `scripts/prepare-nearby-sdk.sh`, and in `vendor/google-nearby/` two patches, a checksum for every file of the resulting tree, and the SwiftPM lock. [The README in that directory](vendor/google-nearby/README.md) lists the values.

`scripts/prepare-nearby-sdk.sh` rebuilds the tree from those commits, applies both patches, and compares every file and symbolic link with the recorded values before it places the tree in `.build/nearby-sdk-product`. A tree that already exists is verified again on every run.

SwiftPM dependencies are resolved only from the checked-in lock, `vendor/google-nearby/Package.resolved`. `scripts/verify-swiftpm-lock.sh` checks that every checkout is at the locked revision and has no local changes. `scripts/build-framework.sh` runs this check before and after compiling.

The tweak gets a Release `AirQuickCore.framework` for arm64 and arm64e from `scripts/build-framework.sh`. The app has its own `scripts/prepare-nearby-app.sh`, which runs the same preparation in a temporary directory, adds the app-only changes, verifies the result and places it in `.build/airquick-app/nearby-sdk-product`. Xcode then compiles `Sources/AirQuickCore` into the app and its share extension. The SwiftPM lock that the app's `scripts/build.sh` verifies is the same one.

### Joining the Android transfer Wi-Fi

When the two devices have no usable common LAN, the connection starts over BLE and the SDK upgrades it to a Wi-Fi network that the Android device creates. The Android device sends the network name and password over the existing connection. The only step the two products do differently is joining that network:

- AirQuickApp replaces the SDK's hotspot client with its own (`scripts/nearby-app/GNCHotspotMedium.m` in the app repository), which uses the public `NEHotspotConfiguration` API. iOS shows its "join Wi-Fi network" confirmation, the attempt is given up after 30 seconds without an answer, and the configuration the app added is removed when the transfer ends. Only the main app requests the Hotspot Configuration entitlement. When we tested a share extension signed with it on iPadOS 27.0.1, no join prompt appeared and the request failed with error 11.
- AirQuickTweak does not use that API. The patched SDK looks up a class named `AQHotspotConnection` at run time. The tweak provides it, and it forwards the request over a local UNIX socket to the tweak's root helper, `AirQuickWiFiHelper`. The helper joins the network through MobileWiFi, accepts only WPA-protected networks and restores the original network afterwards.

On this path the research records establish that the Wi-Fi link is WPA-protected. They do not establish that the file data is additionally encrypted with the UKEY2 keys.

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
- **AirQuickApp** compiles `Sources/AirQuickCore` directly into its targets. Its own `scripts/prepare-nearby-app.sh` prepares the Nearby SDK source: it runs `AirQuickCore/scripts/prepare-nearby-sdk.sh` and then adds the app-only changes.

## Scripts

- `scripts/prepare-nearby-sdk.sh [--auto|--offline|--online]` — reconstructs the pinned Google Nearby source, applies the AirQuick patches and verifies the resulting tree in `.build/nearby-sdk-product`. An unmodified tree left by an earlier pin is rebuilt automatically; a modified tree still fails. Source tree: `AQ_NEARBY_SOURCE` (default `.build/nearby-p2p-prototype/nearby`).
- `scripts/resolve-packages.sh <dir>` — prepares the SDK, generates the Xcode project and resolves the pinned SwiftPM dependencies into `<dir>`, verifying the lock.
- `scripts/build-framework.sh` — Release `AirQuickCore.framework` build for iOS. `AQ_CORE_DERIVED_DATA` (default `.build/core-p2p`), `AQ_SOURCE_PACKAGES_DIR` (default `$AQ_CORE_DERIVED_DATA/SourcePackages`).
- `scripts/verify-swiftpm-lock.sh <dir>` — checks the resolved packages in `<dir>` against the lock.
- `scripts/audit-p2p-build-flags.py` — audits a build log for the required P2P compile flags.
- `scripts/test.sh` — host test suite plus a Simulator XCTest run; `AIRQUICK_HOST_ONLY=1` skips the Simulator part, `SIMULATOR_DESTINATION` overrides the destination.

## Requirements

macOS, Xcode, XcodeGen, and network access on the first run (Google Nearby source and SwiftPM dependencies).

## License

Original work in AirQuickCore is licensed under the [GNU Affero General Public License v3.0 (AGPL-3.0-only)](LICENSE). Third-party code and assets retain their respective licenses.

See [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md). Quick Share and AirDrop are trademarks of their respective owners; this project is not affiliated with Google or Apple.
