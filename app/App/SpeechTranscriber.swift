import Foundation
import Speech

/// 録音した WAV を端末の音声認識で文字起こしする (写真+音声質問用)。
/// 写真を撮った後に声で質問し、その文を写真への質問文として送るために使う。
enum SpeechTranscriber {
    static func transcribe(wavData: Data) async -> String? {
        if SFSpeechRecognizer.authorizationStatus() != .authorized {
            _ = await WakeWordListener.requestAuthorization()
            guard SFSpeechRecognizer.authorizationStatus() == .authorized else { return nil }
        }
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("voice_for_transcribe.wav")
        do {
            try wavData.write(to: url)
        } catch {
            return nil
        }
        defer { try? FileManager.default.removeItem(at: url) }
        guard let recognizer = SFSpeechRecognizer(locale: Locale(identifier: "ja-JP")),
              recognizer.isAvailable else { return nil }
        let request = SFSpeechURLRecognitionRequest(url: url)
        if recognizer.supportsOnDeviceRecognition {
            request.requiresOnDeviceRecognition = true
        }
        return await withCheckedContinuation { continuation in
            let box = ResumeBox()
            recognizer.recognitionTask(with: request) { result, error in
                if let result, result.isFinal {
                    box.resume(continuation, with: result.bestTranscription.formattedString)
                } else if error != nil {
                    box.resume(continuation, with: nil)
                }
            }
            // 万一どちらも返らない場合の保険
            DispatchQueue.main.asyncAfter(deadline: .now() + 20) {
                box.resume(continuation, with: nil)
            }
        }
    }

    /// continuation を一度だけ resume するための箱。
    private final class ResumeBox {
        private var done = false
        func resume(_ continuation: CheckedContinuation<String?, Never>, with value: String?) {
            guard !done else { return }
            done = true
            continuation.resume(returning: value)
        }
    }
}
