# Third-party notices

- NearDrop (`vendor/NearDrop`, commit `add655c6c5a40b9ba03c0329b598f2817185f5a9`): NearDrop code is distributed under the Unlicense; see `vendor/NearDrop/UNLICENSE`. `Sources/AirQuickCore` contains adapted code.
- Generated protocol-buffer sources in `Sources/AirQuickCore/Protobuf`: Copyright 2020 and 2023 Google LLC, Apache License 2.0. Their original copyright and license notices remain in the source files. These are derived from NearDrop's protocol sources and generated Swift files.
- SwiftProtobuf: Apache License 2.0 with Runtime Library Exception. Its full license accompanies the binary package as `SwiftProtobuf-LICENSE`.
- SwiftECC, BigInt and ASN1: MIT License, Copyright 2021 Leif Ibsen. The respective license texts accompany the binary package.

The binary package includes these notices and license texts under `/var/jb/usr/share/doc/com.yyyywaiwai.airquick/`. The Apache 2.0 license text in `SwiftProtobuf-LICENSE` also applies to the Google protocol-buffer sources; the Swift-specific exception is applicable to SwiftProtobuf, not automatically to other code.

## Quick Share QR pairing

AirQuickCore adapts the QR pairing, endpoint advertisement and handshake code from [QSProbe by jpgjm](https://github.com/jpgjm/QSProbe/tree/3610bb3c3faa205cb2313fb01f2dec4c138dd610/Source). The author [approved use under GNU GPL version 3](https://github.com/yyyywaiwai/AirQuickApp/issues/6#issuecomment-7561176166). The adapted portions are distributed under [GPL-3.0-only](licenses/GPL-3.0-only.txt).

QSProbe credits [Bada](https://github.com/kyujin-cho/Bada) for its QR sender and endpoint code. Copyright 2026 Bada contributors. The original Bada code is licensed under GPL-3.0-or-later.

## Nearby Connections transport dependencies

- Google Nearby Connections, commit `b49afe28273ecccb7f6810006acca92a7858e142`, is modified for AirQuick and distributed under Apache License 2.0 (`GoogleNearby-LICENSE`). Changes are retained in `vendor/google-nearby/patches/`.
- Google protobuf C++ uses the BSD 3-Clause license (`GoogleProtobuf-LICENSE`); its `utf8_range` uses MIT (`UTF8Range-LICENSE`).
- UKEY2 uses Apache License 2.0 (`UKEY2-LICENSE` and `UKEY2-NOTICE`); nlohmann/json uses MIT (`NlohmannJson-LICENSE`).
- Abseil is Apache License 2.0 (`Abseil-LICENSE`); BoringSSL's combined terms are included in `BoringSSL-LICENSE`.
- MurmurHash3 by Austin Appleby includes the author's public-domain dedication, retained in `MurmurHash3-source.txt`.

Pinned source provenance, submodules and patch checksums are documented in `vendor/google-nearby/README.md`. Full license texts accompany the package in `/var/jb/usr/share/doc/com.yyyywaiwai.airquick/`.
