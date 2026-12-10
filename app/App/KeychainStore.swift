import Foundation
import Security

/// SDK トークンとペアリング資格情報を Keychain (generic password) に置く。
/// 初期の PoC では UserDefaults に置いていたので、読み出し時に移行する
/// (移行したら旧値は消す。診断で prefs を吸い出しても資格情報は出てこない)。
enum KeychainStore {
    private static let service = Bundle.main.bundleIdentifier ?? "musegadgetse2"

    static func set(_ data: Data, account: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        let attributes: [String: Any] = [kSecValueData as String: data]
        if SecItemUpdate(query as CFDictionary, attributes as CFDictionary) == errSecItemNotFound {
            var add = query
            add[kSecValueData as String] = data
            SecItemAdd(add as CFDictionary, nil)
        }
    }

    static func get(account: String) -> Data? {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        query[kSecReturnData as String] = true
        var result: AnyObject?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess else { return nil }
        return result as? Data
    }

    /// UserDefaults の Data 旧値があれば Keychain へ移して旧値を消し、
    /// 現在の値 (移行後の Keychain 値を含む) を返す。
    static func migrateData(userDefaultsKey: String, account: String) -> Data? {
        if let existing = get(account: account) {
            UserDefaults.standard.removeObject(forKey: userDefaultsKey)
            return existing
        }
        guard let old = UserDefaults.standard.data(forKey: userDefaultsKey) else { return nil }
        set(old, account: account)
        UserDefaults.standard.removeObject(forKey: userDefaultsKey)
        return old
    }

    /// UserDefaults の String 旧値があれば Keychain へ移す (トークン用)。
    static func migrateString(userDefaultsKey: String, account: String) -> String? {
        if let existing = get(account: account) {
            UserDefaults.standard.removeObject(forKey: userDefaultsKey)
            return String(data: existing, encoding: .utf8)
        }
        guard let old = UserDefaults.standard.string(forKey: userDefaultsKey) else { return nil }
        set(Data(old.utf8), account: account)
        UserDefaults.standard.removeObject(forKey: userDefaultsKey)
        return old
    }
}
