import CryptoKit
import Foundation

/// ペアリング v5 (community, confirm_app) のデバイス側状態機械。
/// 公式 linux/src/musegadget/pairing.py の PairingSession を仕様として再実装。
final class PairingSession {
    enum State {
        case idle
        case waitClientFinished
        case ready
        case provisioning
    }

    enum PairingError: Error {
        case invalidHello
        case decrypt

        var status: String {
            switch self {
            case .invalidHello: return "error_pairing_invalid_hello"
            case .decrypt: return "error_pairing_decrypt"
            }
        }
    }

    struct Credentials {
        var accessToken: String
        var refreshToken: String
        var username: String
        var apiURL: String
        var apiURLv2: String
        var noiseHost: String
    }

    private let identity: GadgetIdentity
    private let sdkToken: String

    private(set) var state: State = .idle
    private var generation = 0
    private var deadline: Date?

    private var rxKey: Data?   // mobile -> device の復号鍵 (= mobile_tx)
    private var txKey: Data?   // device -> mobile の暗号化鍵 (= mobile_rx)
    private var sessionIDB64 = ""
    private var rxCounter: UInt64 = 0
    private var txCounter: UInt64 = 0

    private static let clientFinishedTimeout: TimeInterval = 60
    private static let confirmedTimeout: TimeInterval = 120
    private static let provisioningTimeout: TimeInterval = 120

    init(identity: GadgetIdentity, sdkToken: String) {
        self.identity = identity
        self.sdkToken = sdkToken
    }

    var confirmed: Bool { state == .ready || state == .provisioning }

    func deviceInfo() -> [String: Any] {
        [
            "device_id": identity.deviceID,
            "mac": identity.mac,
            "model": PairingCrypto.model,
            "pairing_protocol": 5,
            "pairing_auth": "none",
            "pairing_auth_epoch": 0,
            "pairing_policy": "confirm_app",
        ]
    }

    func reset() {
        generation &+= 1
        clear()
    }

    private func clear() {
        state = .idle
        deadline = nil
        rxKey = nil
        txKey = nil
        sessionIDB64 = ""
        rxCounter = 0
        txCounter = 0
    }

    @discardableResult
    private func expireIfNeeded() -> Bool {
        guard state != .idle, let deadline, Date() > deadline else { return false }
        clear()
        return true
    }

    // MARK: - Hello

    /// pairing_client_hello を処理し pairing_ready を返す。
    func handleHello(_ message: [String: Any]) throws -> [String: Any] {
        let version = message["version"] as? NSNumber
        guard version?.doubleValue == 5,
              message["pairing_auth"] as? String == "none",
              message["pairing_policy"] as? String == "confirm_app"
        else { throw PairingError.invalidHello }

        reset()
        guard let mobilePubB64 = message["mobile_pub"] as? String,
              let mobileNonceB64 = message["mobile_nonce"] as? String,
              let mobilePub = PairingCrypto.base64URLDecode(mobilePubB64),
              let mobileNonce = PairingCrypto.base64URLDecode(mobileNonceB64),
              mobilePub.count == 65, mobilePub.first == 0x04, mobileNonce.count == 16,
              let peer = try? PairingCrypto.publicKey(fromUncompressed: mobilePub)
        else { throw PairingError.invalidHello }

        let deviceKey = P256.KeyAgreement.PrivateKey()
        let devicePub = PairingCrypto.uncompressed(deviceKey.publicKey)
        var deviceNonce = Data(count: 16)
        deviceNonce.withUnsafeMutableBytes {
            _ = SecRandomCopyBytes(kSecRandomDefault, 16, $0.baseAddress!)
        }

        let transcript = PairingCrypto.buildTranscript(
            community: true, authEpoch: 0, policy: "confirm_app",
            deviceID: identity.deviceID, nodeID: identity.nodeID, mac: identity.mac,
            firmwareVersion: identity.firmwareVersion,
            mobilePubB64: mobilePubB64,
            devicePubB64: PairingCrypto.base64URLEncode(devicePub),
            mobileNonceB64: mobileNonceB64,
            deviceNonceB64: PairingCrypto.base64URLEncode(deviceNonce))
        let transcriptHash = Data(SHA256.hash(data: Data(transcript.utf8)))

        guard let secret = try? PairingCrypto.sharedSecret(privateKey: deviceKey, peerPublicKey: peer)
        else { throw PairingError.invalidHello }

        let keys = PairingCrypto.deriveSessionKeys(
            ecdhSecret: secret, mobileNonce: mobileNonce,
            deviceNonce: deviceNonce, transcriptHash: transcriptHash)
        rxKey = keys.mobileTxKey
        txKey = keys.mobileRxKey
        sessionIDB64 = keys.sessionIDB64
        rxCounter = 0
        txCounter = 0
        state = .waitClientFinished
        deadline = Date().addingTimeInterval(Self.clientFinishedTimeout)

        return [
            "type": "pairing_ready",
            "version": 5,
            "device_id": identity.deviceID,
            "node_id": identity.nodeID,
            "mac": identity.mac,
            "model": PairingCrypto.model,
            "firmware_version": identity.firmwareVersion,
            "pairing_auth": "none",
            "pairing_auth_epoch": 0,
            "pairing_policy": "confirm_app",
            "device_pub": PairingCrypto.base64URLEncode(devicePub),
            "device_nonce": PairingCrypto.base64URLEncode(deviceNonce),
            "transcript_hash": PairingCrypto.base64URLEncode(transcriptHash),
            "session_id": sessionIDB64,
        ]
    }

    // MARK: - Records

    /// pairing_encrypted エンベロープを開く。失敗したらセッションを破棄する。
    func decrypt(envelope: [String: Any]) throws -> String {
        func fail(_ reason: String) -> PairingError {
            GadgetLog.shared.add("復号チェック失敗: \(reason)")
            reset()
            return PairingError.decrypt
        }
        if expireIfNeeded() || state == .idle { throw fail("セッションなし/期限切れ") }
        guard let key = rxKey else { throw fail("鍵なし") }
        guard envelope["session_id"] as? String == sessionIDB64 else {
            throw fail("session_id 不一致 (受信: \(envelope["session_id"] ?? "なし"))")
        }
        guard let counterText = envelope["counter"] as? String,
              let counter = UInt64(counterText) else {
            throw fail("counter が文字列でない: \(type(of: envelope["counter"] ?? ""))")
        }
        guard counter == rxCounter else { throw fail("counter 不一致: 受信 \(counter) / 期待 \(rxCounter)") }
        guard let ctB64 = envelope["ciphertext"] as? String,
              let tagB64 = envelope["tag"] as? String,
              let ct = PairingCrypto.base64URLDecode(ctB64),
              let tag = PairingCrypto.base64URLDecode(tagB64), tag.count == 16
        else { throw fail("ciphertext/tag の形式") }
        guard let plain = try? PairingCrypto.openRecord(
                  key: key, direction: .toDevice, counter: counter,
                  sessionIDB64: sessionIDB64, ciphertext: ct, tag: tag),
              let text = String(data: plain, encoding: .utf8)
        else { throw fail("AES-GCM 検証失敗 (鍵/トランスクリプト不一致の疑い)") }
        rxCounter += 1
        return text
    }

    /// 最初のレコードが pairing_client_finished ならセッションを確定する。
    /// 成功したら generation (>0)、失敗したら 0。
    func handleClientFinished(_ command: [String: Any]) -> Int {
        let ok = command.count == 1
            && command["action"] as? String == "pairing_client_finished"
            && !expireIfNeeded()
            && state == .waitClientFinished
            && rxCounter == 1
        guard ok else {
            reset()
            return 0
        }
        generation &+= 1
        state = .ready
        deadline = Date().addingTimeInterval(Self.confirmedTimeout)
        return generation
    }

    func markProvisioning() -> Int {
        if !expireIfNeeded(), state == .ready {
            generation &+= 1
            state = .provisioning
            deadline = Date().addingTimeInterval(Self.provisioningTimeout)
        }
        return state == .provisioning ? generation : 0
    }

    func isProvisioning(generation g: Int) -> Bool {
        g != 0 && g == generation && !expireIfNeeded() && state == .provisioning
    }

    /// device -> mobile のレコードを封をする。
    func encryptJSON(_ plaintext: String, generation g: Int = 0) -> [String: Any]? {
        guard (g == 0 || g == generation), !expireIfNeeded(), state != .idle, let key = txKey,
              let sealed = try? PairingCrypto.sealRecord(
                  key: key, direction: .toMobile, counter: txCounter,
                  sessionIDB64: sessionIDB64, plaintext: Data(plaintext.utf8))
        else { return nil }
        let counter = txCounter
        txCounter += 1
        return [
            "type": "pairing_encrypted",
            "session_id": sessionIDB64,
            "counter": String(counter),
            "ciphertext": PairingCrypto.base64URLEncode(sealed.ciphertext),
            "tag": PairingCrypto.base64URLEncode(sealed.tag),
        ]
    }

    /// ステータス送信。pairing_confirmed には SDK トークンを同梱する (公式仕様)。
    func encryptStatus(_ status: String, generation g: Int = 0) -> [String: Any]? {
        var message: [String: Any] = ["type": "status", "status": status]
        if !sdkToken.isEmpty, status == "pairing_confirmed" {
            message["sdk_token"] = sdkToken
        }
        return encryptJSON(compactJSON(message), generation: g)
    }
}

/// JSON を公式の compact 形式 (区切りなし) で文字列化する。
func compactJSON(_ object: [String: Any]) -> String {
    let data = try! JSONSerialization.data(withJSONObject: object, options: [])
    return String(data: data, encoding: .utf8)!
}
