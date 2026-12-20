import AVFoundation
import Foundation
import UIKit
import UserNotifications

/// identity / BLE / セットアップ状態機械を束ねる実行時オブジェクト。
/// トークンと資格情報は Keychain に置く (旧 UserDefaults 保存からは初回に移行)。
@MainActor
final class GadgetRuntime: ObservableObject {
    @Published var setupStateText: String = "ペアリング待機は まだ"
    @Published var isProvisioned: Bool = false
    /// アバター同期の状態表示と、同期完了でホーム画面を再描画するための版数。
    @Published var avatarSyncText: String = ""
    @Published var avatarRevision: Int = 0
    /// おへんじを声で読むか (既定 ON)。OFF ならテキスト表示だけ。
    @Published var voiceReplyEnabled: Bool {
        didSet { UserDefaults.standard.set(voiceReplyEnabled, forKey: "voiceReplyEnabled") }
    }
    /// 読み上げエンジン: "server" (アカウントの声) / "chibi" (全部端末内) /
    /// "fallback" (サーバ優先、取れないものだけ端末内)。
    @Published var ttsEngine: String {
        didSet { UserDefaults.standard.set(ttsEngine, forKey: "ttsEngine") }
    }
    /// chibi の声: "mio" / "yamato"。
    @Published var chibiVoice: String {
        didSet { UserDefaults.standard.set(chibiVoice, forKey: "chibiVoice") }
    }
    /// ローカル通知 (能動メッセージのバナー + 朝の定時通知) を使うか。
    @Published var notificationsEnabled: Bool {
        didSet {
            UserDefaults.standard.set(notificationsEnabled, forKey: "notificationsEnabled")
            if notificationsEnabled {
                requestNotificationAuthorization()
                scheduleMorningNotification()
            } else {
                let center = UNUserNotificationCenter.current()
                Task {
                    let pending = await center.pendingNotificationRequests()
                    center.removePendingNotificationRequests(withIdentifiers: pending.map(\.identifier).filter {
                        $0.hasPrefix("sched-") || $0 == Self.morningNotificationID
                    })
                }
            }
        }
    }
    /// 声のおへんじを再生中か (ホーム画面の状態表示用)。
    @Published var isSpeaking: Bool = false
    /// Muse から display.text / display.draw_url で送られてきた表示物。
    @Published var pushedText: String?
    @Published var pushedImage: UIImage?
    /// 診断画面用スナップショット (refreshDiagnostics で更新)。
    @Published var diagnosticLines: [String] = []
    private var connectedAt: Date?
    private var lastProactiveAt: Date?
    private var pushedClearTask: Task<Void, Never>?
    private let voicePlayer = VoiceReplyPlayer()
    /// 声のおへんじの世代。割り込み (stopSpeaking) 後に届いた音声を捨てる。
    private var voiceGeneration = 0

    let identity: GadgetIdentity
    private var peripheral: GadgetPeripheral?
    private var setup: GadgetSetup?
    private var pairing: PairingSession?

    private static let tokenKey = "sdkToken"
    private static let provisionedKey = "provisionedCredentials"
    private static let morningNotificationID = "morning-briefing"
    private let notificationDelegate = NotificationDelegate()

    init() {
        UIDevice.current.isBatteryMonitoringEnabled = true
        voiceReplyEnabled = UserDefaults.standard.object(forKey: "voiceReplyEnabled") as? Bool ?? true
        notificationsEnabled = UserDefaults.standard.object(forKey: "notificationsEnabled") as? Bool ?? true
        ttsEngine = UserDefaults.standard.string(forKey: "ttsEngine") ?? "server"
        chibiVoice = UserDefaults.standard.string(forKey: "chibiVoice") ?? "mio"
        identity = GadgetIdentity.loadOrCreate()
        UNUserNotificationCenter.current().delegate = notificationDelegate
        if notificationsEnabled {
            requestNotificationAuthorization()
            scheduleMorningNotification()
        }
        voicePlayer.onFinish = { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                if let continuation = self.speakFinishContinuation {
                    self.speakFinishContinuation = nil
                    continuation.resume()
                } else {
                    self.isSpeaking = false
                }
            }
        }
        // 旧 UserDefaults 保存があれば Keychain へ移行する
        _ = KeychainStore.migrateString(userDefaultsKey: Self.tokenKey, account: Self.tokenKey)
        isProvisioned = KeychainStore.migrateData(
            userDefaultsKey: Self.provisionedKey, account: Self.provisionedKey) != nil
        if isProvisioned {
            Task { await ensureConnected() }
        }
        if ProcessInfo.processInfo.environment["CHIBI_TEST"] == "1" {
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                self.speakTextChibi("こんにちは。端末内の声で読み上げています。")
            }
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

    private var connectTask: Task<LinkClient?, Never>?
    /// トークン回転の実行中タスク (同時実行を1つに束ねる)。
    private var refreshTask: Task<[String: String], Error>?
    /// refresh 自体が 401 だった (ペアリング喪失)。再ペアリングが
    /// 済むまで接続試行を止める (再接続ループで回転を連打しない)。
    private var pairingRevoked = false
    /// 回転直後も 401 が続いた場合のクールダウン期限。
    private var refreshCooldownUntil: Date?

    /// 資格情報があれば VM へ接続して link.register まで済ませる。
    /// ペアリング直後に Muse アプリが「デバイスがオンラインになったか」を
    /// 待つため、プロビジョニング完了と起動時には自動で接続する。
    /// 接続試行は1つに束ねる。再接続ループと送信リトライが同時に走っても
    /// 二重に link.register しない (MainActor でも await 中は再入するため)。
    @discardableResult
    func ensureConnected() async -> LinkClient? {
        if let linkClient { return linkClient }
        if let connectTask { return await connectTask.value }
        let task = Task { await self.performConnect() }
        connectTask = task
        let client = await task.value
        connectTask = nil
        return client
    }

    private func performConnect() async -> LinkClient? {
        if let linkClient { return linkClient }
        if pairingRevoked {
            setupStateText = String(localized: "ペアリングが 切れました。もう一度 ペアリングしてください")
            return nil
        }
        guard let data = KeychainStore.get(account: Self.provisionedKey),
              var dict = try? JSONSerialization.jsonObject(with: data) as? [String: String],
              let accessToken = dict["access_token"], !accessToken.isEmpty
        else { return nil }
        // access_token は数時間で切れる。401 (fetch_vms か WS アップグレード)
        // なら refresh_token で1回だけ回転し、新しいペアで接続を1回だけ
        // やり直す。回転後も 401 なら止める (公式 service.py と同じ方針)。
        for attempt in 0...1 {
            do {
                return try await attemptConnect(dict: dict)
            } catch LinkClient.LinkError.http(let code) where code == 401 && attempt == 0 {
                guard let refreshToken = dict["refresh_token"], !refreshToken.isEmpty else {
                    GadgetLog.shared.add("link: 401 ですが refresh_token がありません")
                    setupStateText = "接続で失敗: HTTP 401"
                    return nil
                }
                if let until = refreshCooldownUntil, Date() < until {
                    GadgetLog.shared.add("link: 401 ですがトークン回転のクールダウン中です")
                    setupStateText = "接続で失敗: HTTP 401"
                    return nil
                }
                do {
                    dict = try await refreshTokens(dict: dict)
                } catch LinkClient.LinkError.http(let refreshCode) where refreshCode == 401 {
                    pairingRevoked = true
                    GadgetLog.shared.add("link: トークン回転も 401 — ペアリングが切れています。再ペアリングしてください")
                    setupStateText = String(localized: "ペアリングが 切れました。もう一度 ペアリングしてください")
                    return nil
                } catch {
                    GadgetLog.shared.add("link: トークン回転に失敗 \(describe(error))")
                    setupStateText = "接続で失敗: \(describe(error))"
                    return nil
                }
            } catch LinkClient.LinkError.http(let code) where code == 401 {
                // 回転直後も 401。回転を連打しないようクールダウンを置く。
                refreshCooldownUntil = Date().addingTimeInterval(300)
                GadgetLog.shared.add("link: トークン回転後も 401 — 接続を止めます")
                setupStateText = "接続で失敗: HTTP 401"
                return nil
            } catch {
                GadgetLog.shared.add("link: 接続失敗 \(describe(error))")
                setupStateText = "接続で失敗: \(describe(error))"
                return nil
            }
        }
        return nil
    }

    /// トークンペアの回転。同時実行は1つに束ねる。
    private func refreshTokens(dict: [String: String]) async throws -> [String: String] {
        if let refreshTask { return try await refreshTask.value }
        let task = Task { try await self.performRefresh(dict: dict) }
        refreshTask = task
        defer { refreshTask = nil }
        return try await task.value
    }

    private func performRefresh(dict: [String: String]) async throws -> [String: String] {
        guard let refreshToken = dict["refresh_token"], !refreshToken.isEmpty else {
            throw LinkClient.LinkError.detail("refresh_token がありません")
        }
        GadgetLog.shared.add("link: アクセストークンが切れたため回転します")
        let pair = try await LinkClient.refreshDeviceToken(
            apiBase: dict["api_url_v2"] ?? "",
            refreshToken: refreshToken,
            deviceID: dict["node_id"] ?? identity.nodeID,
            sdkToken: sdkToken)
        var updated = dict
        updated["access_token"] = pair.accessToken
        updated["refresh_token"] = pair.refreshToken
        updated["access_token_saved_at"] = String(Int(Date().timeIntervalSince1970))
        if let data = try? JSONSerialization.data(withJSONObject: updated) {
            KeychainStore.set(data, account: Self.provisionedKey)
        }
        GadgetLog.shared.add("link: トークン回転 ok")
        return updated
    }

    private func attemptConnect(dict: [String: String]) async throws -> LinkClient? {
        guard let accessToken = dict["access_token"], !accessToken.isEmpty else { return nil }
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
            client.onDeviceCommand = { [weak self] command, params in
                guard let self else { return (false, nil, "app not ready") }
                return await self.handleDeviceCommand(command, params: params)
            }
            client.onConnectionLost = { [weak self, weak client] in
                Task { @MainActor in
                    guard let self, let client else { return }
                    self.handleConnectionLost(client)
                }
            }
            client.guide = """
                # Muse Gadget (iPhone)

                A self-built Muse gadget on an iPhone: a dedicated talk-to-Muse \
                terminal with the Muse avatar and one large talk button. The owner \
                talks by voice (or shows a photo and asks by voice); replies appear \
                as text and are read aloud. Muse can also push a text card or an \
                image to the home screen with display.text / display.draw_url, and \
                clear it with display.show_animation. While idle in the foreground \
                it also subscribes to its own chat session, so a message written \
                into that session (e.g. a scheduled briefing) is shown as a card \
                and read aloud. The app is connected only while in the \
                foreground, so commands fail when it is not open.
                """
            do {
                try await client.connect(noiseHost: dict["noise_host"] ?? "", vm: vm)
            } catch {
                client.disconnect()
                throw error
            }
            linkClient = client
            connectedAt = Date()
            GadgetLog.shared.add("link: 登録完了 (オンライン)")
            // 待機中は自分のセッションを購読して能動メッセージを拾う。
            client.onSessionReply = { [weak self, weak client] text, messageID in
                Task { @MainActor in
                    guard let self, let client, self.linkClient === client else { return }
                    self.handleProactiveReply(text: text, messageID: messageID, client: client)
                }
            }
            Task { await client.startWatching(sessionID: gadgetSessionID) }
            syncNotificationSchedule(client: client)
            setupStateText = String(localized: "Muse に つながっています")
            // 接続できたら裏でアバター同期を確認する。identity 方式は
            // updated_ms が不変なら小さな GET 1回で済むので、未同期でなくても
            // 確認する。起動につき1回だけ (再接続のたびに発火させない —
            // 2026-12-10 のリクエスト連打ループの教訓)。identity が使えず
            // 会話経由に落ちる場合は、未同期/24時間超のときだけ依頼する。
            if !didKickAvatarSync {
                didKickAvatarSync = true
                Task { await self.syncAvatar() }
            }
            return client
        } catch {
            // 401 の回転リトライ判定は performConnect 側で行うので、
            // ここでは握りつぶさずそのまま投げる。
            throw error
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
            let result = try await sendVoiceOnce(wavData)
            GadgetLog.shared.add("voice: 応答 ok (\(result.text.count) 文字)")
            speakIfEnabled(result)
            return result.text
        } catch {
            GadgetLog.shared.add("voice: 失敗 \(describe(error)) — 再接続して再送します")
            linkClient?.disconnect()
            linkClient = nil
            let result = try await sendVoiceOnce(wavData)
            GadgetLog.shared.add("voice: 再送で 応答 ok (\(result.text.count) 文字)")
            speakIfEnabled(result)
            return result.text
        }
    }

    /// 声のおへんじが有効なら、返信の MP3 を取って再生する (失敗しても
    /// テキスト表示は成立しているので、ログだけ残して黙る)。
    /// 追加メッセージが複数あるときは ID ごとに順番に読み上げる。
    private func speakIfEnabled(_ result: (text: String, messageIDs: [String], client: LinkClient)) {
        guard voiceReplyEnabled else { return }
        if ttsEngine == "chibi" {
            speakTextChibi(result.text)
        } else if !result.messageIDs.isEmpty {
            speakQueue(messageIDs: result.messageIDs, client: result.client, fallbackText: result.text)
        } else if ttsEngine == "fallback" {
            speakTextChibi(result.text)
        }
    }

    /// chibi-tts でテキストを端末内合成して再生する。
    /// 能動メッセージ (サーバ読み上げが取れない) の読み上げもこれで賄う。
    func speakTextChibi(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        isSpeaking = true
        voiceGeneration += 1
        let generation = voiceGeneration
        Task {
            do {
                let wav = try await ChibiTTS.shared.synthesize(text: trimmed, voice: chibiVoice)
                guard generation == voiceGeneration else { return }
                GadgetLog.shared.add("chibi: 合成 ok (\(wav.count) bytes)")
                if voicePlayer.play(wav) {
                    await withCheckedContinuation { continuation in
                        speakFinishContinuation = continuation
                    }
                }
            } catch {
                GadgetLog.shared.add("chibi: 合成に失敗 \(describe(error))")
            }
            if generation == voiceGeneration { isSpeaking = false }
        }
    }

    /// 再生終了待ちの継続 (順番読み上げ用)。
    private var speakFinishContinuation: CheckedContinuation<Void, Never>?

    private func speakQueue(messageIDs: [String], client: LinkClient, fallbackText: String? = nil) {
        // 音声の取得中から「話している」扱いにして、取得に時間がかかっても
        // ホーム画面の状態が先に待機へ戻らないようにする。
        isSpeaking = true
        voiceGeneration += 1
        let generation = voiceGeneration
        Task {
            for messageID in messageIDs {
                guard generation == voiceGeneration else { return }
                do {
                    let mp3 = try await client.fetchTTS(messageID: messageID)
                    guard generation == voiceGeneration else { return }
                    GadgetLog.shared.add("voice: おへんじ音声 ok (\(mp3.count) bytes)")
                    if voicePlayer.play(mp3) {
                        await withCheckedContinuation { continuation in
                            speakFinishContinuation = continuation
                        }
                    }
                } catch {
                    GadgetLog.shared.add("voice: おへんじ音声の取得に失敗 \(describe(error))")
                    if ttsEngine == "fallback", let fallbackText {
                        speakTextChibi(fallbackText)
                        return
                    }
                }
            }
            if generation == voiceGeneration { isSpeaking = false }
        }
    }

    /// 再生中の声のおへんじを止める (はなすボタンの割り込み用)。
    func stopSpeaking() {
        voiceGeneration += 1
        voicePlayer.stop()
        if let continuation = speakFinishContinuation {
            speakFinishContinuation = nil
            continuation.resume()
        }
        isSpeaking = false
    }

    /// 待機中に自分のセッションへ書き込まれた能動メッセージ。
    /// カード表示し、読み上げが有効なら声でも読む (音声モダリティで
    /// ない返信は MP3 が取れないことがあり、その場合は表示だけ)。
    // MARK: ローカル通知

    private func requestNotificationAuthorization() {
        UNUserNotificationCenter.current()
            .requestAuthorization(options: [.alert, .sound, .badge]) { granted, _ in
                GadgetLog.shared.add("notify: 許可 \(granted ? "ok" : "なし")")
            }
    }

    /// Muse 側の通知予定 (schedule.json) を取得してローカル通知に反映する。
    /// 予定の管理はサーバ側 (Muse) が行い、アプリは拾って登録するだけ。
    /// 取得できなければ既定の朝通知のままにする。
    private func syncNotificationSchedule(client: LinkClient) {
        guard notificationsEnabled else { return }
        Task {
            do {
                guard let data = try await client.fetchNotificationSchedule(),
                      let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let items = root["notifications"] as? [[String: Any]] else {
                    GadgetLog.shared.add("notify: 予定ファイルなし (既定のまま)")
                    return
                }
                let center = UNUserNotificationCenter.current()
                let pending = await center.pendingNotificationRequests()
                let oldIDs = pending.map(\.identifier).filter {
                    $0.hasPrefix("sched-") || $0 == Self.morningNotificationID
                }
                center.removePendingNotificationRequests(withIdentifiers: oldIDs)
                var count = 0
                for item in items {
                    guard let id = item["id"] as? String,
                          let hour = item["hour"] as? Int,
                          let minute = item["minute"] as? Int else { continue }
                    let content = UNMutableNotificationContent()
                    content.title = item["title"] as? String ?? "Muse Gadget"
                    content.body = item["body"] as? String ?? ""
                    content.sound = .default
                    let weekdays = item["weekdays"] as? [Int]
                    if let weekdays, !weekdays.isEmpty {
                        for weekday in weekdays {
                            var components = DateComponents()
                            components.hour = hour
                            components.minute = minute
                            components.weekday = weekday
                            let trigger = UNCalendarNotificationTrigger(
                                dateMatching: components, repeats: true)
                            try? await center.add(UNNotificationRequest(
                                identifier: "sched-\(id)-\(weekday)",
                                content: content, trigger: trigger))
                            count += 1
                        }
                    } else {
                        var components = DateComponents()
                        components.hour = hour
                        components.minute = minute
                        let trigger = UNCalendarNotificationTrigger(
                            dateMatching: components, repeats: true)
                        try? await center.add(UNNotificationRequest(
                            identifier: "sched-\(id)", content: content, trigger: trigger))
                        count += 1
                    }
                }
                GadgetLog.shared.add("notify: 予定を同期 (\(count) 件)")
            } catch {
                GadgetLog.shared.add("notify: 予定取得失敗 \(error)")
            }
        }
    }

    /// 朝の定時通知 (毎日 08:55)。中身は開いたときに購読で受け取る。
    /// サーバ側の予定を取得できたらそちらに置き換わる。
    private func scheduleMorningNotification() {
        let content = UNMutableNotificationContent()
        content.title = "Muse Gadget"
        content.body = String(localized: "朝のブリーフィングの時間です。開いて確認してください。")
        content.sound = .default
        var components = DateComponents()
        components.hour = 8
        components.minute = 55
        let trigger = UNCalendarNotificationTrigger(dateMatching: components, repeats: true)
        let request = UNNotificationRequest(
            identifier: Self.morningNotificationID, content: content, trigger: trigger)
        UNUserNotificationCenter.current().add(request)
    }

    /// 能動メッセージ/display.text をバナー+音でも知らせる。
    /// 前面でも delegate がバナーを出すので、画面を見ていないときも気づける。
    private func notifyLocally(body: String) {
        guard notificationsEnabled else { return }
        let content = UNMutableNotificationContent()
        content.title = "Muse Gadget"
        content.body = String(body.prefix(120))
        content.sound = .default
        let request = UNNotificationRequest(
            identifier: "proactive-\(UUID().uuidString)", content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request)
    }

    private func handleProactiveReply(text: String, messageID: String?, client: LinkClient) {
        lastProactiveAt = Date()
        GadgetLog.shared.add("push: 能動メッセージを受信 (\(text.count) 文字)")
        notifyLocally(body: text)
        pushedText = text
        pushedImage = nil
        schedulePushedClear(durationMs: nil)
        if voiceReplyEnabled {
            if ttsEngine == "chibi" {
                speakTextChibi(text)
            } else if let messageID {
                speakQueue(messageIDs: [messageID], client: client, fallbackText: text)
            } else if ttsEngine == "fallback" {
                speakTextChibi(text)
            }
        }
    }

    /// 写真 (JPEG) と質問を送って回答テキストを返す。接続が切れていたら
    /// 音声と同じく1回だけ繋ぎ直して再送する。
    func sendImage(_ jpegData: Data, question: String) async throws -> String {
        GadgetLog.shared.add("image: 送信開始 (\(jpegData.count) bytes)")
        do {
            let result = try await sendImageOnce(jpegData, question: question)
            GadgetLog.shared.add("image: 応答 ok (\(result.text.count) 文字)")
            speakIfEnabled(result)
            return result.text
        } catch {
            GadgetLog.shared.add("image: 失敗 \(describe(error)) — 再接続して再送します")
            linkClient?.disconnect()
            linkClient = nil
            let result = try await sendImageOnce(jpegData, question: question)
            GadgetLog.shared.add("image: 再送で 応答 ok (\(result.text.count) 文字)")
            speakIfEnabled(result)
            return result.text
        }
    }

    private func sendImageOnce(_ jpegData: Data, question: String)
        async throws -> (text: String, messageIDs: [String], client: LinkClient) {
        guard let client = await ensureConnected() else {
            throw NSError(domain: "GadgetRuntime", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "ペアリング情報が まだ ありません",
            ])
        }
        let reply = try await client.sendImageAndWaitReply(
            jpegData: jpegData,
            question: question,
            sessionID: gadgetSessionID,
            voiceReply: voiceReplyEnabled)
        return (reply.text, reply.messageIDs, client)
    }

    /// 同期したアバターを消して NOIMAGE に戻す (設定画面から手動実行)。
    func clearAvatar() {
        AvatarStore.clearAll()
        avatarRevision += 1
        GadgetLog.shared.add("avatar: 同期分を消去 (NOIMAGE に戻しました)")
    }

    /// 音声モダリティで返事をもらい、MP3 を取って再生するテスト (設定画面)。
    func testVoiceReply() async {
        guard let client = await ensureConnected() else {
            setupStateText = String(localized: "ペアリング情報が まだ ありません")
            return
        }
        setupStateText = String(localized: "お返事の声を テストしています…")
        do {
            let reply = try await client.sendChatAndWaitReply(
                text: "「こんにちは」とだけ短く返事してください。",
                sessionID: gadgetSessionID,
                voiceReply: true)
            setupStateText = "おへんじ: \(reply.text.prefix(80))"
            if !reply.messageIDs.isEmpty {
                speakQueue(messageIDs: reply.messageIDs, client: client)
            } else {
                GadgetLog.shared.add("voice: 返信に message_id がありませんでした")
            }
        } catch {
            setupStateText = "音声テストで失敗: \(describe(error))"
        }
    }

    private func sendVoiceOnce(_ wavData: Data)
        async throws -> (text: String, messageIDs: [String], client: LinkClient) {
        guard let client = await ensureConnected() else {
            throw NSError(domain: "GadgetRuntime", code: 1, userInfo: [
                NSLocalizedDescriptionKey: setupStateText == "Muse に せつぞく中…"
                    ? "ペアリング情報が まだ ありません" : setupStateText,
            ])
        }
        let reply = try await client.sendVoiceAndWaitReply(
            wavData: wavData, sessionID: gadgetSessionID,
            voiceReply: voiceReplyEnabled)
        return (reply.text, reply.messageIDs, client)
    }

    /// アバターを同期する。identity 方式 (GET /api/gadget/identity) を
    /// 第一候補とし、失敗したら従来の会話経由にフォールバックする。
    /// 実行中は重ねて走らせない。失敗しても自動リトライはしない
    /// (2026-12-10、失敗→再接続→自動同期が連鎖してリクエストを
    /// 連打するループになった反省。リトライは手動ボタンから)。
    /// force は設定画面の手動ボタン用で、updated_ms が不変でも確認する
    /// (304 による省略は許す)。
    private var avatarSyncInFlight = false
    private var didKickAvatarSync = false

    func syncAvatar(force: Bool = false) async {
        if avatarSyncInFlight { return }
        avatarSyncInFlight = true
        defer { avatarSyncInFlight = false }
        avatarSyncText = "アバターを 同期中…"
        do {
            guard let client = await ensureConnected() else {
                throw NSError(domain: "GadgetRuntime", code: 2, userInfo: [
                    NSLocalizedDescriptionKey: "ペアリング情報が まだ ありません",
                ])
            }
            do {
                if try await syncAvatarViaIdentity(client: client, force: force) {
                    return
                }
                // identity に画像がまだ無く、手元にも無い場合だけ会話経由を試す
                GadgetLog.shared.add("avatar: identity に画像が無いため会話経由で試します")
            } catch {
                var hint = ""
                if let linkError = error as? LinkClient.LinkError, case .http(403) = linkError {
                    hint = " (gadget.identity.read スコープが無い可能性)"
                }
                GadgetLog.shared.add(
                    "avatar: identity 同期に失敗 \(describe(error))\(hint) — 会話経由にフォールバックします")
                // 接続直後の自動確認で毎回チャット依頼を連打しないよう、
                // 会話経由は手動実行か未同期/24時間超のときだけにする。
                guard force || AvatarStore.needsSync else {
                    avatarSyncText = AvatarStore.data() != nil ? "アバターは 同期ずみ" : ""
                    return
                }
            }
            try await syncAvatarViaChat(client: client)
        } catch {
            avatarSyncText = "アバター同期で失敗: \(describe(error))"
            GadgetLog.shared.add("avatar: 失敗 \(describe(error))")
        }
    }

    /// identity 方式の同期。完了 (変更なし含む) なら true、identity に
    /// 画像がまだ無く手元にも無い場合は false (呼び出し側が会話経由へ)。
    private func syncAvatarViaIdentity(client: LinkClient, force: Bool) async throws -> Bool {
        let identity: LinkClient.AvatarIdentity
        switch try await client.fetchAvatarIdentity() {
        case .pending:
            if AvatarStore.data() != nil {
                avatarSyncText = "アバターは 同期ずみ"
                return true
            }
            return false
        case .ready(let value):
            identity = value
        }

        let record = AvatarStore.identityRecord
        let stillPath = LinkClient.stillFetchPath(for: identity)
        let wantedVariants = AvatarStore.usedVariants.filter { identity.variantPaths[$0] != nil }
        let missingVariants = AvatarStore.usedVariants.filter { identity.variantPaths[$0] == nil }
        for variant in missingVariants {
            GadgetLog.shared.add("avatar: 動画 (\(variant)) は identity にありません (スキップ)")
        }
        let revisionUnchanged = identity.updatedMs != nil
            && identity.updatedMs == record?.updatedMs
        let filesPresent = AvatarStore.data() != nil
            && wantedVariants.allSatisfy { AvatarStore.videoExists(variant: $0) }
        if revisionUnchanged, filesPresent, !force {
            GadgetLog.shared.add("avatar: identity 変更なし (updated_ms=\(identity.updatedMs!))、取得を省略")
            avatarSyncText = "アバターは 同期ずみ"
            return true
        }

        var newRecord = AvatarStore.IdentityRecord(
            updatedMs: identity.updatedMs, still: record?.still,
            variants: record?.variants ?? [:])
        let avatarChanged = !revisionUnchanged

        // 静止画。記録済み URL が同じ場合だけ ETag で条件付き取得する。
        let stillETag = record?.still?.url == stillPath ? record?.still?.etag : nil
        switch try await client.fetchIdentityFile(
            path: stillPath, etag: stillETag, maxBytes: 4 * 1024 * 1024) {
        case .notModified:
            GadgetLog.shared.add("avatar: 静止画は変更なし (304)")
            newRecord.still = .init(url: stillPath, etag: stillETag)
        case .data(let data, let etag):
            guard LinkClient.looksLikeImage(data) else {
                throw LinkClient.LinkError.detail("identity の静止画が画像形式ではありませんでした")
            }
            AvatarStore.save(data)
            AvatarStore.lastStillURL = stillPath
            newRecord.still = .init(url: stillPath, etag: etag)
            avatarRevision += 1
            GadgetLog.shared.add("avatar: 静止画を identity から取得 (\(data.count) bytes)")
        }

        // 動画バリアント。1つの失敗で全体は止めない。
        for variant in wantedVariants {
            let path = identity.variantPaths[variant]!
            let exists = AvatarStore.videoExists(variant: variant)
            if !avatarChanged, exists, !force {
                GadgetLog.shared.add("avatar: 動画 (\(variant)) は取得済み (スキップ)")
                continue
            }
            let etag = record?.variants[variant]?.url == path
                ? record?.variants[variant]?.etag : nil
            do {
                switch try await client.fetchIdentityFile(
                    path: path, etag: etag, maxBytes: 16 * 1024 * 1024) {
                case .notModified:
                    GadgetLog.shared.add("avatar: 動画 (\(variant)) は変更なし (304)")
                    newRecord.variants[variant] = .init(url: path, etag: etag)
                case .data(let data, let newETag):
                    guard LinkClient.looksLikeVideo(data) else {
                        GadgetLog.shared.add("avatar: 動画 (\(variant)) が動画形式ではありませんでした")
                        continue
                    }
                    AvatarStore.saveVideo(data, variant: variant)
                    newRecord.variants[variant] = .init(url: path, etag: newETag)
                    avatarRevision += 1
                    GadgetLog.shared.add("avatar: 動画 (\(variant)) を identity から取得 (\(data.count) bytes)")
                }
            } catch {
                GadgetLog.shared.add("avatar: 動画 (\(variant)) の取得は失敗 \(describe(error)) (他で表示します)")
            }
        }

        AvatarStore.identityRecord = newRecord
        avatarSyncText = "アバターは 同期ずみ"
        GadgetLog.shared.add("avatar: identity 同期 ok")
        return true
    }

    /// 会話経由の同期 (フォールバック)。
    private func syncAvatarViaChat(client: LinkClient) async throws {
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
            setupStateText = "おへんじ: \(reply.text.prefix(120))"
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
        pairingRevoked = false
        refreshCooldownUntil = nil
        setupStateText = String(localized: "ペアリング完了! Muse へ接続します")
        // Muse アプリはペアリング後に「新しいペアリングで」デバイスが
        // オンラインになるのを待つ。古い接続が残っていると新しい資格情報で
        // 登録し直さないので、必ず切ってから繋ぎ直す。
        linkClient?.disconnect()
        linkClient = nil
        Task { await ensureConnected() }
    }

    // MARK: - デバイスコマンド (Muse からの能動表示)

    /// link.invoke の実行。display.text / display.draw_url /
    /// display.show_animation に対応する (ESP32 SDK と同じ語彙)。
    private func handleDeviceCommand(_ command: String, params: [String: Any])
        async -> (ok: Bool, payload: [String: Any]?, error: String?) {
        switch command {
        case "display.text":
            guard let text = params["text"] as? String, !text.isEmpty else {
                return (false, nil, "text is required")
            }
            pushedText = text
            pushedImage = nil
            schedulePushedClear(durationMs: params["duration_ms"] as? Int)
            notifyLocally(body: text)
            GadgetLog.shared.add("display: text を表示 (\(text.count) 文字)")
            return (true, ["shown": true], nil)
        case "display.draw_url":
            guard let urlString = params["url"] as? String,
                  let url = URL(string: urlString), url.scheme == "https" else {
                return (false, nil, "https url is required")
            }
            do {
                let (data, _) = try await URLSession.shared.data(from: url)
                guard data.count <= 12 * 1024 * 1024, let image = UIImage(data: data) else {
                    return (false, nil, "could not decode image")
                }
                pushedImage = image
                pushedText = nil
                schedulePushedClear(durationMs: params["duration_ms"] as? Int)
                GadgetLog.shared.add("display: 画像を表示 (\(data.count) bytes)")
                return (true, ["shown": true,
                               "width": Int(image.size.width),
                               "height": Int(image.size.height)], nil)
            } catch {
                return (false, nil, "download failed")
            }
        case "display.show_animation":
            clearPushed()
            return (true, ["shown": false], nil)
        case "device.health":
            return (true, healthPayload(), nil)
        default:
            return (false, nil, "unsupported command")
        }
    }

    // MARK: - 診断 (つながりかた)

    /// device.health の応答。秘密情報は含めない。
    private func healthPayload() -> [String: Any] {
        var payload: [String: Any] = [
            "node_id": identity.nodeID,
            "provisioned": isProvisioned,
            "connected": linkClient?.isConnected ?? false,
            "watching": linkClient?.isWatching ?? false,
            "voice_reply_enabled": voiceReplyEnabled,
            "session_id_prefix": String(gadgetSessionID.prefix(8)),
        ]
        if let connectedAt {
            payload["connected_at"] = Int(connectedAt.timeIntervalSince1970)
        }
        if let lastProactiveAt {
            payload["last_proactive_at"] = Int(lastProactiveAt.timeIntervalSince1970)
        }
        if let data = KeychainStore.get(account: Self.provisionedKey),
           let dict = try? JSONSerialization.jsonObject(with: data) as? [String: String] {
            if let savedAt = dict["access_token_saved_at"].flatMap(Int.init) {
                payload["access_token_saved_at"] = savedAt
            }
            if let host = dict["noise_host"] { payload["noise_host"] = host }
        }
        if let updatedMs = AvatarStore.identityRecord?.updatedMs {
            payload["avatar_updated_ms"] = updatedMs
        }
        payload["battery_level"] = UIDevice.current.batteryLevel >= 0
            ? Int(UIDevice.current.batteryLevel * 100) : -1
        return payload
    }

    /// 設定画面の「つながりかた」表示を更新する。秘密情報 (トークン値)
    /// は出さず、状態と時刻だけを出す。
    func refreshDiagnostics() {
        let fmt = DateFormatter()
        fmt.dateFormat = "M/d HH:mm:ss"
        func stamp(_ date: Date?) -> String {
            date.map { fmt.string(from: $0) } ?? "まだ"
        }
        var lines: [String] = []
        lines.append("デバイス: \(identity.nodeID)")
        lines.append("ペアリング: \(isProvisioned ? "ずみ" : "まだ")")
        if let data = KeychainStore.get(account: Self.provisionedKey),
           let dict = try? JSONSerialization.jsonObject(with: data) as? [String: String] {
            if let savedAt = dict["access_token_saved_at"].flatMap(Double.init) {
                lines.append("トークン保存: \(stamp(Date(timeIntervalSince1970: savedAt)))")
            }
            if let host = dict["noise_host"], !host.isEmpty {
                lines.append("接続先: \(host)")
            }
        }
        if let client = linkClient {
            lines.append("リンク: \(client.isConnected ? "接続中" : "切断") (接続 \(stamp(connectedAt)))")
            lines.append("待機中購読: \(client.isWatching ? "受信中" : "停止中")")
        } else {
            lines.append("リンク: 未接続")
        }
        lines.append("セッション: \(String(gadgetSessionID.prefix(8)))…")
        lines.append("能動メッセージ最終受信: \(stamp(lastProactiveAt))")
        if let updatedMs = AvatarStore.identityRecord?.updatedMs {
            lines.append("アバター版: \(stamp(Date(timeIntervalSince1970: Double(updatedMs) / 1000)))")
        } else {
            lines.append("アバター版: 未同期")
        }
        lines.append("読み上げ: \(voiceReplyEnabled ? "ON" : "OFF")")
        diagnosticLines = lines
    }

    /// 送られてきた表示物を消してアバター画面に戻す (タップ・会話開始でも呼ぶ)。
    func clearPushed() {
        pushedClearTask?.cancel()
        pushedClearTask = nil
        pushedText = nil
        pushedImage = nil
    }

    private func schedulePushedClear(durationMs: Int?) {
        pushedClearTask?.cancel()
        pushedClearTask = nil
        guard let durationMs, durationMs > 0 else { return }
        pushedClearTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(durationMs) * 1_000_000)
            guard !Task.isCancelled else { return }
            await MainActor.run { self?.clearPushed() }
        }
    }

    // MARK: - 死活監視と自動再接続

    private var reconnectTask: Task<Void, Never>?

    /// 接続が意図せず切れたら、少し待って繋ぎ直す (間隔を伸ばしながら)。
    /// アプリが背面に回ればタイマーごと止まるので、前面復帰時に自然に再開する。
    private func handleConnectionLost(_ client: LinkClient) {
        guard linkClient === client else { return }
        linkClient = nil
        guard isProvisioned else { return }
        setupStateText = String(localized: "接続が 切れました。再接続します…")
        guard reconnectTask == nil else { return }
        reconnectTask = Task { [weak self] in
            var delay: UInt64 = 5
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: delay * 1_000_000_000)
                guard let self, !Task.isCancelled else { break }
                // ペアリング喪失時は再ペアリングまで再接続を止める。
                if self.pairingRevoked { break }
                if await self.ensureConnected() != nil { break }
                delay = min(delay * 2, 60)
            }
            await MainActor.run { self?.reconnectTask = nil }
        }
    }
}

/// 声のおへんじ (MP3) の再生係。マナーモードでも鳴る .playback を使う
/// (ガジェットとして声で答えるのが本分なので)。
final class VoiceReplyPlayer: NSObject, AVAudioPlayerDelegate {
    var onFinish: (() -> Void)?
    private var player: AVAudioPlayer?

    @discardableResult
    func play(_ data: Data) -> Bool {
        stop()
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playback, mode: .spokenAudio)
            try session.setActive(true)
            let player = try AVAudioPlayer(data: data)
            player.delegate = self
            self.player = player
            return player.play()
        } catch {
            GadgetLog.shared.add("voice: 再生を開始できませんでした")
            return false
        }
    }

    func stop() {
        player?.stop()
        player = nil
    }

    func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        self.player = nil
        try? AVAudioSession.sharedInstance().setActive(
            false, options: .notifyOthersOnDeactivation)
        onFinish?()
    }
}

/// 前面でもローカル通知のバナー+音を出すための delegate。
final class NotificationDelegate: NSObject, UNUserNotificationCenterDelegate {
    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions {
        [.banner, .sound, .list]
    }
}
