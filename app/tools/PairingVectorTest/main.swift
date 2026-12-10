import CryptoKit
import Foundation

// 公式テストベクタ link_pairing_v5.json (community_v5) で PairingCrypto を検証する。
// 使い方: swiftc -O -o /tmp/pvtest ../../App/PairingCrypto.swift main.swift && /tmp/pvtest <vector.json>

var failures = 0
func check(_ name: String, _ cond: Bool) {
    print("\(cond ? "PASS" : "FAIL") \(name)")
    if !cond { failures += 1 }
}
func hex(_ d: Data) -> String { d.map { String(format: "%02x", $0) }.joined() }
func unhex(_ s: String) -> Data {
    var d = Data()
    var i = s.startIndex
    while i < s.endIndex {
        let j = s.index(i, offsetBy: 2)
        d.append(UInt8(s[i..<j], radix: 16)!)
        i = j
    }
    return d
}

let path = CommandLine.arguments[1]
let root = try JSONSerialization.jsonObject(
    with: Data(contentsOf: URL(fileURLWithPath: path))) as! [String: Any]
let v = (root["vectors"] as! [[String: Any]])[0]
func str(_ k: String) -> String { v[k] as! String }

// 1. 鍵生成: scalar 1 / 2 から公開鍵 (未圧縮点 b64url) が一致するか
let mobilePriv = try P256.KeyAgreement.PrivateKey(rawRepresentation: unhex(str("mobile_private_scalar_hex")))
let devicePriv = try P256.KeyAgreement.PrivateKey(rawRepresentation: unhex(str("device_private_scalar_hex")))
check("mobile_pub", PairingCrypto.base64URLEncode(PairingCrypto.uncompressed(mobilePriv.publicKey)) == str("mobile_pub"))
check("device_pub", PairingCrypto.base64URLEncode(PairingCrypto.uncompressed(devicePriv.publicKey)) == str("device_pub"))

// 2. ECDH
let mobilePub = try PairingCrypto.publicKey(fromUncompressed: PairingCrypto.base64URLDecode(str("mobile_pub"))!)
let secret = try PairingCrypto.sharedSecret(privateKey: devicePriv, peerPublicKey: mobilePub)
check("ecdh_secret", hex(secret) == str("ecdh_secret_hex"))

// 3. Transcript
let transcript = PairingCrypto.buildTranscript(
    community: true, authEpoch: 0, policy: "confirm_press",
    deviceID: str("device_id"), nodeID: str("node_id"), mac: str("mac"),
    firmwareVersion: str("firmware_version"),
    mobilePubB64: str("mobile_pub"), devicePubB64: str("device_pub"),
    mobileNonceB64: str("mobile_nonce"), deviceNonceB64: str("device_nonce"))
check("transcript", transcript == str("transcript"))
let th = Data(SHA256.hash(data: Data(transcript.utf8)))
check("transcript_hash", PairingCrypto.base64URLEncode(th) == str("transcript_hash"))

// 4. 鍵スケジュール
let keys = PairingCrypto.deriveSessionKeys(
    ecdhSecret: secret,
    mobileNonce: PairingCrypto.base64URLDecode(str("mobile_nonce"))!,
    deviceNonce: PairingCrypto.base64URLDecode(str("device_nonce"))!,
    transcriptHash: th)
check("mobile_tx_key", hex(keys.mobileTxKey) == str("mobile_tx_key_hex"))
check("mobile_rx_key", hex(keys.mobileRxKey) == str("mobile_rx_key_hex"))
check("session_id", keys.sessionIDB64 == str("session_id"))

// 5. client_finished レコードの復号と再暗号化
let ct = PairingCrypto.base64URLDecode(str("client_finished_ciphertext"))!
let tag = PairingCrypto.base64URLDecode(str("client_finished_tag"))!
let plain = try PairingCrypto.openRecord(
    key: keys.mobileTxKey, direction: .toDevice, counter: 0,
    sessionIDB64: keys.sessionIDB64, ciphertext: ct, tag: tag)
check("client_finished_plaintext", String(data: plain, encoding: .utf8) == str("client_finished_plaintext"))
let resealed = try PairingCrypto.sealRecord(
    key: keys.mobileTxKey, direction: .toDevice, counter: 0,
    sessionIDB64: keys.sessionIDB64, plaintext: plain)
check("client_finished_reseal", resealed.ciphertext == ct && resealed.tag == tag)

print(failures == 0 ? "ALL PASS" : "\(failures) FAILURES")
exit(failures == 0 ? 0 : 1)
