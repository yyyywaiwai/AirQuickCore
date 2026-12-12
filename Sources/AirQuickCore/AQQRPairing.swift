// SPDX-License-Identifier: GPL-3.0-only
// Adapted from QSProbe by jpgjm, GNU General Public License v3.0:
// https://github.com/jpgjm/QSProbe/blob/3610bb3c3faa205cb2313fb01f2dec4c138dd610/Source/Protocol/QrPairing.swift
// https://github.com/yyyywaiwai/AirQuickApp/issues/6#issuecomment-7561176166
// Copyright 2026 Bada contributors.
// Original Bada code: GPL-3.0-or-later (https://github.com/kyujin-cho/Bada).
// Modified for AirQuick on 2026-12-12: scoped keys, strict URL parsing and
// mandatory peer verification. No warranty; see licenses/GPL-3.0-only.txt.

import CryptoKit
import Foundation

/// One Quick Share QR presentation or scan. Never persist or log the URL or keys.
struct AQQRPairing {
    let urlString: String
    let advertisingToken: Data
    private let nameKey: SymmetricKey
    private let authKey: SymmetricKey
    private let privateKey: P256.Signing.PrivateKey?
    private let publicKey: P256.Signing.PublicKey
    var isSender: Bool { privateKey != nil }

    private init(url: String, keyData: Data, publicKey: P256.Signing.PublicKey, privateKey: P256.Signing.PrivateKey?) {
        func derive(_ label: String) -> SymmetricKey {
            HKDF<SHA256>.deriveKey(inputKeyMaterial: SymmetricKey(data: keyData), salt: Data(),
                                   info: Data(label.utf8), outputByteCount: 16)
        }
        self.urlString = url
        self.publicKey = publicKey
        self.privateKey = privateKey
        advertisingToken = derive("advertisingContext").withUnsafeBytes { Data($0) }
        nameKey = derive("encryptionKey")
        authKey = derive("authKey")
    }

    static func sender() -> AQQRPairing {
        let key = P256.Signing.PrivateKey()
        // Two zero bytes followed by a compressed SEC1 point. Use the actual Y parity.
        let point = key.publicKey.x963Representation
        let bytes = Data([0, 0, 2 | (point[64] & 1)]) + point[1..<33]
        let nonce = Data.randomData(length: 3).urlSafeBase64EncodedString()
        let url = "https://quickshare.google/qrcode?r=\(nonce)#key=\(bytes.urlSafeBase64EncodedString())"
        return AQQRPairing(url: url, keyData: bytes, publicKey: key.publicKey, privateKey: key)
    }

    static func receiver(scanned: String) -> AQQRPairing? {
        // AirQuickApp targets iOS 16; the shared framework also builds for iOS 15.
        guard #available(iOS 16, macOS 13, *), scanned.utf8.count <= 512 else { return nil }
        let url = scanned.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let parts = URLComponents(string: url),
              parts.scheme == "https", parts.host == "quickshare.google",
              parts.user == nil, parts.password == nil, parts.port == nil,
              parts.percentEncodedPath == "/qrcode",
              parts.queryItems?.allSatisfy({ $0.name == "r" }) ?? true,
              let fragment = parts.percentEncodedFragment, fragment.hasPrefix("key=") else { return nil }
        let encoded = String(fragment.dropFirst(4))
        guard let bytes = Data.dataFromUrlSafeBase64(encoded), bytes.count == 35,
              bytes.urlSafeBase64EncodedString() == encoded,
              bytes.prefix(2) == Data([0, 0]), bytes[2] == 2 || bytes[2] == 3,
              let key = try? P256.Signing.PublicKey(compressedRepresentation: bytes.dropFirst(2)) else { return nil }
        return AQQRPairing(url: url, keyData: bytes, publicKey: key, privateKey: nil)
    }

    private static func matches(_ value: Data, _ expected: Data) -> Bool {
        value.count == expected.count && SymmetricKey(data: value) == SymmetricKey(data: expected)
    }

    /// Android advertises either a token with a visible name, or an encrypted name.
    /// This filters discovery only; the peer must still prove its key in the session.
    func matchedName(in endpoint: EndpointInfo) -> String? {
        for value in endpoint.qrValues {
            if Self.matches(value, advertisingToken), let name = endpoint.name {
                return AQNormalizedDeviceName(name)
            }
            guard value.count > 12 + 16,
                  let box = try? AES.GCM.SealedBox(combined: value),
                  let bytes = try? AES.GCM.open(box, using: nameKey, authenticating: advertisingToken),
                  let name = String(data: bytes, encoding: .utf8) else { continue }
            return AQNormalizedDeviceName(name)
        }
        return nil
    }

    struct Handshake {
        let data: Data
        let verify: (Data) -> Bool
    }

    /// Both proofs bind the QR exchange to this connection's raw UKEY2 token.
    func handshake(for token: Data) throws -> Handshake {
        let mac = HMAC<SHA256>.authenticationCode(for: token, using: authKey)
        let tag = Data(mac.prefix(16))
        if let privateKey {
            let signature = try privateKey.signature(for: token).rawRepresentation
            return Handshake(data: signature) { Self.matches($0, tag) }
        }
        return Handshake(data: tag) { [publicKey] proof in
            guard proof.count == 64,
                  let signature = try? P256.Signing.ECDSASignature(rawRepresentation: proof) else { return false }
            return publicKey.isValidSignature(signature, for: token)
        }
    }
}
