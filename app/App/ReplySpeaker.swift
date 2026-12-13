import AVFoundation
import Foundation
import IrodoriTTSV5

/// お返事テキストを、端末内の Irodori-TTS v5 Small MF (Core ML) で読み上げる係。
///
/// 任意機能 (opt-in): アプリバンドルに参照音声 `reply-reference.wav` が
/// 置かれている場合だけ有効になる。参照音声は利用者が自分の声素材を
/// 用意して置くもので、このリポジトリには含めない。置かれていない場合は
/// 何もせず、モデル取得も行わない (テキスト表示のみで従来どおり動く)。
///
/// モデルの本体はアプリに同梱せず、初回だけ Hugging Face の配布元から
/// 取得して Application Support に置く (SDK の IrodoriV5ModelStore が
/// 検証まで面倒を見る)。
///
/// 声は付加機能で、テキスト表示が正。モデル未取得・参照音声なし・合成失敗の
/// ときはログだけ残して静かに諦める。
/// 設定はこの1か所だけ: 読み上げに使う参照音声の、アプリバンドル内のリソース名。
private let replyReferenceResourceName = "reply-reference"

/// SDK の IrodoriV5Engine は iOS 18 以降専用のため、この係も iOS 18 以降に限る。
/// 呼び出し側は #available で囲う (プロジェクトの deployment target は
/// iOS 17 のまま変えない)。
@available(iOS 18.0, *)
@MainActor
final class ReplySpeaker: NSObject, AVAudioPlayerDelegate {
    static let shared = ReplySpeaker()

    private var player: AVAudioPlayer?
    private var currentTempFile: URL?
    private var engine: IrodoriV5Engine?
    private var synthesisTask: Task<Void, Never>?

    /// 再生前の経路設定 (routePlaybackToSpeaker) を実際に行ったかどうか。
    /// 行っていないときは、復旧処理で音響セッションに一切触らない。
    private var didConfigurePlaybackRoute = false

    private override init() { super.init() }

    /// 参照音声がバンドルに置かれているかどうか (機能の有効/無効)。
    private var isEnabled: Bool {
        Bundle.main.url(forResource: replyReferenceResourceName, withExtension: "wav") != nil
    }

    /// 読み上げを始める。再生中・合成中なら止めてから新しい文を読む。
    /// 参照音声が無い場合は機能自体が無効なので、何もしない。
    func speak(_ text: String) {
        guard isEnabled else { return }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        stop()
        synthesisTask = Task { [weak self] in
            guard let self else { return }
            do {
                let wav = try await self.synthesizeToTempFile(trimmed)
                try Task.checkCancellation()
                self.currentTempFile = wav
                let p = try AVAudioPlayer(contentsOf: wav)
                p.delegate = self
                self.player = p
                self.routePlaybackToSpeaker()
                p.play()
            } catch is CancellationError {
                // stop() で中断された。何もしない。
            } catch {
                GadgetLog.shared.add("tts: 読み上げできませんでした (\(error.localizedDescription))")
            }
        }
    }

    /// 再生と合成を止める (録音開始時に呼ばれる)。
    /// 読み上げが無効 (参照音声なし) のときは、音響セッションに一切触らない。
    func stop() {
        synthesisTask?.cancel()
        synthesisTask = nil
        player?.stop()
        player = nil
        discardTempFile()
        guard isEnabled else { return }
        restoreOutputRoute()
    }

    /// 合成した一時ファイルは、再生が終わったら (または止めたら) 消す。
    private func discardTempFile() {
        if let url = currentTempFile {
            try? FileManager.default.removeItem(at: url)
            currentTempFile = nil
        }
    }

    /// 再生が受話口に出ないよう、音響セッションを整える。
    ///
    /// 録音側 (VoiceRecorder) は .playAndRecord をスピーカー指定なしで
    /// 設定するため、その構成のままだと再生は受話口に出てしまう。
    /// 再生の前にカテゴリを .defaultToSpeaker つきで設定し直すと、
    /// 既定の出力先が本体スピーカーになる (イヤホン等の外部出力が
    /// つながっていれば、そちらが優先される)。録音は開始のたびに
    /// 録音側がカテゴリを設定し直すので、録音側の構成は壊れない。
    private func routePlaybackToSpeaker() {
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playAndRecord, mode: .default, options: [.defaultToSpeaker])
        try? session.setActive(true)
        didConfigurePlaybackRoute = true
    }

    /// routePlaybackToSpeaker() で付けた .defaultToSpeaker を、再生の
    /// 終了・停止時に外してカテゴリを元の構成へ戻す。経路設定を実際に
    /// 行ったときだけ実行し、それ以外のときは音響セッションに触らない。
    private func restoreOutputRoute() {
        guard didConfigurePlaybackRoute else { return }
        didConfigurePlaybackRoute = false
        try? AVAudioSession.sharedInstance().setCategory(.playAndRecord, mode: .default, options: [])
    }

    private func synthesizeToTempFile(_ text: String) async throws -> URL {
        let engine = try await preparedEngine()
        guard let reference = Bundle.main.url(forResource: replyReferenceResourceName, withExtension: "wav") else {
            throw NSError(domain: "ReplySpeaker", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "参照音声 (\(replyReferenceResourceName).wav) がありません"])
        }
        let request = IrodoriV5Request(text: text, referenceURL: reference)
        let result = try await engine.synthesize(request)
        let out = FileManager.default.temporaryDirectory
            .appendingPathComponent("reply-\(UUID().uuidString).wav")
        try result.writeWAV(to: out)
        return out
    }

    private func preparedEngine() async throws -> IrodoriV5Engine {
        if let engine { return engine }
        let support = try FileManager.default.url(for: .applicationSupportDirectory,
                                                  in: .userDomainMask,
                                                  appropriateFor: nil, create: true)
        let store = IrodoriV5ModelStore(directory: support.appendingPathComponent("IrodoriV5", isDirectory: true))
        let installed: IrodoriV5InstalledModel
        if let existing = store.installed(.int8) {
            installed = existing
        } else {
            GadgetLog.shared.add("tts: モデルを取得します (初回だけ、約1.46GiB)")
            installed = try await store.install(.int8)
        }
        let e = IrodoriV5Engine(modelDirectory: installed.directory)
        engine = e
        return e
    }

    func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        if self.player === player {
            self.player = nil
            discardTempFile()
            restoreOutputRoute()
        }
    }
}
