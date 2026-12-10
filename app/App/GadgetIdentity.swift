import Foundation

/// ガジェットの恒常的な identity。公式 identity.py と同じ考え方:
/// ランダムなローカル MAC を1回生成して保存し、そこから各 ID を導く。
struct GadgetIdentity {
    var mac: String            // "aa:bb:cc:dd:ee:ff" (小文字)
    var firmwareVersion: String = "1.0.0"

    var deviceID: String { "hatch-link:" + mac }
    var nodeID: String { "homelink-" + mac.replacingOccurrences(of: ":", with: "").suffix(6) }
    /// BLE アドバタイズ名: MuseGadget + 末尾6桁 (大文字)
    var advertiseName: String { "MuseGadget" + mac.replacingOccurrences(of: ":", with: "").suffix(6).uppercased() }

    private static let macKey = "gadgetMAC"

    static func loadOrCreate(defaults: UserDefaults = .standard) -> GadgetIdentity {
        if let mac = defaults.string(forKey: macKey) {
            return GadgetIdentity(mac: mac)
        }
        var bytes = [UInt8](repeating: 0, count: 6)
        for i in bytes.indices { bytes[i] = UInt8.random(in: 0...255) }
        bytes[0] = (bytes[0] & 0xFE) | 0x02  // locally administered, unicast
        let mac = bytes.map { String(format: "%02x", $0) }.joined(separator: ":")
        defaults.set(mac, forKey: macKey)
        return GadgetIdentity(mac: mac)
    }
}
