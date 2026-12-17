import Foundation

/// 会話経由で同期したアバター画像の保存場所 (Application Support)。
/// バンドル済みスナップショットとは別に、ユーザーの現在の設定を保持する。
enum AvatarStore {
    private static let lastSyncKey = "avatarLastSyncAt"

    static var fileURL: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        return base.appendingPathComponent("avatar_synced.img")
    }

    static func data() -> Data? {
        try? Data(contentsOf: fileURL)
    }

    static func save(_ data: Data) {
        try? data.write(to: fileURL, options: .atomic)
        UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: lastSyncKey)
    }

    // MARK: - 動画バリアント (状態ごとに差し替える)

    /// アプリの状態表示に使うバリアント。
    static let usedVariants = ["working", "idle", "waking", "making_something"]

    static func videoFileURL(variant: String) -> URL {
        // working は移行前の保存名 (avatar_synced.mp4) をそのまま使う
        let name = variant == "working" ? "avatar_synced.mp4" : "avatar_synced_\(variant).mp4"
        return fileURL.deletingLastPathComponent().appendingPathComponent(name)
    }

    static func videoExists(variant: String) -> Bool {
        FileManager.default.fileExists(atPath: videoFileURL(variant: variant).path)
    }

    static func saveVideo(_ data: Data, variant: String) {
        try? data.write(to: videoFileURL(variant: variant), options: .atomic)
    }

    // MARK: - 静止画の取得元 URL (アバター変更の検知用)

    private static let lastStillURLKey = "avatarLastStillURL"

    static var lastStillURL: String? {
        get { UserDefaults.standard.string(forKey: lastStillURLKey) }
        set { UserDefaults.standard.set(newValue, forKey: lastStillURLKey) }
    }

    static var lastSync: Date? {
        let t = UserDefaults.standard.double(forKey: lastSyncKey)
        return t > 0 ? Date(timeIntervalSince1970: t) : nil
    }

    /// 同期済み画像が無い、または前回同期から24時間以上経っていたら要同期。
    static var needsSync: Bool {
        guard data() != nil, let last = lastSync else { return true }
        return Date().timeIntervalSince(last) > 24 * 3600
    }

    /// 同期した静止画・全バリアント動画・同期記録を消す (NOIMAGE に戻す)。
    /// アプリを消さずに初回状態を再現するための操作。ペアリング情報には触れない。
    static func clearAll() {
        try? FileManager.default.removeItem(at: fileURL)
        for variant in usedVariants {
            try? FileManager.default.removeItem(at: videoFileURL(variant: variant))
        }
        UserDefaults.standard.removeObject(forKey: lastSyncKey)
        UserDefaults.standard.removeObject(forKey: lastStillURLKey)
        UserDefaults.standard.removeObject(forKey: identityRecordKey)
    }

    // MARK: - identity 方式の同期記録 (updated_ms とファイル別 URL/ETag)

    /// identity 経由で取得した1ファイルの記録。URL は identity が渡した
    /// パス (静止画は size/format 指定込みの実際に取得した形)。
    struct IdentityFileRecord: Codable {
        var url: String
        var etag: String?
    }

    /// identity 同期のキャッシュ記録。updatedMs が identity の値と一致し、
    /// ファイルが揃っていれば再ダウンロードを省略できる。
    struct IdentityRecord: Codable {
        var updatedMs: Int64?
        var still: IdentityFileRecord?
        var variants: [String: IdentityFileRecord] = [:]
    }

    private static let identityRecordKey = "avatarIdentityRecord"

    /// 記録が無い (旧バージョンからの移行直後など) 場合は nil。
    static var identityRecord: IdentityRecord? {
        get {
            guard let data = UserDefaults.standard.data(forKey: identityRecordKey) else { return nil }
            return try? JSONDecoder().decode(IdentityRecord.self, from: data)
        }
        set {
            if let newValue, let data = try? JSONEncoder().encode(newValue) {
                UserDefaults.standard.set(data, forKey: identityRecordKey)
            } else {
                UserDefaults.standard.removeObject(forKey: identityRecordKey)
            }
        }
    }
}
