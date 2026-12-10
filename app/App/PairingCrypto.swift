import CryptoKit
import Foundation

/// Muse Gadget BLE pairing v5 (community mode) の暗号まわり。
/// 仕様の正: 公式 SDK linux/src/musegadget/pairing.py と
/// linux/tests/vectors/link_pairing_v5.json (合成テストベクタ)。
/// ここは書き写しではなく、仕様を読んで Swift/CryptoKit で再実装したもの。
enum PairingCrypto {
    static let recordLabel = "hatch-link ble setup v1"
    static let sessionIDLabel = Data("hatch-link session id v1".utf8)
    static let suite = "p256-hkdf-sha256-aes-gcm-v1"
    static let model = "hatch_link"

    enum Direction {
        case toDevice   // mobile -> device (受信側で復号)
        case toMobile   // device -> mobile (送信側で暗号化)

        var byte: UInt8 { self == .toDevice ? 0 : 1 }
        var arrow: String { self == .toDevice ? "m2d" : "d2m" }
    }

    struct SessionKeys {
        /// mobile -> device のレコード復号鍵
        var mobileTxKey: Data
        /// device -> mobile のレコード暗号化鍵
        var mobileRxKey: Data
        /// 16 bytes
        var sessionID: Data
        var sessionIDB64: String { base64URLEncode(sessionID) }
    }

    // MARK: - base64url

    static func base64URLEncode(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    static func base64URLDecode(_ text: String) -> Data? {
        var t = text.replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        t += String(repeating: "=", count: (4 - t.count % 4) % 4)
        return Data(base64Encoded: t)
    }

    // MARK: - HKDF (RFC 5869, SHA-256)

    private static func hkdfExtract(salt: Data, ikm: Data) -> Data {
        Data(HMAC<SHA256>.authenticationCode(for: ikm, using: SymmetricKey(data: salt)))
    }

    private static func hkdfExpand(prk: Data, info: Data, length: Int) -> Data {
        var out = Data()
        var t = Data()
        var counter: UInt8 = 1
        let key = SymmetricKey(data: prk)
        while out.count < length {
            var block = t
            block.append(info)
            block.append(counter)
            t = Data(HMAC<SHA256>.authenticationCode(for: block, using: key))
            out.append(t)
            counter &+= 1
        }
        return Data(out.prefix(length))
    }

    static func hkdf(ikm: Data, salt: Data, info: Data, length: Int) -> Data {
        hkdfExpand(prk: hkdfExtract(salt: salt, ikm: ikm), info: info, length: length)
    }

    // MARK: - Transcript

    /// Canonical v5 transcript。本文の SHA-256 が transcript_hash。
    static func buildTranscript(
        community: Bool,
        authEpoch: Int,
        policy: String,
        deviceID: String,
        nodeID: String,
        mac: String,
        firmwareVersion: String,
        mobilePubB64: String,
        devicePubB64: String,
        mobileNonceB64: String,
        deviceNonceB64: String
    ) -> String {
        let button = policy == "confirm_press"
        return [
            "hatch-link-pairing-v5",
            "version=5",
            "initiator_role=mobile",
            "responder_role=link",
            "device_id=\(deviceID)",
            "node_id=\(nodeID)",
            "mac=\(mac)",
            "model=\(model)",
            "firmware_version=\(firmwareVersion)",
            "selected_cipher_suite=\(suite)",
            "pairing_auth=\(community ? "none" : "fleet_ecdsa_p256_v1")",
            "pairing_auth_epoch=\(authEpoch)",
            "pairing_policy=\(policy)",
            "confirm_timeout_seconds=\(button ? 60 : 0)",
            "mobile_pub=\(mobilePubB64)",
            "device_pub=\(devicePubB64)",
            "mobile_nonce=\(mobileNonceB64)",
            "device_nonce=\(deviceNonceB64)",
        ].joined(separator: "\n")
    }

    // MARK: - Key schedule

    static func deriveSessionKeys(
        ecdhSecret: Data,
        mobileNonce: Data,
        deviceNonce: Data,
        transcriptHash: Data
    ) -> SessionKeys {
        var saltInput = Data()
        saltInput.append(mobileNonce)
        saltInput.append(deviceNonce)
        saltInput.append(transcriptHash)
        let salt = Data(SHA256.hash(data: saltInput))

        let sessionSecret = hkdf(
            ikm: ecdhSecret, salt: salt, info: Data(recordLabel.utf8), length: 32)
        let tx = hkdfExpand(prk: sessionSecret, info: Data("mobile->device".utf8), length: 32)
        let rx = hkdfExpand(prk: sessionSecret, info: Data("device->mobile".utf8), length: 32)

        var idInput = sessionIDLabel
        idInput.append(transcriptHash)
        idInput.append(ecdhSecret)
        let sessionID = Data(SHA256.hash(data: idInput).prefix(16))

        return SessionKeys(mobileTxKey: tx, mobileRxKey: rx, sessionID: sessionID)
    }

    // MARK: - Records (AES-256-GCM)

    static func recordNonce(direction: Direction, counter: UInt64) -> Data {
        var nonce = Data([direction.byte, 0, 0, 0])
        for i in (0..<8).reversed() {
            nonce.append(UInt8((counter >> UInt64(i * 8)) & 0xff))
        }
        return nonce
    }

    static func recordAAD(sessionIDB64: String, direction: Direction, counter: UInt64) -> Data {
        Data("\(recordLabel)|\(sessionIDB64)|\(direction.arrow)|\(counter)".utf8)
    }

    /// 暗号化。戻り値は (ciphertext, tag)。
    static func sealRecord(
        key: Data, direction: Direction, counter: UInt64,
        sessionIDB64: String, plaintext: Data
    ) throws -> (ciphertext: Data, tag: Data) {
        let nonce = try AES.GCM.Nonce(data: recordNonce(direction: direction, counter: counter))
        let box = try AES.GCM.seal(
            plaintext, using: SymmetricKey(data: key), nonce: nonce,
            authenticating: recordAAD(sessionIDB64: sessionIDB64, direction: direction, counter: counter))
        return (box.ciphertext, box.tag)
    }

    /// 復号。
    static func openRecord(
        key: Data, direction: Direction, counter: UInt64,
        sessionIDB64: String, ciphertext: Data, tag: Data
    ) throws -> Data {
        let nonce = try AES.GCM.Nonce(data: recordNonce(direction: direction, counter: counter))
        let box = try AES.GCM.SealedBox(
            nonce: nonce, ciphertext: ciphertext, tag: tag)
        return try AES.GCM.open(
            box, using: SymmetricKey(data: key),
            authenticating: recordAAD(sessionIDB64: sessionIDB64, direction: direction, counter: counter))
    }

    // MARK: - P-256 helpers

    /// 未圧縮点 (0x04 || X || Y, 65 bytes) の Data から公開鍵を作る。
    static func publicKey(fromUncompressed data: Data) throws -> P256.KeyAgreement.PublicKey {
        try P256.KeyAgreement.PublicKey(x963Representation: data)
    }

    static func uncompressed(_ key: P256.KeyAgreement.PublicKey) -> Data {
        key.x963Representation
    }

    /// ECDH 共有秘密 (X 座標 32 bytes)。
    static func sharedSecret(
        privateKey: P256.KeyAgreement.PrivateKey,
        peerPublicKey: P256.KeyAgreement.PublicKey
    ) throws -> Data {
        let secret = try privateKey.sharedSecretFromKeyAgreement(with: peerPublicKey)
        return secret.withUnsafeBytes { Data($0) }
    }
}
