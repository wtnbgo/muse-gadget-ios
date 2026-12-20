import Foundation
import WebKit

/// chibi-tts + chibi-yomi (Simulacra, Apache-2.0) による端末内読み上げ。
/// モデルと WASM ランタイムを同梱し、隠し WKWebView の中で合成する。
/// 合計約10MB、設定不要。声は yamato / mio。
@MainActor
final class ChibiTTS: NSObject, WKScriptMessageHandler {
    static let shared = ChibiTTS()

    private var webView: WKWebView?
    private var nextID = 0
    private var pending: [Int: CheckedContinuation<Data, Error>] = [:]
    private var readyContinuation: CheckedContinuation<Void, Error>?
    private var isReady = false

    enum ChibiError: Error { case message(String) }

    private func ensureWebView() throws {
        guard webView == nil else { return }
        guard let dir = Bundle.main.url(forResource: "chibi", withExtension: nil)
                ?? Bundle.main.resourceURL?.appendingPathComponent("chibi") else {
            throw ChibiError.message("chibi resources not found")
        }
        let config = WKWebViewConfiguration()
        config.setURLSchemeHandler(ChibiSchemeHandler(root: dir), forURLScheme: "chibi")
        config.userContentController.add(self, name: "chibi")
        let view = WKWebView(frame: .zero, configuration: config)
        view.isHidden = true
        webView = view
        view.load(URLRequest(url: URL(string: "chibi://local/index.html")!))
    }

    private func waitReady() async throws {
        try ensureWebView()
        if isReady { return }
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
            readyContinuation = c
        }
    }

    /// テキストを合成して WAV (16bit PCM) を返す。
    func synthesize(text: String, voice: String) async throws -> Data {
        try await waitReady()
        guard let webView else { throw ChibiError.message("webview missing") }
        nextID += 1
        let id = nextID
        let payload: [String: Any] = ["id": id, "text": text, "voice": voice]
        let json = String(data: try JSONSerialization.data(withJSONObject: payload), encoding: .utf8)!
        return try await withCheckedThrowingContinuation { c in
            pending[id] = c
            webView.evaluateJavaScript("speak(\(json).id, \(json).text, \(json).voice)") { _, error in
                if let error {
                    Task { @MainActor in
                        self.pending.removeValue(forKey: id)?
                            .resume(throwing: ChibiError.message(error.localizedDescription))
                    }
                }
            }
        }
    }

    nonisolated func userContentController(
        _ userContentController: WKUserContentController,
        didReceive message: WKScriptMessage
    ) {
        guard let body = message.body as? [String: Any],
              let type = body["type"] as? String else { return }
        Task { @MainActor in
            switch type {
            case "ready":
                isReady = true
                readyContinuation?.resume()
                readyContinuation = nil
                GadgetLog.shared.add("chibi: 準備完了")
            case "audio":
                guard let id = body["id"] as? Int,
                      let b64 = body["pcmBase64"] as? String,
                      let pcm = Data(base64Encoded: b64),
                      let rate = body["sampleRate"] as? Int else { return }
                pending.removeValue(forKey: id)?.resume(returning: Self.wav(pcm: pcm, sampleRate: rate))
            case "error":
                let text = body["message"] as? String ?? "unknown"
                GadgetLog.shared.add("chibi: エラー \(text)")
                if let id = body["id"] as? Int, id >= 0 {
                    pending.removeValue(forKey: id)?.resume(throwing: ChibiError.message(text))
                } else {
                    readyContinuation?.resume(throwing: ChibiError.message(text))
                    readyContinuation = nil
                }
            default:
                break
            }
        }
    }

    private static func wav(pcm: Data, sampleRate: Int) -> Data {
        var data = Data()
        func append32(_ v: UInt32) { var x = v.littleEndian; data.append(Data(bytes: &x, count: 4)) }
        func append16(_ v: UInt16) { var x = v.littleEndian; data.append(Data(bytes: &x, count: 2)) }
        data.append("RIFF".data(using: .ascii)!)
        append32(UInt32(36 + pcm.count))
        data.append("WAVEfmt ".data(using: .ascii)!)
        append32(16); append16(1); append16(1)
        append32(UInt32(sampleRate)); append32(UInt32(sampleRate * 2))
        append16(2); append16(16)
        data.append("data".data(using: .ascii)!)
        append32(UInt32(pcm.count))
        data.append(pcm)
        return data
    }
}

/// 同梱した chibi/ 配下を chibi://local/<path> で配信する。
private final class ChibiSchemeHandler: NSObject, WKURLSchemeHandler {
    private let root: URL
    init(root: URL) { self.root = root }

    func webView(_ webView: WKWebView, start urlSchemeTask: WKURLSchemeTask) {
        guard let url = urlSchemeTask.request.url else {
            urlSchemeTask.didFailWithError(URLError(.badURL)); return
        }
        let path = url.path.hasPrefix("/") ? String(url.path.dropFirst()) : url.path
        let file = root.appendingPathComponent(path)
        guard let data = try? Data(contentsOf: file) else {
            urlSchemeTask.didFailWithError(URLError(.fileDoesNotExist)); return
        }
        let mime: String
        switch file.pathExtension {
        case "html": mime = "text/html"
        case "js", "mjs": mime = "text/javascript"
        case "wasm": mime = "application/wasm"
        case "tsv": mime = "text/tab-separated-values"
        default: mime = "application/octet-stream"
        }
        let response = HTTPURLResponse(
            url: url, statusCode: 200, httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": mime, "Content-Length": "\(data.count)"])!
        urlSchemeTask.didReceive(response)
        urlSchemeTask.didReceive(data)
        urlSchemeTask.didFinish()
    }

    func webView(_ webView: WKWebView, stop urlSchemeTask: WKURLSchemeTask) {}
}
