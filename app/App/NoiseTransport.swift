import Foundation

/// Noise セッション上のサービスフレーム層。
/// 公式 noise/envelope.py, noise/framing.py, noise/transport.py を仕様として再実装。
enum ServiceTypeValue {
    static let daemon = 0
    static let gadget = 6
}

struct HTTPHeaderField {
    var key: String
    var value: String
}

enum ServiceFrameKind {
    case response(status: Int, headers: [HTTPHeaderField], body: Data, endBody: Bool)
    case bodyChunk(data: Data, endBody: Bool)
    case reset(code: Int, reason: String)
}

struct DecryptedServiceFrame {
    var streamID: Int64
    var kind: ServiceFrameKind
}

private func encodeHeader(_ h: HTTPHeaderField) -> Data {
    var out = Data()
    if !h.key.isEmpty { out += Proto.stringField(1, h.key) }
    if !h.value.isEmpty { out += Proto.stringField(2, h.value) }
    return out
}

private func encodeAppRequest(verb: String, path: String, headers: [HTTPHeaderField], body: Data, endBody: Bool) -> Data {
    var out = Data()
    if !verb.isEmpty { out += Proto.stringField(1, verb) }
    if !path.isEmpty { out += Proto.stringField(2, path) }
    for h in headers { out += Proto.delimitedField(3, encodeHeader(h)) }
    if !body.isEmpty { out += Proto.delimitedField(4, body) }
    if endBody { out += Proto.boolField(5, true) }
    return out
}

private func encodeServiceFrame(streamID: Int64, request: Data?) -> Data {
    var out = Data()
    if streamID != 0 { out += Proto.int64Field(1, streamID) }
    if let request { out += Proto.delimitedField(2, request) }
    return out
}

private func encodeServiceFrame(streamID: Int64, bodyChunk: (data: Data, endBody: Bool)) -> Data {
    var chunk = Data()
    if !bodyChunk.data.isEmpty { chunk += Proto.delimitedField(1, bodyChunk.data) }
    if bodyChunk.endBody { chunk += Proto.boolField(2, true) }
    var out = Data()
    if streamID != 0 { out += Proto.int64Field(1, streamID) }
    out += Proto.delimitedField(4, chunk)
    return out
}

private func encodeServiceRequest(service: Int, payload: Data) -> Data {
    var out = Data()
    if service != ServiceTypeValue.daemon { out += Proto.varintField(1, UInt64(service)) }
    if !payload.isEmpty { out += Proto.delimitedField(2, payload) }
    return out
}

private func decodeServiceResponse(_ data: Data) -> Data? {
    var reader = ProtoReader(data)
    var payload: Data?
    while let f = reader.next() {
        if f.field == 1, f.wire == 2 { payload = f.bytes }
    }
    return payload
}

private func decodeHeader(_ data: Data) -> HTTPHeaderField {
    var reader = ProtoReader(data)
    var h = HTTPHeaderField(key: "", value: "")
    while let f = reader.next() {
        if f.field == 1 { h.key = String(data: f.bytes, encoding: .utf8) ?? "" }
        if f.field == 2 { h.value = String(data: f.bytes, encoding: .utf8) ?? "" }
    }
    return h
}

private func decodeServiceFrame(_ data: Data) -> DecryptedServiceFrame? {
    var reader = ProtoReader(data)
    var streamID: Int64 = 0
    var kind: ServiceFrameKind?
    while let f = reader.next() {
        switch (f.field, f.wire) {
        case (1, 0):
            streamID = Int64(bitPattern: f.varint)
        case (3, 2):
            var r = ProtoReader(f.bytes)
            var status = 0
            var headers: [HTTPHeaderField] = []
            var body = Data()
            var endBody = false
            while let sf = r.next() {
                switch (sf.field, sf.wire) {
                case (1, 0): status = Int(sf.varint)
                case (2, 2): headers.append(decodeHeader(sf.bytes))
                case (3, 2): body = sf.bytes
                case (4, 0): endBody = sf.varint != 0
                default: break
                }
            }
            kind = .response(status: status, headers: headers, body: body, endBody: endBody)
        case (4, 2):
            var r = ProtoReader(f.bytes)
            var chunkData = Data()
            var endBody = false
            while let sf = r.next() {
                if sf.field == 1 { chunkData = sf.bytes }
                if sf.field == 2 { endBody = sf.varint != 0 }
            }
            kind = .bodyChunk(data: chunkData, endBody: endBody)
        case (5, 2):
            var r = ProtoReader(f.bytes)
            var code = 0
            var reason = ""
            while let sf = r.next() {
                if sf.field == 1 { code = Int(sf.varint) }
                if sf.field == 2 { reason = String(data: sf.bytes, encoding: .utf8) ?? "" }
            }
            kind = .reset(code: code, reason: reason)
        default:
            break
        }
    }
    guard let kind else { return nil }
    return DecryptedServiceFrame(streamID: streamID, kind: kind)
}

// MARK: - Noise フレーム (チャンク分割)

private let maxChunkPayload = 65489

private func encodeNoiseFrame(chunkID: Int64, index: Int, total: Int, payload: Data) -> Data {
    var out = Data()
    if chunkID != 0 { out += Proto.int64Field(1, chunkID) }
    if index != 0 { out += Proto.varintField(2, UInt64(index)) }
    if total != 0 { out += Proto.varintField(3, UInt64(total)) }
    if !payload.isEmpty { out += Proto.delimitedField(4, payload) }
    return out
}

private func encodeNoiseFrames(_ data: Data) -> [Data] {
    let chunkID = Int64(bitPattern: UInt64.random(in: 0...UInt64.max))
    if data.isEmpty {
        return [encodeNoiseFrame(chunkID: chunkID, index: 0, total: 1, payload: Data())]
    }
    let total = (data.count + maxChunkPayload - 1) / maxChunkPayload
    return (0..<total).map { i in
        let start = i * maxChunkPayload
        let end = min(start + maxChunkPayload, data.count)
        return encodeNoiseFrame(chunkID: chunkID, index: i, total: total, payload: data.subdata(in: start..<end))
    }
}

private final class NoiseFrameAssembler {
    private var pending: [Int64: (total: Int, chunks: [Int: Data])] = [:]

    func feed(_ frameBytes: Data) -> Data? {
        var reader = ProtoReader(frameBytes)
        var chunkID: Int64 = 0
        var index = 0
        var total = 1
        var payload = Data()
        while let f = reader.next() {
            switch (f.field, f.wire) {
            case (1, 0): chunkID = Int64(bitPattern: f.varint)
            case (2, 0): index = Int(f.varint)
            case (3, 0): total = Int(f.varint)
            case (4, 2): payload = f.bytes
            default: break
            }
        }
        guard total >= 1, index < total else { return nil }
        var entry = pending[chunkID] ?? (total: total, chunks: [:])
        guard entry.total == total else { return nil }
        entry.chunks[index] = payload
        if entry.chunks.count < total {
            pending[chunkID] = entry
            return nil
        }
        pending.removeValue(forKey: chunkID)
        var out = Data()
        for i in 0..<total { out += entry.chunks[i] ?? Data() }
        return out
    }
}

// MARK: - Transport

final class NoiseTransport {
    private let sendCipher: NoiseCipherState
    private let receiveCipher: NoiseCipherState
    private var nextStreamID: Int64 = 1
    private let assembler = NoiseFrameAssembler()

    init(send: NoiseCipherState, receive: NoiseCipherState) {
        sendCipher = send
        receiveCipher = receive
    }

    /// 完結した HTTP リクエストを送る。戻り値は (streamID, WebSocket へ送る暗号文フレーム列)。
    func encryptHTTPRequest(verb: String, path: String, body: Data, service: Int, headers: [HTTPHeaderField]) throws -> (streamID: Int64, frames: [Data]) {
        let streamID = nextStreamID
        nextStreamID += 1
        let request = encodeAppRequest(verb: verb, path: path, headers: headers, body: body, endBody: true)
        let frame = encodeServiceFrame(streamID: streamID, request: request)
        return (streamID, try encryptServiceFrame(frame, service: service))
    }

    /// ストリーミング開始 (end_body=false のリクエスト)。
    func startStreamRequest(verb: String, path: String, service: Int, headers: [HTTPHeaderField]) throws -> (streamID: Int64, frames: [Data]) {
        let streamID = nextStreamID
        nextStreamID += 1
        let request = encodeAppRequest(verb: verb, path: path, headers: headers, body: Data(), endBody: false)
        let frame = encodeServiceFrame(streamID: streamID, request: request)
        return (streamID, try encryptServiceFrame(frame, service: service))
    }

    func encryptBodyChunk(streamID: Int64, data: Data, service: Int, endBody: Bool) throws -> [Data] {
        let frame = encodeServiceFrame(streamID: streamID, bodyChunk: (data, endBody))
        return try encryptServiceFrame(frame, service: service)
    }

    private func encryptServiceFrame(_ frame: Data, service: Int) throws -> [Data] {
        let requestBytes = encodeServiceRequest(service: service, payload: frame)
        return try encodeNoiseFrames(requestBytes).map {
            try sendCipher.encrypt(ad: Data(), plaintext: $0)
        }
    }

    /// 受信した暗号文1フレームを復号する。再組み立て中なら nil。
    func decryptFrame(_ ciphertext: Data) throws -> DecryptedServiceFrame? {
        let plain = try receiveCipher.decrypt(ad: Data(), ciphertext: ciphertext)
        guard let reassembled = assembler.feed(plain) else { return nil }
        guard let payload = decodeServiceResponse(reassembled), !payload.isEmpty else { return nil }
        return decodeServiceFrame(payload)
    }
}
