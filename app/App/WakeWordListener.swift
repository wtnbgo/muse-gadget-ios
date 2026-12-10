import Foundation
import Speech
import AVFoundation

/// よびかけ機能の封印フラグ (2026-12-10 ユーザー判断で封印)。
/// 認識の当たりが不安定なため一旦止める。コードは残してあるので、
/// 再開するときは isEnabled を true に戻すだけでよい。
/// 封印中は設定画面に項目が出ず、保存済みの ON 設定も無効化される。
enum WakeFeature {
    static let isEnabled = false
}

/// キーワード (「ねえもち」等) で録音を開始するための聞き取り係。
/// アプリがフォアグラウンドで開いている間だけ動く (iOS の制約で、
/// バックグラウンド常時待機はサードパーティ製アプリにはできない)。
/// 音声認識は端末内 (対応ロケールなら) で行い、部分結果にキーワードが
/// 現れたら onWake を呼んで自分は止まる。本番の録音 (VoiceRecorder) と
/// マイクを取り合わないよう、開始/停止は呼び出し側が状態を見て管理する。
/// 認識セッションには約1分の上限があるので、45秒ごとに張り直す。
///
/// オーディオまわりは再起動の仕方に敏感: セッション終了と再開を同じ
/// ティックで続けて行うと AURemoteIO の開始がタイムアウトしてプロセス
/// ごと abort する (2026-12-10 実機クラッシュで確認)。そのため再開は
/// 必ず遅延を挟み、失敗時はバックオフして上限回数で諦める。
final class WakeWordListener: ObservableObject {
    @Published private(set) var isListening = false

    var onWake: (() -> Void)?

    /// 呼びかける相手の名前。プロトコル経由では Muse の名前は伝わって
    /// こないので、使う人の設定に合わせる (既定は「もち」)。
    var wakeName: String = "もち"

    private let recognizer = SFSpeechRecognizer(locale: Locale(identifier: "ja-JP"))
    private let engine = AVAudioEngine()
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var task: SFSpeechRecognitionTask?
    private var restartTimer: Timer?
    private var restartWork: DispatchWorkItem?
    private var wantListening = false
    private var retryCount = 0
    private var lastHeardLogAt: TimeInterval = 0
    private static let maxRetries = 3
    /// セッションの世代。自分で終わらせたセッションの遅れて届くコールバック
    /// (キャンセルはエラーとして届く) を無視するために使う。
    private var generation = 0
    private var sessionStartedAt: Date?

    /// 名前単体は「もちろん」等に誤反応するので、呼びかけ形だけを対象にする。
    /// 認識結果の表記ゆれが激しい (実機ログ: 「ねえもち」が 茂木 / お餅 /
    /// 平餅 などに化けた) ので、聞き取り文に含まれていればよい断片として
    /// バリエーションを持たせる。誤爆しても無音8秒で自動破棄されるので、
    /// 感度寄りに倒す。
    private var keywords: [String] {
        let name = Self.normalize(wakeName)
        guard !name.isEmpty else { return [] }
        var variants = [name]
        if name == "もち" { variants += ["持ち", "餅", "おもち", "お餅", "茂木"] }
        var fragments = variants.flatMap { v in
            ["ねえ\(v)", "ねぇ\(v)", "\(v)さん", "おーい\(v)", "\(v)きいて"]
        }
        if name == "もち" { fragments += ["お餅"] }
        // ユーザーが登録した呼びかけ (認識器の聞き取りそのまま) を追加する
        let registered = (UserDefaults.standard.string(forKey: Self.registeredKey) ?? "")
            .split(separator: "\n").map(String.init).filter { !$0.isEmpty }
        fragments += registered
        return fragments
    }

    static func requestAuthorization() async -> Bool {
        let status = await withCheckedContinuation { (cont: CheckedContinuation<SFSpeechRecognizerAuthorizationStatus, Never>) in
            SFSpeechRecognizer.requestAuthorization { cont.resume(returning: $0) }
        }
        return status == .authorized
    }

    func start() {
        wantListening = true
        retryCount = 0
        // 音声認識の許可が無いと認識タスクが黙って動かない。設定トグルの
        // onChange 経由でない起動時開始では許可リクエストが飛ばないことが
        // あるので、開始時に必ず状態を確認する。
        switch SFSpeechRecognizer.authorizationStatus() {
        case .authorized:
            beginSession()
        case .notDetermined:
            Task {
                let granted = await Self.requestAuthorization()
                DispatchQueue.main.async {
                    if granted {
                        self.beginSession()
                    } else {
                        GadgetLog.shared.add("wake: 音声認識が許可されませんでした")
                    }
                }
            }
        default:
            GadgetLog.shared.add("wake: 音声認識が許可されていません (設定アプリで確認)")
        }
    }

    func stop() {
        wantListening = false
        retryCount = 0
        restartWork?.cancel()
        restartWork = nil
        endSession()
    }

    /// 終了→再開の間に必ず間を空けるための遅延再開。
    private func scheduleRestart(delay: TimeInterval) {
        restartWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.wantListening else { return }
            self.beginSession()
        }
        restartWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func beginSession() {
        guard wantListening, !isListening else { return }
        guard let recognizer else {
            GadgetLog.shared.add("wake: 認識器が作れませんでした")
            return
        }
        guard recognizer.isAvailable else {
            GadgetLog.shared.add("wake: 認識器が今は使えません")
            return
        }
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playAndRecord, mode: .default, options: [.defaultToSpeaker])
            try session.setActive(true, options: .notifyOthersOnDeactivation)
            let request = SFSpeechAudioBufferRecognitionRequest()
            request.shouldReportPartialResults = true
            if recognizer.supportsOnDeviceRecognition {
                request.requiresOnDeviceRecognition = true
            }
            self.request = request
            generation += 1
            let gen = generation
            sessionStartedAt = Date()
            task = recognizer.recognitionTask(with: request) { [weak self] result, error in
                DispatchQueue.main.async {
                    guard let self, gen == self.generation else { return }
                    if let result {
                        self.retryCount = 0
                        // 何が聞き取れているか分かるよう、部分結果を間引いて記録する
                        let heard = result.bestTranscription.formattedString
                        if Date().timeIntervalSince1970 - self.lastHeardLogAt > 2 {
                            self.lastHeardLogAt = Date().timeIntervalSince1970
                            GadgetLog.shared.add("wake: 聞き取り中「\(heard.prefix(24))」")
                        }
                        if self.matches(heard) {
                            GadgetLog.shared.add("wake: キーワードを検出")
                            self.stop()
                            self.onWake?()
                            return
                        }
                        if result.isFinal {
                            // 正常終了 (約1分の上限など)。間を空けて張り直す。
                            self.endSession()
                            if self.wantListening { self.scheduleRestart(delay: 0.4) }
                            return
                        }
                    }
                    if error != nil {
                        // 長く回った末のエラーはセッション寿命 (正常終了扱い)。
                        // 失敗として数えると、45秒ごとの張り直しのたびに
                        // 予算を食い潰して聞き取り係が死んでしまう。
                        let elapsed = self.sessionStartedAt.map { Date().timeIntervalSince($0) } ?? 0
                        self.endSession()
                        guard self.wantListening else { return }
                        if elapsed > 40 {
                            self.scheduleRestart(delay: 0.4)
                            return
                        }
                        self.retryCount += 1
                        if self.retryCount <= Self.maxRetries {
                            GadgetLog.shared.add("wake: 認識エラー、再試行します (\(self.retryCount))")
                            self.scheduleRestart(delay: Double(self.retryCount))
                        } else {
                            GadgetLog.shared.add("wake: 再試行の上限で停止しました")
                            self.wantListening = false
                        }
                    }
                }
            }
            let input = engine.inputNode
            input.removeTap(onBus: 0)
            // format は nil (ノードの実フォーマットに任せる)。outputFormat を
            // 渡すと、エンジン起動前の値 (44.1kHz 等) とハードウェア側の
            // 実フォーマットが食い違って "format mismatch" 例外で落ちる。
            input.installTap(onBus: 0, bufferSize: 1024, format: nil) { [weak request] buffer, _ in
                request?.append(buffer)
            }
            engine.prepare()
            try engine.start()
            isListening = true
            GadgetLog.shared.add("wake: 聞き取り開始 (端末内認識=\(recognizer.supportsOnDeviceRecognition))")
            restartTimer?.invalidate()
            restartTimer = Timer.scheduledTimer(withTimeInterval: 45, repeats: false) { [weak self] _ in
                guard let self, self.wantListening else { return }
                self.endSession()
                self.scheduleRestart(delay: 0.4)
            }
        } catch {
            // 途中まで作ったものを残すと、後段の再試行と競合して危ない。
            endSession()
            GadgetLog.shared.add("wake: 開始失敗 \(error.localizedDescription)")
            guard wantListening else { return }
            retryCount += 1
            if retryCount <= Self.maxRetries {
                scheduleRestart(delay: Double(retryCount))
            } else {
                GadgetLog.shared.add("wake: 再試行の上限で停止しました")
                wantListening = false
            }
        }
    }

    private func endSession() {
        generation += 1  // このセッションの遅延コールバックを無効化する
        sessionStartedAt = nil
        restartTimer?.invalidate()
        restartTimer = nil
        if engine.isRunning { engine.stop() }
        engine.inputNode.removeTap(onBus: 0)
        request?.endAudio()
        task?.cancel()
        request = nil
        task = nil
        isListening = false
    }

    private func matches(_ text: String) -> Bool {
        let normalized = Self.normalize(text)
        return keywords.contains { normalized.contains($0) }
    }

    /// 登録済み呼びかけ断片の保存キー (設定画面と共有)。
    static let registeredKey = "wakeRegisteredFragmentsText"

    static func normalize(_ text: String) -> String {
        // カタカナはひらがなに寄せてから、空白と句読点を落とす
        let kana = text.unicodeScalars.map { scalar -> Character in
            if (0x30A1...0x30F6).contains(scalar.value),
               let lowered = Unicode.Scalar(scalar.value - 0x60) {
                return Character(lowered)
            }
            return Character(scalar)
        }
        return String(kana).filter { !$0.isWhitespace && !"、。,!！?？".contains($0) }
    }
}

/// よびかけ登録: ユーザーに呼びかけだけを数回言ってもらい、認識器が
/// 実際にどう聞き取るかをそのまま登録する (表記ゆれへの個人最適化)。
/// 1回ごとにセッションを張り、最終結果 (または無音での打ち切り) を
/// 正規化して集める。集めた断片は WakeWordListener の一致対象に足される。
final class WakeEnroller: ObservableObject {
    @Published private(set) var isRunning = false
    @Published private(set) var statusText = ""
    @Published private(set) var collected: [String] = []

    var onFinish: (([String]) -> Void)?

    private let recognizer = SFSpeechRecognizer(locale: Locale(identifier: "ja-JP"))
    private let engine = AVAudioEngine()
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var task: SFSpeechRecognitionTask?
    private var generation = 0
    private var bestText = ""
    private var watchdog: DispatchWorkItem?
    private var targetSamples = 3

    func start(samples: Int = 3) {
        collected = []
        targetSamples = samples
        isRunning = true
        runSample()
    }

    func cancel() {
        teardown()
        isRunning = false
        statusText = ""
    }

    private func runSample() {
        guard isRunning else { return }
        statusText = "よびかけだけを 言ってください (\(collected.count + 1)/\(targetSamples))"
        bestText = ""
        guard let recognizer, recognizer.isAvailable else { finish(); return }
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playAndRecord, mode: .default, options: [.defaultToSpeaker])
            try session.setActive(true, options: .notifyOthersOnDeactivation)
            let request = SFSpeechAudioBufferRecognitionRequest()
            request.shouldReportPartialResults = true
            if recognizer.supportsOnDeviceRecognition {
                request.requiresOnDeviceRecognition = true
            }
            self.request = request
            generation += 1
            let gen = generation
            task = recognizer.recognitionTask(with: request) { [weak self] result, error in
                DispatchQueue.main.async {
                    guard let self, gen == self.generation else { return }
                    if let result {
                        self.bestText = result.bestTranscription.formattedString
                        if result.isFinal {
                            self.completeSample()
                            return
                        }
                        self.armWatchdog(seconds: 2.0)
                    }
                    if error != nil { self.completeSample() }
                }
            }
            let input = engine.inputNode
            input.removeTap(onBus: 0)
            input.installTap(onBus: 0, bufferSize: 1024, format: nil) { [weak request] buffer, _ in
                request?.append(buffer)
            }
            engine.prepare()
            try engine.start()
            armWatchdog(seconds: 7.0)
        } catch {
            finish()
        }
    }

    /// 一定時間、新しい部分結果が来なければ、その時点の最良を1件として確定する。
    private func armWatchdog(seconds: TimeInterval) {
        watchdog?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.completeSample() }
        watchdog = work
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: work)
    }

    private func completeSample() {
        teardown()
        let fragment = WakeWordListener.normalize(bestText)
        if !fragment.isEmpty, fragment.count <= 14, !collected.contains(fragment) {
            collected.append(fragment)
        }
        if collected.count >= targetSamples {
            finish()
        } else {
            // 終了と再開の間に間を空ける (オーディオ再起動の作法)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
                self?.runSample()
            }
        }
    }

    private func finish() {
        teardown()
        isRunning = false
        statusText = collected.isEmpty ? "とうろくできませんでした" : "とうろくしました"
        onFinish?(collected)
    }

    private func teardown() {
        generation += 1
        watchdog?.cancel()
        watchdog = nil
        if engine.isRunning { engine.stop() }
        engine.inputNode.removeTap(onBus: 0)
        request?.endAudio()
        task?.cancel()
        request = nil
        task = nil
    }
}
