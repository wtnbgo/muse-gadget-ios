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
final class WakeWordListener: ObservableObject {
    @Published private(set) var isListening = false

    var onWake: (() -> Void)?

    private let recognizer = SFSpeechRecognizer(locale: Locale(identifier: "ja-JP"))
    private let engine = AVAudioEngine()
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var task: SFSpeechRecognitionTask?
    private var restartTimer: Timer?
    private var wantListening = false

    /// 「もち」単体は「もちろん」等に誤反応するので、呼びかけ形だけを対象にする。
    private static let keywords = ["ねえもち", "ねぇもち", "もちさん", "おーいもち", "もちきいて"]

    static func requestAuthorization() async -> Bool {
        let status = await withCheckedContinuation { (cont: CheckedContinuation<SFSpeechRecognizerAuthorizationStatus, Never>) in
            SFSpeechRecognizer.requestAuthorization { cont.resume(returning: $0) }
        }
        return status == .authorized
    }

    func start() {
        wantListening = true
        beginSession()
    }

    func stop() {
        wantListening = false
        endSession()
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
                    if let result, Self.matches(result.bestTranscription.formattedString) {
                        GadgetLog.shared.add("wake: キーワードを検出")
                        self.stop()
                        self.onWake?()
                        return
                    }
                    if error != nil || (result?.isFinal ?? false) {
                        self.endSession()
                        if self.wantListening { self.beginSession() }
                    }
                }
            }
            let input = engine.inputNode
            let format = input.outputFormat(forBus: 0)
            input.removeTap(onBus: 0)
            input.installTap(onBus: 0, bufferSize: 1024, format: format) { [weak request] buffer, _ in
                request?.append(buffer)
            }
            engine.prepare()
            try engine.start()
            isListening = true
            restartTimer?.invalidate()
            restartTimer = Timer.scheduledTimer(withTimeInterval: 45, repeats: false) { [weak self] _ in
                guard let self, self.wantListening else { return }
                self.endSession()
                self.beginSession()
            }
        } catch {
            GadgetLog.shared.add("wake: 開始失敗 \(error.localizedDescription)")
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

    static func matches(_ text: String) -> Bool {
        let normalized = text.filter { !$0.isWhitespace && !"、。,!！?？".contains($0) }
        return keywords.contains { normalized.contains($0) }
    }
}
