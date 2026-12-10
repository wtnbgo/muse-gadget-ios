import Foundation

/// 最小限の protobuf ワイヤ形式ヘルパー (公式 _proto.py 相当の必要部分)。
enum Proto {
    static func varint(_ value: UInt64) -> Data {
        var v = value
        var out = Data()
        repeat {
            var byte = UInt8(v & 0x7f)
            v >>= 7
            if v != 0 { byte |= 0x80 }
            out.append(byte)
        } while v != 0
        return out
    }

    static func key(field: Int, wire: Int) -> Data {
        varint(UInt64(field << 3 | wire))
    }

    static func varintField(_ field: Int, _ value: UInt64) -> Data {
        key(field: field, wire: 0) + varint(value)
    }

    /// int64 は負数も 64bit 二の補数として varint 化する (protobuf 準拠)。
    static func int64Field(_ field: Int, _ value: Int64) -> Data {
        varintField(field, UInt64(bitPattern: value))
    }

    static func delimitedField(_ field: Int, _ payload: Data) -> Data {
        key(field: field, wire: 2) + varint(UInt64(payload.count)) + payload
    }

    static func stringField(_ field: Int, _ value: String) -> Data {
        delimitedField(field, Data(value.utf8))
    }

    static func boolField(_ field: Int, _ value: Bool) -> Data {
        varintField(field, value ? 1 : 0)
    }
}

struct ProtoReader {
    private let data: Data
    private var offset: Int = 0

    init(_ data: Data) { self.data = data }

    var atEnd: Bool { offset >= data.count }

    mutating func readVarint() -> UInt64? {
        var result: UInt64 = 0
        var shift: UInt64 = 0
        while offset < data.count {
            let byte = data[offset]
            offset += 1
            result |= UInt64(byte & 0x7f) << shift
            if byte & 0x80 == 0 { return result }
            shift += 7
            if shift >= 64 { return nil }
        }
        return nil
    }

    /// 次のフィールドを読む。wire type 0 は varint 値、2 は区切りデータ。
    mutating func next() -> (field: Int, wire: Int, varint: UInt64, bytes: Data)? {
        guard let key = readVarint() else { return nil }
        let field = Int(key >> 3)
        let wire = Int(key & 0x7)
        switch wire {
        case 0:
            guard let v = readVarint() else { return nil }
            return (field, wire, v, Data())
        case 2:
            guard let len = readVarint(), offset + Int(len) <= data.count else { return nil }
            let bytes = data.subdata(in: offset..<offset + Int(len))
            offset += Int(len)
            return (field, wire, 0, bytes)
        case 5:
            guard offset + 4 <= data.count else { return nil }
            let bytes = data.subdata(in: offset..<offset + 4)
            offset += 4
            return (field, wire, 0, bytes)
        case 1:
            guard offset + 8 <= data.count else { return nil }
            let bytes = data.subdata(in: offset..<offset + 8)
            offset += 8
            return (field, wire, 0, bytes)
        default:
            return nil
        }
    }
}
