import AVFoundation
import Foundation

/// マイクから WAV (16kHz / モノラル / 16bit) で録音する最小レコーダ。
/// 公式 send_voice の上限は 2MiB なので、55 秒で自動停止する (16kHz×2B×55s ≒ 1.76MB)。
/// 録音中はメータリングで入力レベルを levels に流し、波形表示に使う。
final class VoiceRecorder: NSObject, ObservableObject, AVAudioRecorderDelegate {
    private var recorder: AVAudioRecorder?
    private var fileURL: URL?
    private var meterTimer: Timer?
    var onAutoStop: (() -> Void)?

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

    func start() throws {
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
