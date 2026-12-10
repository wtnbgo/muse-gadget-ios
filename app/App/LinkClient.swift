import Foundation

/// 自分の Muse (VM) へのリンククライアント。
/// 公式 link_client.py / muse_api.py を仕様として再実装した PoC 版:
/// fetch_vms → Noise WS → link.register → /chat/subscribe + /chat/stream で1往復。
final class LinkClient {
    struct VM {
        var vmID: String
        var vmName: String
        var authToken: String
        var isDefault: Bool
    }

    enum LinkError: Error, CustomStringConvertible {
        case http(Int)
        case badResponse
        case timeout
        case closed
        case stage(String, Error)

        var description: String {
            switch self {
            case .http(let code): return "HTTP \(code)"
            case .badResponse: return "応答の形式が想定と違いました"
            case .timeout: return "タイムアウト"
            case .closed: return "接続が閉じました"
            case .stage(let name, let underlying):
                return "\(name): \((underlying as? LinkError)?.description ?? underlying.localizedDescription)"
            }
        }
    }

    private var task: URLSessionWebSocketTask?
    private var transport: NoiseTransport?
    private var receiveTask: Task<Void, Never>?

    private var controlStreamID: Int64 = 0
    private var controlBuffer = Data()
    private var registerID = ""
    private var registerContinuation: CheckedContinuation<Void, Error>?

    private struct PendingRequest {
        var status: Int = 0
        var body = Data()
        var continuation: CheckedContinuation<(Int, Data), Error>?
        var statusContinuation: CheckedContinuation<Int, Error>?
        var onChunk: ((Data) -> Void)?
    }
    private var pending: [Int64: PendingRequest] = [:]
    private let lock = NSLock()

    var nodeID: String = ""
    var displayName: String = "MuseGadgetSE2"
    var version: String = "999.0.0"
    /// device.guide の Markdown (4096 バイト以内)。設定すると commands_v2 に
    /// device.guide を載せ、invoke にも応答する。
    var guide: String?

    // MARK: - VM discovery

    /// GET {apiBase}/fetch_vms (Bearer = ペアリングで得た access_token)
    static func fetchVMs(apiBase: String, accessToken: String) async throws -> [VM] {
        let base = apiBase.isEmpty ? "https://api.muse.ai" : apiBase
        var request = URLRequest(url: URL(string: base + "/fetch_vms")!)
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        request.setValue("1.0.0", forHTTPHeaderField: "X-API-Version")
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
            throw LinkError.http((response as? HTTPURLResponse)?.statusCode ?? -1)
        }
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let list = root["vm_list"] as? [[String: Any]]
        else { throw LinkError.badResponse }
        // probe (アバター同期の調査): 構造だけをログに残す。トークン値は出さない。
        GadgetLog.shared.add("probe: fetch_vms root keys \(root.keys.sorted())")
        for entry in list {
            GadgetLog.shared.add("probe: vm keys \(entry.keys.sorted())")
            for (key, value) in entry where key.contains("avatar") || key.contains("image") || key.contains("icon") {
                GadgetLog.shared.add("probe: vm \(key) = \(value)")
            }
        }
        return list.compactMap { entry in
            let url = (entry["vm_ws_url"] as? String) ?? (entry["vm_url"] as? String)
            guard let token = entry["vm_auth_token"] as? String, url != nil else { return nil }
            return VM(
                vmID: (entry["vm_id"] as? String) ?? "",
                vmName: (entry["vm_name"] as? String) ?? "",
                authToken: token,
                isDefault: (entry["is_default"] as? Bool) ?? (entry["default"] as? Bool) ?? false)
        }
    }

    // MARK: - Connect

    func connect(noiseHost: String, vm: VM) async throws {
        let host = noiseHost.isEmpty ? "hatch.metaaivm.com" : noiseHost
        let vmID = vm.vmID.isEmpty ? vm.vmName : vm.vmID
        // vm_id のハイフンを %2D にエンコードするとサーバが VM を引けず
        // アップグレードを拒否する (公式 quote の safe 集合に合わせる)。
        var components = URLComponents()
        components.scheme = "wss"
        components.host = host
        components.path = "/v1/noise"
        components.queryItems = [URLQueryItem(name: "vm_id", value: vmID)]
        var request = URLRequest(url: components.url!)
        request.setValue("Bearer \(vm.authToken)", forHTTPHeaderField: "Authorization")
        let task = URLSession.shared.webSocketTask(with: request)
        self.task = task
        task.resume()

        // Noise XX ハンドシェイク (生の WS バイナリフレームでやり取りする)
        let initiator = NoiseXXInitiator()
        initiator.initialize()
        do {
            try await task.send(.data(initiator.writeMessage1()))
            let msg2 = try await receiveBinary()
            try initiator.readMessage2(msg2)
            try await task.send(.data(try initiator.writeMessage3()))
        } catch {
            throw LinkError.stage("Noise ハンドシェイク", error)
        }
        let (send, receive) = initiator.split()
        transport = NoiseTransport(send: send, receive: receive)

        startReceiveLoop()
        do {
            try await openControlStreamAndRegister()
        } catch {
            throw LinkError.stage("link.register", error)
        }
    }

    func disconnect() {
        receiveTask?.cancel()
        task?.cancel(with: .goingAway, reason: nil)
        task = nil
        transport = nil
    }

    private func receiveBinary() async throws -> Data {
        guard let task else { throw LinkError.closed }
        switch try await task.receive() {
        case .data(let data): return data
        case .string: throw LinkError.badResponse
        @unknown default: throw LinkError.badResponse
        }
    }

    private func startReceiveLoop() {
        receiveTask = Task { [weak self] in
            guard let self else { return }
            while !Task.isCancelled {
                do {
                    let data = try await self.receiveBinary()
                    self.handleEncryptedFrame(data)
                } catch {
                    break
                }
            }
        }
    }

    // MARK: - Control stream

    private func openControlStreamAndRegister() async throws {
        guard let transport else { throw LinkError.closed }
        let (streamID, frames) = try transport.startStreamRequest(
            verb: "POST", path: "/api/gadget/control",
            service: ServiceTypeValue.gadget, headers: [])
        controlStreamID = streamID
        try await sendFrames(frames)
        registerID = UUID().uuidString
        let message: [String: Any] = [
            "type": "req",
            "id": registerID,
            "method": "link.register",
            "params": [
                "node_id": nodeID,
                "display_name": displayName,
                "platform": "ios",
                "version": version,
                "device_family": "gadget",
                "model_id": "iphone-se2-gadget",
                "metadata": ["model_name": "iPhone SE2"],
                "is_wakeup_supported": false,
                "commands_v2": commandsV2,
            ],
        ]
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            lock.lock()
            registerContinuation = continuation
            lock.unlock()
            Task {
                do {
                    try await self.sendControlMessage(message)
                    // ACK が来なければタイムアウト
                    try await Task.sleep(nanoseconds: 20_000_000_000)
                    self.lock.lock()
                    let pending = self.registerContinuation
                    self.registerContinuation = nil
                    self.lock.unlock()
                    pending?.resume(throwing: LinkError.timeout)
                } catch {
                    // 登録完了済みなら何もしない
                }
            }
        }
    }

    private func sendControlMessage(_ message: [String: Any]) async throws {
        guard let transport else { throw LinkError.closed }
        let json = try JSONSerialization.data(withJSONObject: message)
        var framed = Data()
        var length = UInt32(json.count)
        withUnsafeBytes(of: &length) { framed.append(contentsOf: $0) }  // little-endian (x86/ARM 前提)
        framed.append(json)
        let frames = try transport.encryptBodyChunk(
            streamID: controlStreamID, data: framed,
            service: ServiceTypeValue.gadget, endBody: false)
        try await sendFrames(frames)
    }

    private func handleControlData(_ data: Data) {
        controlBuffer.append(data)
        while controlBuffer.count >= 4 {
            let length = controlBuffer.prefix(4).withUnsafeBytes {
                $0.loadUnaligned(as: UInt32.self)
            }
            guard controlBuffer.count >= 4 + Int(length) else { break }
            let raw = controlBuffer.subdata(in: 4..<4 + Int(length))
            controlBuffer.removeSubrange(0..<4 + Int(length))
            if raw.isEmpty { continue }
            guard let message = try? JSONSerialization.jsonObject(with: raw) as? [String: Any] else { continue }
            handleControlMessage(message)
        }
    }

    private func handleControlMessage(_ message: [String: Any]) {
        if message["id"] as? String == registerID, message["method"] == nil {
            // probe (アバター同期の調査): 登録応答の構造だけを残す
            GadgetLog.shared.add("probe: register ack keys \(message.keys.sorted())")
            for field in ["result", "payload", "agent", "identity"] {
                if let nested = message[field] as? [String: Any] {
                    GadgetLog.shared.add("probe: register ack \(field) keys \(nested.keys.sorted())")
                    for (key, value) in nested where key.contains("avatar") || key.contains("image") || key.contains("icon") || key.contains("name") {
                        GadgetLog.shared.add("probe: register ack \(field).\(key) = \(value)")
                    }
                }
            }
            lock.lock()
            let continuation = registerContinuation
            registerContinuation = nil
            lock.unlock()
            if message["error"] != nil || (message["ok"] as? Bool) == false {
                continuation?.resume(throwing: LinkError.badResponse)
            } else {
                continuation?.resume()
            }
            return
        }
        if let method = message["method"] as? String, method != "link.invoke" {
            // probe (アバター同期の調査): invoke 以外の制御メッセージの種類を残す
            GadgetLog.shared.add("probe: control method \(method) keys \(message.keys.sorted())")
        }
        if message["method"] as? String == "link.unpaired" {
            GadgetLog.shared.add("link: link.unpaired を受信")
        }
        if message["method"] as? String == "link.invoke", let invokeID = message["id"] as? String {
            let command = message["command"] as? String ?? ""
            GadgetLog.shared.add("link: invoke \(command)")
            Task {
                if command == "device.guide", let guide {
                    try? await self.sendControlMessage([
                        "method": "link.result", "id": invokeID,
                        "ok": true,
                        "payload": ["format": "markdown", "guide": guide],
                    ])
                } else {
                    try? await self.sendControlMessage([
                        "method": "link.result", "id": invokeID,
                        "ok": false, "error": "unsupported command",
                    ])
                }
            }
        }
    }

    private var commandsV2: [String: Any] {
        guard guide != nil else { return [:] }
        return [
            "device.guide": [
                "description": "This device's usage guide (Markdown): what it is, its controls and limits.",
                "required": [String: Any](),
                "optional": [String: Any](),
            ],
        ]
    }

    // MARK: - HTTP over Noise

    private func sendFrames(_ frames: [Data]) async throws {
        guard let task else { throw LinkError.closed }
        for frame in frames {
            try await task.send(.data(frame))
        }
    }

    /// 完結型リクエスト。応答は (status, body)。
    private func request(verb: String, path: String, body: Data, service: Int, headers: [HTTPHeaderField]) async throws -> (Int, Data) {
        guard let transport else { throw LinkError.closed }
        let (streamID, frames) = try transport.encryptHTTPRequest(
            verb: verb, path: path, body: body, service: service, headers: headers)
        return try await withCheckedThrowingContinuation { continuation in
            lock.lock()
            pending[streamID] = PendingRequest(continuation: continuation)
            lock.unlock()
            Task {
                do { try await self.sendFrames(frames) } catch {
                    self.lock.lock()
                    let p = self.pending.removeValue(forKey: streamID)
                    self.lock.unlock()
                    p?.continuation?.resume(throwing: error)
                }
            }
        }
    }

    /// ストリーミング応答リクエスト (購読用)。応答ステータスが届くまで待ち、
    /// 2xx でなければ http エラーを投げる。チャンクは onChunk に流れる。
    private func streamingRequest(verb: String, path: String, body: Data, service: Int, headers: [HTTPHeaderField], onChunk: @escaping (Data) -> Void) async throws -> Int64 {
        guard let transport else { throw LinkError.closed }
        let (streamID, frames) = try transport.encryptHTTPRequest(
            verb: verb, path: path, body: body, service: service, headers: headers)
        let status: Int = try await withCheckedThrowingContinuation { continuation in
            lock.lock()
            pending[streamID] = PendingRequest(statusContinuation: continuation, onChunk: onChunk)
            lock.unlock()
            Task {
                do { try await self.sendFrames(frames) } catch {
                    self.lock.lock()
                    let p = self.pending.removeValue(forKey: streamID)
                    self.lock.unlock()
                    p?.statusContinuation?.resume(throwing: error)
                }
            }
        }
        guard (200..<300).contains(status) else {
            lock.lock()
            pending.removeValue(forKey: streamID)
            lock.unlock()
            throw LinkError.http(status)
        }
        return streamID
    }

    private func handleEncryptedFrame(_ data: Data) {
        guard let transport else { return }
        let frame: DecryptedServiceFrame?
        do { frame = try transport.decryptFrame(data) } catch { return }
        guard let frame else { return }
        switch frame.kind {
        case .response(let status, _, let body, let endBody):
            lock.lock()
            var p = pending[frame.streamID]
            var statusContinuation: CheckedContinuation<Int, Error>?
            if p != nil {
                p!.status = status
                p!.body.append(body)
                statusContinuation = p!.statusContinuation
                p!.statusContinuation = nil
                pending[frame.streamID] = p
            }
            lock.unlock()
            statusContinuation?.resume(returning: status)
            if frame.streamID == controlStreamID {
                if !body.isEmpty { handleControlData(body) }
            } else if let p {
                if !body.isEmpty { p.onChunk?(body) }
                if endBody { finishRequest(streamID: frame.streamID) }
            }
        case .bodyChunk(let chunk, let endBody):
            if frame.streamID == controlStreamID {
                if !chunk.isEmpty { handleControlData(chunk) }
            } else {
                lock.lock()
                let p = pending[frame.streamID]
                if p != nil {
                    var updated = p!
                    updated.body.append(chunk)
                    pending[frame.streamID] = updated
                }
                lock.unlock()
                if !chunk.isEmpty { p?.onChunk?(chunk) }
                if endBody { finishRequest(streamID: frame.streamID) }
            }
        case .reset:
            lock.lock()
            let p = pending.removeValue(forKey: frame.streamID)
            lock.unlock()
            p?.continuation?.resume(throwing: LinkError.closed)
            p?.statusContinuation?.resume(throwing: LinkError.closed)
        }
    }

    private func finishRequest(streamID: Int64) {
        lock.lock()
        let p = pending.removeValue(forKey: streamID)
        lock.unlock()
        if let continuation = p?.continuation {
            continuation.resume(returning: (p?.status ?? 0, p?.body ?? Data()))
        }
        if let statusContinuation = p?.statusContinuation {
            statusContinuation.resume(returning: p?.status ?? 0)
        }
    }

    // MARK: - Chat

    /// テキストメッセージを送り、自分の Muse の回答テキストを待つ。
    func sendChatAndWaitReply(text: String, sessionID: String, timeoutSeconds: Double = 120) async throws -> String {
        let chatBody = try JSONSerialization.data(withJSONObject: [
            "message": text,
            "output_modality": "text",
            "device_id": nodeID,
            "session_id": sessionID,
        ])
        return try await postAndWaitReply(chatBody: chatBody, sessionID: sessionID, timeoutSeconds: timeoutSeconds)
    }

    /// WAV の音声ノートを送り、回答テキストを待つ (公式 send_voice と同形式)。
    func sendVoiceAndWaitReply(wavData: Data, sessionID: String, timeoutSeconds: Double = 120) async throws -> String {
        guard !wavData.isEmpty, wavData.count <= 2 * 1024 * 1024 else { throw LinkError.closed }
        let voice: [String: Any] = [
            "type": "file", "mime_type": "audio/wav", "filename": "voice_note.wav",
            "data_base64": wavData.base64EncodedString(),
        ]
        let chatBody = try JSONSerialization.data(withJSONObject: [
            "message": "",
            "output_modality": "text",
            "device_id": nodeID,
            "session_id": sessionID,
            "items": [voice],
        ])
        return try await postAndWaitReply(chatBody: chatBody, sessionID: sessionID, timeoutSeconds: timeoutSeconds)
    }

    /// /chat/stream へ投稿し、/chat/subscribe のイベントから回答を組み立てる共通処理。
    /// 専用サイドチャット (session_id) を使うことで、イベントの対応付けを単純にする。
    private func postAndWaitReply(chatBody: Data, sessionID: String, timeoutSeconds: Double) async throws -> String {
        let collector = ReplyCollector(sessionID: sessionID)
        let subscribeBody = try JSONSerialization.data(withJSONObject: ["session_id": sessionID])
        func openSubscribe() async throws {
            _ = try await streamingRequest(
                verb: "POST", path: "/chat/subscribe", body: subscribeBody,
                service: ServiceTypeValue.daemon,
                headers: [
                    HTTPHeaderField(key: "Content-Type", value: "application/json"),
                    HTTPHeaderField(key: "Accept", value: "application/x-ndjson"),
                ],
                onChunk: { collector.feed($0) })
        }
        // 公式 send_and_wait と同じ順序: 先に購読を試し、404 (新規チャット)
        // なら送信がチャットを作るので、送信後に購読し直す。
        var subscribed = true
        do {
            try await openSubscribe()
        } catch LinkError.http(404) {
            subscribed = false
        }

        let (status, _) = try await request(
            verb: "POST", path: "/chat/stream", body: chatBody,
            service: ServiceTypeValue.daemon,
            headers: [
                HTTPHeaderField(key: "Content-Type", value: "application/json"),
                HTTPHeaderField(key: "x-request-id", value: UUID().uuidString),
                HTTPHeaderField(key: "x-app-id", value: "musegadget"),
            ])
        guard (200..<300).contains(status) else { throw LinkError.http(status) }

        if !subscribed {
            try await openSubscribe()
        }

        let deadline = Date().addingTimeInterval(timeoutSeconds)
        while Date() < deadline {
            if let reply = collector.finishedReply { return reply }
            try await Task.sleep(nanoseconds: 250_000_000)
        }
        if let partial = collector.bestText { return partial }
        throw LinkError.timeout
    }
}

/// /chat/subscribe の NDJSON イベントから回答テキストを組み立てる簡易版。
private final class ReplyCollector {
    static var probedAssistant = false
    private let sessionID: String
    private var buffer = Data()
    private var streamedByMessage: [String: String] = [:]
    private var order: [String] = []
    private(set) var finishedReply: String?
    private(set) var bestText: String?
    private let lock = NSLock()

    init(sessionID: String) { self.sessionID = sessionID }

    func feed(_ chunk: Data) {
        lock.lock()
        defer { lock.unlock() }
        buffer.append(chunk)
        while let newline = buffer.firstIndex(of: 0x0A) {
            let line = buffer.subdata(in: 0..<newline)
            buffer.removeSubrange(0...newline)
            handleLine(line)
        }
    }

    private func handleLine(_ line: Data) {
        guard let event = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
              event["type"] as? String == "event",
              let name = event["event"] as? String,
              let payload = event["payload"] as? [String: Any]
        else { return }
        let eventSession = (payload["session_id"] as? String) ?? (event["session_id"] as? String)
        guard eventSession == sessionID else { return }
        // probe (アバター同期の調査): 最初の assistant メッセージの構造だけを残す
        if name == "message.assistant", !ReplyCollector.probedAssistant {
            ReplyCollector.probedAssistant = true
            GadgetLog.shared.add("probe: message.assistant payload keys \(payload.keys.sorted())")
            for (key, value) in payload where key.contains("avatar") || key.contains("image") || key.contains("icon") || key.contains("author") {
                GadgetLog.shared.add("probe: message.assistant \(key) = \(value)")
            }
        }
        let messageID = (payload["message_id"] as? String) ?? (event["message_id"] as? String) ?? "default"

        switch name {
        case "delta.text_append":
            if let delta = payload["text"] as? String {
                if streamedByMessage[messageID] == nil { order.append(messageID) }
                streamedByMessage[messageID, default: ""] += delta
                bestText = streamedByMessage[messageID]
            }
        case "delta.message_done", "message.assistant":
            var text = payload["display_text"] as? String
            if text == nil, let content = payload["content"] as? String { text = content }
            if text == nil { text = streamedByMessage[messageID] }
            if let text, !text.isEmpty {
                finishedReply = text
                bestText = text
            } else if name == "delta.message_done", let streamed = streamedByMessage[messageID] {
                finishedReply = streamed
            }
        default:
            break
        }
    }
}
