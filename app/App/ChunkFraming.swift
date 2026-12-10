import Foundation

/// BLE セットアップメッセージのチャンク分割 (公式 ble_framing.py と同じ形式)。
/// フレーム: 0xFE, chunk index, total chunks, fragment...
/// 0xFE で始まらないパケットは分割されていない完全なメッセージ。
enum ChunkFraming {
    static let magic: UInt8 = 0xFE
    static let headerBytes = 3
    static let maxPacketBytes = 160
    static let maxChunks = 255
    static let maxMessageBytes = 8192

    static func encode(_ data: Data, mtu: Int) -> [Data] {
        let notifyMax = min(mtu > 3 ? mtu - 3 : 20, maxPacketBytes)
        let usable = max(notifyMax - headerBytes, 1)
        var fragments: [Data] = []
        var i = 0
        if data.isEmpty {
            fragments = [Data()]
        } else {
            while i < data.count {
                fragments.append(data.subdata(in: i..<min(i + usable, data.count)))
                i += usable
            }
        }
        precondition(fragments.count <= maxChunks)
        return fragments.enumerated().map { index, frag in
            var packet = Data([magic, UInt8(index), UInt8(fragments.count)])
            packet.append(frag)
            return packet
        }
    }
}

/// 順番どおりに届くチャンクの再組み立て。公式 ChunkAssembler と同じ規則。
final class ChunkAssembler {
    private var buffer = Data()
    private var total = 0
    private var next = 0

    func reset() {
        buffer = Data()
        total = 0
        next = 0
    }

    /// 完全なメッセージが揃ったらそれを返す。
    func feed(_ packet: Data) -> Data? {
        guard packet.count >= ChunkFraming.headerBytes, packet[0] == ChunkFraming.magic else {
            return packet
        }
        let index = Int(packet[1])
        let totalChunks = Int(packet[2])
        let fragment = packet.subdata(in: ChunkFraming.headerBytes..<packet.count)
        if totalChunks == 0 {
            reset()
            return nil
        }
        if index == 0 || totalChunks != total {
            reset()
            total = totalChunks
        }
        guard index == next, index < total else {
            reset()
            return nil
        }
        guard buffer.count + fragment.count <= ChunkFraming.maxMessageBytes else {
            reset()
            return nil
        }
        buffer.append(fragment)
        next = index + 1
        guard next >= total else { return nil }
        let message = buffer
        reset()
        return message
    }
}
