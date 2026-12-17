import AVFoundation
import Foundation

/// マイクから WAV (16kHz / モノラル / 16bit) で録音する最小レコーダ。
/// 公式 send_voice の上限は 2MiB なので、55 秒で自動停止する (16kHz×2B×55s ≒ 1.76MB)。
/// 録音中はメータリングで入力レベルを levels に流し、波形表示に使う。
///
/// 止め方は2通りある:
/// - 押しっぱなし (はなすボタン): 押している間だけ録音し、離したら止める。
///   無音検知は使わない (長さはユーザーが決める)。55秒上限だけは
///   onAutoStop で知らせる。
/// - 自動 (写真+音声質問、キーワード呼びかけ): 話し終わりを検知する。
///   声を検知した後、無音が約1.4秒続いたら自動で止めて送信に回す
///   (onAutoStop)。逆に、8秒たっても声が出なければ送らずに破棄する
///   (onAutoCancel。呼びかけの誤爆や無言のとき用)。
final class VoiceRecorder: NSObject, ObservableObject, AVAudioRecorderDelegate {
    private var recorder: AVAudioRecorder?
    private var fileURL: URL?
    private var meterTimer: Timer?
    var onAutoStop: (() -> Void)?
    var onAutoCancel: (() -> Void)?

    // 無音検知のパラメータ (50ms ごとにサンプリング)
    private static let speechThreshold: CGFloat = 0.22
    private static let silenceThreshold: CGFloat = 0.15
    private static let trailingSilenceSamples = 28   // ≒1.4秒
    private static let noSpeechLimitSamples = 160    // ≒8秒
    /// 声らしい入力を検知したか。押しっぱなしを離したとき、無言なら
    /// 送らずに破棄する判定に使う。
    private(set) var hasSpoken = false
    /// 無音検知で自動停止するか (自動モード)。押しっぱなしでは false。
    private var silenceAutoStop = true
    private var silentSamples = 0
    private var totalSamples = 0
    private var autoStopFired = false

    /// 波形表示用のレベル履歴 (0...1、古い順、最大40点 ≒ 2秒分)。
    @Published private(set) var levels: [CGFloat] = []

    var isRecording: Bool { recorder?.isRecording ?? false }

    /// マイク許可を要求する (許可済みなら即 true)。
    func requestPermission() async -> Bool {
        await withCheckedContinuation { continuation in
            AVAudioSession.sharedInstance().requestRecordPermission { granted in
                continuation.resume(returning: granted)
            }
        }
    }

    /// 録音開始。silenceAutoStop が true なら話し終わり/無言を検知して
    /// onAutoStop / onAutoCancel を呼ぶ。false (押しっぱなし) なら
    /// 55秒上限の onAutoStop だけが来る。
    func start(silenceAutoStop: Bool = true) throws {
        self.silenceAutoStop = silenceAutoStop
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.playAndRecord, mode: .default)
        try session.setActive(true)

        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("voice_note.wav")
        let settings: [String: Any] = [
            AVFormatIDKey: Int(kAudioFormatLinearPCM),
            AVSampleRateKey: 16_000.0,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsFloatKey: false,
        ]
        let rec = try AVAudioRecorder(url: url, settings: settings)
        rec.delegate = self
        rec.isMeteringEnabled = true
        rec.record(forDuration: 55)
        recorder = rec
        fileURL = url
        levels = []
        hasSpoken = false
        silentSamples = 0
        totalSamples = 0
        autoStopFired = false
        meterTimer?.invalidate()
        meterTimer = Timer.scheduledTimer(withTimeInterval: 0.05, repeats: true) { [weak self] _ in
            self?.sampleLevel()
        }
    }

    private func sampleLevel() {
        guard let rec = recorder, rec.isRecording else { return }
        rec.updateMeters()
        // averagePower は -160...0 dB。会話音声は概ね -50...0 に入るので正規化する。
        let db = rec.averagePower(forChannel: 0)
        let normalized = max(0, min(1, (CGFloat(db) + 50) / 45))
        levels.append(normalized)
        if levels.count > 40 { levels.removeFirst(levels.count - 40) }

        // 話し終わり / 無言 の検知
        totalSamples += 1
        if normalized >= Self.speechThreshold {
            hasSpoken = true
            silentSamples = 0
        } else if normalized < Self.silenceThreshold {
            silentSamples += 1
        } else {
            silentSamples = 0
        }
        guard silenceAutoStop, !autoStopFired else { return }
        if hasSpoken, silentSamples >= Self.trailingSilenceSamples {
            autoStopFired = true
            meterTimer?.invalidate()
            meterTimer = nil
            onAutoStop?()
        } else if !hasSpoken, totalSamples >= Self.noSpeechLimitSamples {
            autoStopFired = true
            meterTimer?.invalidate()
            meterTimer = nil
            onAutoCancel?()
        }
    }

    /// 録音を止めて WAV データを返す。
    func stop() -> Data? {
        meterTimer?.invalidate()
        meterTimer = nil
        recorder?.stop()
        recorder = nil
        try? AVAudioSession.sharedInstance().setActive(false)
        guard let fileURL else { return nil }
        return try? Data(contentsOf: fileURL)
    }

    func audioRecorderDidFinishRecording(_ recorder: AVAudioRecorder, successfully flag: Bool) {
        // record(forDuration:) の上限に達した自動停止
        if recorder.isRecording == false {
            meterTimer?.invalidate()
            meterTimer = nil
            onAutoStop?()
        }
    }
}
