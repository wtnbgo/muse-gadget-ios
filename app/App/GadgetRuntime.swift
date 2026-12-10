import Foundation

/// identity / BLE / セットアップ状態機械を束ねる実行時オブジェクト。
/// トークンと資格情報は Keychain に置く (旧 UserDefaults 保存からは初回に移行)。
@MainActor
final class GadgetRuntime: ObservableObject {
    @Published var setupStateText: String = "ペアリング待機は まだ"
    @Published var isProvisioned: Bool = false
    /// アバター同期の状態表示と、同期完了でホーム画面を再描画するための版数。
    @Published var avatarSyncText: String = ""
    @Published var avatarRevision: Int = 0

    let identity: GadgetIdentity
    private var peripheral: GadgetPeripheral?
    private var setup: GadgetSetup?
    private var pairing: PairingSession?

    private static let tokenKey = "sdkToken"
    private static let provisionedKey = "provisionedCredentials"

    init() {
        identity = GadgetIdentity.loadOrCreate()
        // 旧 UserDefaults 保存があれば Keychain へ移行する
        _ = KeychainStore.migrateString(userDefaultsKey: Self.tokenKey, account: Self.tokenKey)
        isProvisioned = KeychainStore.migrateData(
            userDefaultsKey: Self.provisionedKey, account: Self.provisionedKey) != nil
        if isProvisioned {
            Task { await ensureConnected() }
        }
    }

    var sdkToken: String {
        get { KeychainStore.get(account: Self.tokenKey).flatMap { String(data: $0, encoding: .utf8) } ?? "" }
        set { KeychainStore.set(Data(newValue.utf8), account: Self.tokenKey) }
    }

    /// セットアップ広告を開始する。トークン未設定でもペアリング自体は進む
    /// (公式どおり、トークンは pairing_confirmed に同梱されるだけ)。
    func startSetupAdvertising() {
        guard peripheral == nil else { return }
        let pairing = PairingSession(identity: identity, sdkToken: sdkToken)
        self.pairing = pairing
        let peripheral = GadgetPeripheral(localName: identity.advertiseName)
        self.peripheral = peripheral
        let setup = GadgetSetup(
            pairing: pairing, identity: identity,
            transport: .init(
                sendPackets: { [weak peripheral] packets in peripheral?.send(packets) },
                mtu: { [weak peripheral] in peripheral?.mtu ?? 23 },
                disconnect: { [weak peripheral] in peripheral?.disconnect() }))
        setup.onProvisioned = { [weak self] credentials in
            self?.saveProvisioned(credentials)
        }
        peripheral.onWrite = { [weak setup] packet in setup?.onWrite(packet) }
        peripheral.onDisconnect = { [weak setup] in setup?.onDisconnect() }
        peripheral.statusValue = { [weak setup] in setup?.lastPlaintextStatus }
        self.setup = setup
        peripheral.start()
        setupStateText = "\(identity.advertiseName) で ペアリング待機中"
    }

    func stopSetupAdvertising() {
        peripheral?.stop()
        peripheral = nil
        setup = nil
        pairing = nil
        setupStateText = String(localized: "ペアリング待機は まだ")
    }

    private var linkClient: LinkClient?

    /// 専用サイドチャットの ID。session_id は UUID 形式でないとサーバが
    /// 400 を返す (実測)。一度発行したら端末に保存して使い続ける。
    private var gadgetSessionID: String {
        if let existing = UserDefaults.standard.string(forKey: "gadgetSessionID") {
            return existing
        }
        let newID = UUID().uuidString.lowercased()
        UserDefaults.standard.set(newID, forKey: "gadgetSessionID")
        return newID
    }

    private func describe(_ error: Error) -> String {
        if let linkError = error as? LinkClient.LinkError { return linkError.description }
        return error.localizedDescription
    }

    /// 資格情報があれば VM へ接続して link.register まで済ませる。
    /// ペアリング直後に Muse アプリが「デバイスがオンラインになったか」を
    /// 待つため、プロビジョニング完了と起動時には自動で接続する。
    @discardableResult
    func ensureConnected() async -> LinkClient? {
        if let linkClient { return linkClient }
        guard let data = KeychainStore.get(account: Self.provisionedKey),
              let dict = try? JSONSerialization.jsonObject(with: data) as? [String: String],
              let accessToken = dict["access_token"], !accessToken.isEmpty
        else { return nil }
        do {
            let vms = try await LinkClient.fetchVMs(
                apiBase: dict["api_url_v2"] ?? "", accessToken: accessToken)
            GadgetLog.shared.add("link: VM 一覧 ok (\(vms.count)台)")
            guard let vm = vms.first(where: { $0.isDefault }) ?? vms.first else {
                setupStateText = String(localized: "VM が みつかりませんでした")
                return nil
            }
            let client = LinkClient()
            client.nodeID = identity.nodeID
            client.guide = """
                # iPhone SE2 Muse Gadget

                A self-built Muse gadget on an iPhone SE (2nd generation): a dedicated \
                talk-to-Muse terminal with a big friendly face and one large talk button. \
                It has no owner commands beyond device.guide; Muse reaches the owner \
                through this device's chat. The app is connected only while in the foreground.
                """
            try await client.connect(noiseHost: dict["noise_host"] ?? "", vm: vm)
            linkClient = client
            GadgetLog.shared.add("link: 登録完了 (オンライン)")
            setupStateText = String(localized: "Muse に つながっています")
            // アバターが未同期/古ければ、裏で会話経由の同期をかける。
            // 起動につき1回だけ (再接続のたびに発火させない — 2026-12-10 の
            // リクエスト連打ループの教訓)。
            if AvatarStore.needsSync, !didKickAvatarSync {
                didKickAvatarSync = true
                Task { await self.syncAvatar() }
            }
            return client
        } catch {
            GadgetLog.shared.add("link: 接続失敗 \(describe(error))")
            setupStateText = "接続で失敗: \(describe(error))"
            return nil
        }
    }

    /// ペアリング済み資格情報で自分の Muse に接続し、テストメッセージを1往復する。
    /// 音声ノートを送って回答テキストを返す (ホーム画面の「はなす」用)。
    /// 接続は放置するとサーバ側で切られていることがある (実測: 登録の約90秒後に
    /// "Socket is not connected")。ensureConnected は既存クライアントを再利用する
    /// だけなので、送信に失敗したら必ず繋ぎ直して1回だけ再送する。
    func sendVoiceNote(_ wavData: Data) async throws -> String {
        GadgetLog.shared.add("voice: 送信開始 (\(wavData.count) bytes)")
        do {
            let reply = try await sendVoiceOnce(wavData)
            GadgetLog.shared.add("voice: 応答 ok (\(reply.count) 文字)")
            return reply
        } catch {
            GadgetLog.shared.add("voice: 失敗 \(describe(error)) — 再接続して再送します")
            linkClient?.disconnect()
            linkClient = nil
            let reply = try await sendVoiceOnce(wavData)
            GadgetLog.shared.add("voice: 再送で 応答 ok (\(reply.count) 文字)")
            return reply
        }
    }

    /// 写真 (JPEG) と質問を送って回答テキストを返す。接続が切れていたら
    /// 音声と同じく1回だけ繋ぎ直して再送する。
    func sendImage(_ jpegData: Data, question: String) async throws -> String {
        GadgetLog.shared.add("image: 送信開始 (\(jpegData.count) bytes)")
        do {
            let reply = try await sendImageOnce(jpegData, question: question)
            GadgetLog.shared.add("image: 応答 ok (\(reply.count) 文字)")
            return reply
        } catch {
            GadgetLog.shared.add("image: 失敗 \(describe(error)) — 再接続して再送します")
            linkClient?.disconnect()
            linkClient = nil
            let reply = try await sendImageOnce(jpegData, question: question)
            GadgetLog.shared.add("image: 再送で 応答 ok (\(reply.count) 文字)")
            return reply
        }
    }

    private func sendImageOnce(_ jpegData: Data, question: String) async throws -> String {
        guard let client = await ensureConnected() else {
            throw NSError(domain: "GadgetRuntime", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "ペアリング情報が まだ ありません",
            ])
        }
        return try await client.sendImageAndWaitReply(
            jpegData: jpegData,
            question: question,
            sessionID: gadgetSessionID)
    }

    /// 同期したアバターを消して NOIMAGE に戻す (設定画面から手動実行)。
    func clearAvatar() {
        AvatarStore.clearAll()
        avatarRevision += 1
        GadgetLog.shared.add("avatar: 同期分を消去 (NOIMAGE に戻しました)")
    }

    /// 音声お返事のイベント形を調べる probe (設定画面から手動実行)。
    func probeVoice() async {
        guard let client = await ensureConnected() else {
            setupStateText = String(localized: "ペアリング情報が まだ ありません")
            return
        }
        setupStateText = String(localized: "お返事の声を しらべています…")
        await client.probeVoiceReply(sessionID: gadgetSessionID)
        setupStateText = String(localized: "probe が終わりました (ログを見てください)")
    }

    private func sendVoiceOnce(_ wavData: Data) async throws -> String {
        guard let client = await ensureConnected() else {
            throw NSError(domain: "GadgetRuntime", code: 1, userInfo: [
                NSLocalizedDescriptionKey: setupStateText == "Muse に せつぞく中…"
                    ? "ペアリング情報が まだ ありません" : setupStateText,
            ])
        }
        return try await client.sendVoiceAndWaitReply(wavData: wavData, sessionID: gadgetSessionID)
    }

    /// 会話経由でアバターを同期する (依頼→返信の画像添付/URL→保存)。
    /// 実行中は重ねて走らせない。失敗しても自動リトライはしない
    /// (2026-12-10、失敗→再接続→自動同期が連鎖してリクエストを
    /// 連打するループになった反省。リトライは手動ボタンから)。
    private var avatarSyncInFlight = false
    private var didKickAvatarSync = false

    func syncAvatar() async {
        if avatarSyncInFlight { return }
        avatarSyncInFlight = true
        defer { avatarSyncInFlight = false }
        avatarSyncText = "アバターを 同期中…"
        do {
            try await syncAvatarOnce()
        } catch {
            avatarSyncText = "アバター同期で失敗: \(describe(error))"
            GadgetLog.shared.add("avatar: 失敗 \(describe(error))")
        }
    }

    private func syncAvatarOnce() async throws {
        guard let client = await ensureConnected() else {
            throw NSError(domain: "GadgetRuntime", code: 2, userInfo: [
                NSLocalizedDescriptionKey: "ペアリング情報が まだ ありません",
            ])
        }
        let (data, sourceURL) = try await client.syncAvatar(sessionID: gadgetSessionID)
        let avatarChanged = sourceURL != nil && sourceURL != AvatarStore.lastStillURL
        AvatarStore.save(data)
        if let sourceURL { AvatarStore.lastStillURL = sourceURL }
        avatarRevision += 1
        avatarSyncText = "アバターは 同期ずみ"
        GadgetLog.shared.add("avatar: 同期 ok (\(data.count) bytes)")
        // 静止画が新しいものに変わったら全バリアントを、そうでなければ
        // 未取得のバリアントだけを取りに行く。1つの失敗で全体は止めない。
        let variants = AvatarStore.usedVariants.filter {
            avatarChanged || !AvatarStore.videoExists(variant: $0)
        }
        for variant in variants {
            do {
                let (video, _) = try await client.syncAvatarVideo(
                    sessionID: gadgetSessionID, variant: variant)
                AvatarStore.saveVideo(video, variant: variant)
                avatarRevision += 1
                GadgetLog.shared.add("avatar: 動画 (\(variant)) も同期 ok (\(video.count) bytes)")
            } catch {
                GadgetLog.shared.add("avatar: 動画 (\(variant)) の同期は失敗 (他で表示します)")
            }
        }
    }

    func testChat() async {
        setupStateText = String(localized: "Muse に せつぞく中…")
        guard let client = await ensureConnected() else {
            if setupStateText == "Muse に せつぞく中…" {
                setupStateText = String(localized: "ペアリング情報が まだ ありません")
            }
            return
        }
        setupStateText = String(localized: "とうろく完了、へんじを まっています…")
        do {
            let reply = try await client.sendChatAndWaitReply(
                text: "こんにちは。Muse Gadget (iPhone の自作ガジェット) からのテストです。届いていたら短く返事して。",
                sessionID: gadgetSessionID)
            setupStateText = "おへんじ: \(reply.prefix(120))"
        } catch {
            setupStateText = "会話で失敗: \(describe(error))"
        }
    }

    private func saveProvisioned(_ credentials: PairingSession.Credentials) {
        let dict: [String: String] = [
            "access_token": credentials.accessToken,
            "refresh_token": credentials.refreshToken,
            "username": credentials.username,
            "api_url": credentials.apiURL,
            "api_url_v2": credentials.apiURLv2,
            "noise_host": credentials.noiseHost,
            "node_id": identity.nodeID,
        ]
        if let data = try? JSONSerialization.data(withJSONObject: dict) {
            KeychainStore.set(data, account: Self.provisionedKey)
        }
        isProvisioned = true
        setupStateText = String(localized: "ペアリング完了! Muse へ接続します")
        // Muse アプリはペアリング後に「新しいペアリングで」デバイスが
        // オンラインになるのを待つ。古い接続が残っていると新しい資格情報で
        // 登録し直さないので、必ず切ってから繋ぎ直す。
        linkClient?.disconnect()
        linkClient = nil
        Task { await ensureConnected() }
    }
}
