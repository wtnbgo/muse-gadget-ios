import CryptoKit
import Foundation

/// Noise XX (Noise_XX_25519_AESGCM_SHA256) の initiator 実装。
/// 公式 linux/src/musegadget/noise/noise_xx.py を仕様として再実装。
/// 注意: nonce の IV は 0x00000000 || nonce を **big-endian** で並べる
/// (公式実装がそうなっており、標準 Noise の little-endian とは違う)。
enum NoiseError: Error {
    case invalidMessage
    case decryptFailed
    case badState
}

private func hmacSHA256(key: Data, data: Data) -> Data {
    Data(HMAC<SHA256>.authenticationCode(for: data, using: SymmetricKey(data: key)))
}

/// Noise 式 HKDF (2出力)。
private func noiseHKDF(chainingKey: Data, ikm: Data) -> (Data, Data) {
    let temp = hmacSHA256(key: chainingKey, data: ikm)
    let out1 = hmacSHA256(key: temp, data: Data([0x01]))
    var second = out1
    second.append(0x02)
    let out2 = hmacSHA256(key: temp, data: second)
    return (out1, out2)
}

final class NoiseCipherState {
    private var key: Data?
    private var nonce: UInt64 = 0

    func initializeKey(_ key: Data) {
        precondition(key.count == 32)
        self.key = key
        nonce = 0
    }

    var hasKey: Bool { key != nil }

    private func nextNonceIV() -> Data {
        var iv = Data(count: 4)
        for i in (0..<8).reversed() {
            iv.append(UInt8((nonce >> UInt64(i * 8)) & 0xff))
        }
        nonce += 1
        return iv
    }

    func encrypt(ad: Data, plaintext: Data) throws -> Data {
        guard let key else { return plaintext }
        let nonceData = nextNonceIV()
        let box = try AES.GCM.seal(
            plaintext, using: SymmetricKey(data: key),
            nonce: AES.GCM.Nonce(data: nonceData), authenticating: ad)
        var out = box.ciphertext
        out.append(box.tag)
        return out
    }

    func decrypt(ad: Data, ciphertext: Data) throws -> Data {
        guard let key else { return ciphertext }
        guard ciphertext.count >= 16 else { throw NoiseError.decryptFailed }
        let nonceData = nextNonceIV()
        let ct = ciphertext.prefix(ciphertext.count - 16)
        let tag = ciphertext.suffix(16)
        let box = try AES.GCM.SealedBox(
            nonce: AES.GCM.Nonce(data: nonceData), ciphertext: ct, tag: tag)
        do {
            return try AES.GCM.open(box, using: SymmetricKey(data: key), authenticating: ad)
        } catch {
            throw NoiseError.decryptFailed
        }
    }
}

private final class SymmetricState {
    private var ck = Data(count: 32)
    private var h = Data(count: 32)
    private var cipher = NoiseCipherState()

    func initialize() {
        let name = Data("Noise_XX_25519_AESGCM_SHA256".utf8)
        var padded = Data(count: 32)
        padded.replaceSubrange(0..<name.count, with: name)
        h = padded
        ck = padded
        mixHash(Data())
    }

    func mixHash(_ data: Data) {
        var input = h
        input.append(data)
        h = Data(SHA256.hash(data: input))
    }

    func mixKey(_ ikm: Data) {
        let (newCK, tempK) = noiseHKDF(chainingKey: ck, ikm: ikm)
        ck = newCK
        cipher = NoiseCipherState()
        cipher.initializeKey(tempK)
    }

    func encryptAndHash(_ plaintext: Data) throws -> Data {
        let ct = try cipher.encrypt(ad: h, plaintext: plaintext)
        mixHash(ct)
        return ct
    }

    func decryptAndHash(_ ciphertext: Data) throws -> Data {
        let pt = try cipher.decrypt(ad: h, ciphertext: ciphertext)
        mixHash(ciphertext)
        return pt
    }

    func split() -> (NoiseCipherState, NoiseCipherState) {
        let (k1, k2) = noiseHKDF(chainingKey: ck, ikm: Data())
        let c1 = NoiseCipherState()
        c1.initializeKey(k1)
        let c2 = NoiseCipherState()
        c2.initializeKey(k2)
        return (c1, c2)
    }

    var handshakeHash: Data { h }
}

/// Noise XX の initiator 側ハンドシェイク。
final class NoiseXXInitiator {
    private let ss = SymmetricState()
    private var e: Curve25519.KeyAgreement.PrivateKey?
    private var s: Curve25519.KeyAgreement.PrivateKey?
    private var re: Data?
    private var rs: Data?
    private var phase = 0  // 0 created, 1 initialized, 2 msg1 sent, 3 msg2 read, 4 msg3 sent

    func initialize() {
        precondition(phase == 0)
        ss.initialize()
        phase = 1
    }

    func writeMessage1() -> Data {
        precondition(phase == 1)
        let ephemeral = Curve25519.KeyAgreement.PrivateKey()
        e = ephemeral
        let pub = ephemeral.publicKey.rawRepresentation
        ss.mixHash(pub)
        _ = try! ss.encryptAndHash(Data())
        phase = 2
        return pub
    }

    @discardableResult
    func readMessage2(_ msg: Data) throws -> Data {
        guard phase == 2, msg.count >= 32 + 48 + 16, let e else { throw NoiseError.badState }
        var offset = 0
        let remoteE = msg.subdata(in: offset..<offset + 32)
        offset += 32
        re = remoteE
        ss.mixHash(remoteE)

        let ee = try dh(privateKey: e, peerPublic: remoteE)
        ss.mixKey(ee)

        let encS = msg.subdata(in: offset..<offset + 48)
        offset += 48
        let remoteS = try ss.decryptAndHash(encS)
        rs = remoteS

        let es = try dh(privateKey: e, peerPublic: remoteS)
        ss.mixKey(es)

        let payload = try ss.decryptAndHash(msg.subdata(in: offset..<msg.count))
        phase = 3
        return payload
    }

    func writeMessage3() throws -> Data {
        guard phase == 3, let re else { throw NoiseError.badState }
        let staticKey = Curve25519.KeyAgreement.PrivateKey()
        s = staticKey
        let encS = try ss.encryptAndHash(staticKey.publicKey.rawRepresentation)
        let se = try dh(privateKey: staticKey, peerPublic: re)
        ss.mixKey(se)
        let encPayload = try ss.encryptAndHash(Data())
        phase = 4
        return encS + encPayload
    }

    /// (送信, 受信) の CipherState を返す。
    func split() -> (send: NoiseCipherState, receive: NoiseCipherState) {
        precondition(phase == 4)
        let (c1, c2) = ss.split()
        return (c1, c2)
    }

    var remoteStaticPublicKey: Data? { rs }
    var handshakeHash: Data { ss.handshakeHash }

    private func dh(privateKey: Curve25519.KeyAgreement.PrivateKey, peerPublic: Data) throws -> Data {
        let peer = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: peerPublic)
        let secret = try privateKey.sharedSecretFromKeyAgreement(with: peer)
        let bytes = secret.withUnsafeBytes { Data($0) }
        guard bytes != Data(count: 32) else { throw NoiseError.invalidMessage }
        return bytes
    }
}
