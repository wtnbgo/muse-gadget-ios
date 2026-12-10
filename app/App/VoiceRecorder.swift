import AVFoundation
import Foundation

/// マイクから WAV (16kHz / モノラル / 16bit) で録音する最小レコーダ。
/// 公式 send_voice の上限は 2MiB なので、55 秒で自動停止する (16kHz×2B×55s ≒ 1.76MB)。
final class VoiceRecorder: NSObject, AVAudioRecorderDelegate {
    private var recorder: AVAudioRecorder?
    private var fileURL: URL?
    var onAutoStop: (() -> Void)?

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
        rec.record(forDuration: 55)
        recorder = rec
        fileURL = url
    }

    /// 録音を止めて WAV データを返す。
    func stop() -> Data? {
        recorder?.stop()
        recorder = nil
        try? AVAudioSession.sharedInstance().setActive(false)
        guard let fileURL else { return nil }
        return try? Data(contentsOf: fileURL)
    }

    func audioRecorderDidFinishRecording(_ recorder: AVAudioRecorder, successfully flag: Bool) {
        // record(forDuration:) の上限に達した自動停止
        if recorder.isRecording == false {
            onAutoStop?()
        }
    }
}
