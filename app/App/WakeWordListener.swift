import Foundation
import Speech
import AVFoundation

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
    private static let maxRetries = 3

    /// 名前単体は「もちろん」等に誤反応するので、呼びかけ形だけを対象にする。
    private var keywords: [String] {
        let name = Self.normalize(wakeName)
        guard !name.isEmpty else { return [] }
        return ["ねえ\(name)", "ねぇ\(name)", "\(name)さん", "おーい\(name)", "\(name)きいて"]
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
        beginSession()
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
        guard wantListening, !isListening, let recognizer, recognizer.isAvailable else { return }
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
            task = recognizer.recognitionTask(with: request) { [weak self] result, error in
                DispatchQueue.main.async {
                    guard let self else { return }
                    if let result {
                        self.retryCount = 0
                        if self.matches(result.bestTranscription.formattedString) {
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
                        self.endSession()
                        guard self.wantListening else { return }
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

    static func normalize(_ text: String) -> String {
        text.filter { !$0.isWhitespace && !"、。,!！?？".contains($0) }
    }
}
