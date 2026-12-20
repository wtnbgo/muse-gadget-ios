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
        case detail(String)
        case stage(String, Error)

        var description: String {
            switch self {
            case .http(let code): return "HTTP \(code)"
            case .badResponse: return "応答の形式が想定と違いました"
            case .timeout: return "タイムアウト"
            case .closed: return "接続が閉じました"
            case .detail(let message): return message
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
        var headers: [HTTPHeaderField] = []
        var body = Data()
        var continuation: CheckedContinuation<(Int, [HTTPHeaderField], Data), Error>?
        var statusContinuation: CheckedContinuation<Int, Error>?
        var onChunk: ((Data) -> Void)?
    }
    private var pending: [Int64: PendingRequest] = [:]
    private let lock = NSLock()

    var nodeID: String = ""
    var displayName: String = "MuseGadget"
    var version: String = "999.0.0"
    /// device.guide の Markdown (4096 バイト以内)。設定すると commands_v2 に
    /// device.guide を載せ、invoke にも応答する。
    var guide: String?
    /// デバイスコマンド (display.text 等) の実行係。GadgetRuntime が設定する。
    /// 返り値は link.result の中身 (ok / payload / error)。
    var onDeviceCommand: ((String, [String: Any]) async -> (ok: Bool, payload: [String: Any]?, error: String?))?
    /// 接続が意図せず切れたときの通知 (死活監視・自動再接続用)。
    var onConnectionLost: (() -> Void)?
    /// 診断表示用: Noise リンクが生きているか。
    var isConnected: Bool { !connectionDead && task != nil }
    /// 診断表示用: 待機中購読が張れているか。
    var isWatching: Bool { watchStreamID != nil }
    private var intentionalClose = false
    /// 接続が死んだか (購読待ちのポーリングを即座に打ち切るため)。
    private var connectionDead = false
    private var pingTask: Task<Void, Never>?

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

    /// POST {apiBase}/device_token/refresh でトークンペアを回転する
    /// (公式 muse_api.py: refresh_device_token と同経路)。
    /// access_token は決して提示しない: サーバが 200 で代替トークンを
    /// 返しても全エンドポイントで拒否される組み合わせがあり、動いている
    /// 資格情報を上書きしてしまうため。
    /// 401 はペアリング喪失 (再ペアリングが必要) として http(401) を投げる。
    /// リダイレクトは公式クライアントでは同一オリジン内・307/308 のみ
    /// 追随するが、URLSession の既定動作に任せる (apiBase は許可リスト済み
    /// の公式ホストのみで、実質リダイレクトは想定していない)。
    static func refreshDeviceToken(apiBase: String, refreshToken: String,
                                   deviceID: String, sdkToken: String)
        async throws -> (accessToken: String, refreshToken: String) {
        let base = apiBase.isEmpty ? "https://api.muse.ai" : apiBase
        // アプリが渡す refresh_token には hatch_refresh: プレフィックスが
        // 既に付いていることがある。二重に付けるとサーバに拒否されるので、
        // 最後の ":" より後ろだけを本体として付け直す。
        let rawRefresh = refreshToken.split(separator: ":").last.map(String.init) ?? refreshToken
        var body: [String: Any] = ["device_id": deviceID]
        if !sdkToken.isEmpty { body["sdk_token"] = sdkToken }
        var request = URLRequest(url: URL(string: base + "/device_token/refresh")!)
        request.httpMethod = "POST"
        request.setValue("Bearer hatch_refresh:\(rawRefresh)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        request.timeoutInterval = 15
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
            throw LinkError.http((response as? HTTPURLResponse)?.statusCode ?? -1)
        }
        guard var root = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { throw LinkError.badResponse }
        if let payload = root["payload"] as? [String: Any] { root = payload }
        guard let accessToken = root["access_token"] as? String, !accessToken.isEmpty,
              let newRefreshToken = root["refresh_token"] as? String, !newRefreshToken.isEmpty
        else { throw LinkError.badResponse }
        return (accessToken, newRefreshToken)
    }

    // MARK: - Connect

    func connect(noiseHost: String, vm: VM) async throws {
        intentionalClose = false
        connectionDead = false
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
            // アップグレード自体が 401 で拒否された場合は、資格情報の
            // 取り直し (fetch_vms のやり直し + 必要ならトークン回転) が
            // 正しい対処なので、呼び出し側が判別できる形で投げる。
            if let http = task.response as? HTTPURLResponse, http.statusCode == 401 {
                throw LinkError.http(401)
            }
            throw LinkError.stage("Noise ハンドシェイク", error)
        }
        let (send, receive) = initiator.split()
        transport = NoiseTransport(send: send, receive: receive)

        startReceiveLoop()
        startPingLoop()
        do {
            try await openControlStreamAndRegister()
        } catch {
            throw LinkError.stage("link.register", error)
        }
    }

    func disconnect() {
        intentionalClose = true
        connectionDead = true
        pingTask?.cancel()
        pingTask = nil
        receiveTask?.cancel()
        task?.cancel(with: .goingAway, reason: nil)
        task = nil
        transport = nil
        failAllPending()
    }

    /// 接続が死んだときに、待ちっぱなしのリクエストを全部エラーで起こす。
    private func failAllPending() {
        lock.lock()
        let all = pending
        pending.removeAll()
        let register = registerContinuation
        registerContinuation = nil
        lock.unlock()
        register?.resume(throwing: LinkError.closed)
        for p in all.values {
            p.continuation?.resume(throwing: LinkError.closed)
            p.statusContinuation?.resume(throwing: LinkError.closed)
        }
    }

    /// 公式クライアントと同じく 20 秒ごとに WS ping を送る。応答が無ければ
    /// エラーになるので、接続を落として受信ループ側の再接続に回す。
    private func startPingLoop() {
        pingTask?.cancel()
        pingTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 20_000_000_000)
                guard let self, let task = self.task, !Task.isCancelled else { return }
                do {
                    try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                        task.sendPing { error in
                            if let error {
                                continuation.resume(throwing: error)
                            } else {
                                continuation.resume()
                            }
                        }
                    }
                } catch {
                    GadgetLog.shared.add("link: ping 失敗 — 接続を落とします")
                    task.cancel(with: .abnormalClosure, reason: nil)
                    return
                }
            }
        }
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
            self.connectionDead = true
            if !self.intentionalClose {
                GadgetLog.shared.add("link: 接続が切れました")
                self.pingTask?.cancel()
                self.failAllPending()
                self.onConnectionLost?()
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
                } else if let handler = self.onDeviceCommand {
                    let params = message["params"] as? [String: Any] ?? [:]
                    let result = await handler(command, params)
                    var reply: [String: Any] = [
                        "method": "link.result", "id": invokeID, "ok": result.ok,
                    ]
                    if let payload = result.payload { reply["payload"] = payload }
                    if let error = result.error { reply["error"] = error }
                    try? await self.sendControlMessage(reply)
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
        func param(_ type: String, _ description: String) -> [String: Any] {
            ["type": type, "description": description]
        }
        var commands: [String: Any] = [
            "display.text": [
                "description": "Show a short text card on this iPhone gadget's home screen. Japanese text is fine. It stays until the owner taps it, a new conversation starts, display.show_animation is called, or duration_ms passes. Only works while the app is in the foreground and connected.",
                "required": ["text": param("string", "Text to show (a few lines at most).")],
                "optional": ["duration_ms": param("integer", "How long to keep it, in ms. Omit or 0 to keep until dismissed.")],
            ],
            "display.draw_url": [
                "description": "Download an https image (JPEG/PNG) and show it on this iPhone gadget's home screen. Portrait images fit best. It stays until the owner taps it, display.show_animation is called, or duration_ms passes. Only works while the app is in the foreground and connected.",
                "required": ["url": param("string", "https:// URL of the image.")],
                "optional": ["duration_ms": param("integer", "How long to keep it, in ms. Omit or 0 to keep until dismissed.")],
            ],
            "display.show_animation": [
                "description": "Clear any pushed text/image card and go back to the avatar home screen.",
                "required": [String: Any](),
                "optional": [String: Any](),
            ],
            "device.health": [
                "description": "Report this gadget's connection health: link state, session subscription (proactive message reception), token age, avatar revision, last proactive message time. No secrets are included.",
                "required": [String: Any](),
                "optional": [String: Any](),
            ],
        ]
        if guide != nil {
            commands["device.guide"] = [
                "description": "This device's usage guide (Markdown): what it is, its controls and limits.",
                "required": [String: Any](),
                "optional": [String: Any](),
            ]
        }
        return commands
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
        let (status, _, data) = try await requestWithHeaders(
            verb: verb, path: path, body: body, service: service, headers: headers)
        return (status, data)
    }

    /// 完結型リクエスト (応答ヘッダ付き)。timeoutSeconds を指定すると、
    /// その時間内に応答が完結しなければ待ちを打ち切って timeout を投げる
    /// (遅れて届いた応答は pending が消えているので捨てられる)。
    private func requestWithHeaders(verb: String, path: String, body: Data, service: Int,
                                    headers: [HTTPHeaderField],
                                    timeoutSeconds: Double? = nil) async throws -> (Int, [HTTPHeaderField], Data) {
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
            if let timeoutSeconds {
                Task {
                    try? await Task.sleep(nanoseconds: UInt64(timeoutSeconds * 1_000_000_000))
                    self.lock.lock()
                    let p = self.pending.removeValue(forKey: streamID)
                    self.lock.unlock()
                    p?.continuation?.resume(throwing: LinkError.timeout)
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
        case .response(let status, let headers, let body, let endBody):
            lock.lock()
            var p = pending[frame.streamID]
            var statusContinuation: CheckedContinuation<Int, Error>?
            if p != nil {
                p!.status = status
                p!.headers = headers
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
            continuation.resume(returning: (p?.status ?? 0, p?.headers ?? [], p?.body ?? Data()))
        }
        if let statusContinuation = p?.statusContinuation {
            statusContinuation.resume(returning: p?.status ?? 0)
        }
    }

    // MARK: - Chat

    /// /chat/stream のリクエストボディ。voiceReply のときは音声モダリティで
    /// 返してもらい (fetchTTS で MP3 が取れる)、読み上げ向けに短い平文を頼む。
    private func chatBody(message: String, sessionID: String, voiceReply: Bool,
                          items: [[String: Any]]? = nil) throws -> Data {
        var body: [String: Any] = [
            "message": message,
            "output_modality": voiceReply ? "voice" : "text",
            "device_id": nodeID,
            "session_id": sessionID,
        ]
        if voiceReply {
            body["device"] = "mcu-wearable"
        }
        if let items { body["items"] = items }
        return try JSONSerialization.data(withJSONObject: body)
    }

    /// テキストメッセージを送り、自分の Muse の回答を待つ。
    /// 返り値は回答テキストと、そのメッセージ ID (音声取得用)。
    func sendChatAndWaitReply(text: String, sessionID: String, voiceReply: Bool = false,
                              timeoutSeconds: Double = 120) async throws -> (text: String, messageIDs: [String]) {
        let body = try chatBody(message: text, sessionID: sessionID, voiceReply: voiceReply)
        return try await postAndWaitReply(chatBody: body, sessionID: sessionID, timeoutSeconds: timeoutSeconds)
    }

    /// 音声モダリティの返信を MP3 で取得する (公式 stream_tts と同経路)。
    /// output_modality="voice" で送った返信にだけ使える。
    func fetchTTS(messageID: String) async throws -> Data {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-._~"))
        let encoded = messageID.addingPercentEncoding(withAllowedCharacters: allowed) ?? messageID
        for prefix in ["/api/voice/tts-stream", "/voice/tts-stream"] {
            let (status, data) = try await request(
                verb: "GET", path: "\(prefix)?message_id=\(encoded)", body: Data(),
                service: ServiceTypeValue.daemon,
                headers: [HTTPHeaderField(key: "Accept", value: "audio/mpeg")])
            if status == 404, prefix == "/api/voice/tts-stream" { continue }
            guard (200..<300).contains(status), !data.isEmpty else {
                throw LinkError.http(status)
            }
            return data
        }
        throw LinkError.http(404)
    }

    /// Muse 側で管理する通知予定 JSON を取得する。
    /// 経路は公式 display.draw_file と同じ /fs/raw/ (Noise セッション越し、
    /// 公開リンク不要)。ファイルが無ければ nil。
    func fetchNotificationSchedule() async throws -> Data? {
        let (status, data) = try await request(
            verb: "GET",
            path: "/fs/raw/workspace/gadget-notifications/schedule.json",
            body: Data(),
            service: ServiceTypeValue.daemon,
            headers: [HTTPHeaderField(key: "Accept", value: "application/json")])
        if status == 404 { return nil }
        guard (200..<300).contains(status) else { throw LinkError.http(status) }
        return data
    }

    /// JPEG 画像を送り、回答テキストを待つ (公式 send_image と同形式、2MiB まで)。
    func sendImageAndWaitReply(jpegData: Data, question: String, sessionID: String,
                               voiceReply: Bool = false,
                               timeoutSeconds: Double = 120) async throws -> (text: String, messageIDs: [String]) {
        guard !jpegData.isEmpty, jpegData.count <= 2 * 1024 * 1024 else { throw LinkError.closed }
        let image: [String: Any] = [
            "type": "file", "mime_type": "image/jpeg", "filename": "photo.jpg",
            "data_base64": jpegData.base64EncodedString(),
        ]
        let body = try chatBody(message: question, sessionID: sessionID,
                                voiceReply: voiceReply, items: [image])
        return try await postAndWaitReply(chatBody: body, sessionID: sessionID, timeoutSeconds: timeoutSeconds)
    }

    /// WAV の音声ノートを送り、回答テキストを待つ (公式 send_voice と同形式)。
    func sendVoiceAndWaitReply(wavData: Data, sessionID: String, voiceReply: Bool = false,
                               timeoutSeconds: Double = 120) async throws -> (text: String, messageIDs: [String]) {
        guard !wavData.isEmpty, wavData.count <= 2 * 1024 * 1024 else { throw LinkError.closed }
        let voice: [String: Any] = [
            "type": "file", "mime_type": "audio/wav", "filename": "voice_note.wav",
            "data_base64": wavData.base64EncodedString(),
        ]
        let body = try chatBody(message: "", sessionID: sessionID,
                                voiceReply: voiceReply, items: [voice])
        return try await postAndWaitReply(chatBody: body, sessionID: sessionID, timeoutSeconds: timeoutSeconds)
    }

    // MARK: - アバター identity (GET /api/gadget/identity)

    /// identity が示す現在のアバター。パスは Gadget サービスでそのまま
    /// GET できる形 (/api/gadget/identity/avatar?...)。
    struct AvatarIdentity {
        /// identity か任意のアバターファイルが変わると変化するリビジョン。
        var updatedMs: Int64?
        /// 静止画パス (light 優先、無ければ dark)。
        var stillPath: String
        /// 静止画コピーの候補サイズ/形式 (still_renditions)。
        var stillRenditionSizes: [Int] = []
        var stillRenditionFormats: [String] = []
        /// 動画バリアント名 → パス (light 優先)。
        var variantPaths: [String: String] = [:]
    }

    enum AvatarIdentityOutcome {
        case ready(AvatarIdentity)
        /// avatar / image が無い (生成中の可能性)。失敗ではない。
        case pending(updatedMs: Int64?)
    }

    enum IdentityFileOutcome {
        case data(Data, etag: String?)
        /// If-None-Match に対する 304。手元のファイルが最新。
        case notModified
    }

    private static let identityFilePrefix = "/api/gadget/identity/avatar?"

    /// GET /api/gadget/identity (Gadget サービス)。公式 ESP32 の
    /// アバター同期と同じ正式経路で、gadget.identity.read スコープが要る。
    /// スコープが無い資格情報では 403 が返る想定 (呼び出し側で
    /// 会話経由同期にフォールバックする)。
    func fetchAvatarIdentity() async throws -> AvatarIdentityOutcome {
        let (status, _, data) = try await requestWithHeaders(
            verb: "GET", path: "/api/gadget/identity", body: Data(),
            service: ServiceTypeValue.gadget,
            headers: [
                HTTPHeaderField(key: "x-request-id", value: UUID().uuidString),
                HTTPHeaderField(key: "x-app-id", value: "musegadget"),
                HTTPHeaderField(key: "Accept", value: "application/json"),
            ],
            timeoutSeconds: 30)
        guard (200..<300).contains(status) else { throw LinkError.http(status) }
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              (root["ok"] as? Bool) == true,
              let result = root["result"] as? [String: Any]
        else { throw LinkError.badResponse }
        let updatedMs = (result["updated_ms"] as? NSNumber)?.int64Value
        guard let avatar = result["avatar"] as? [String: Any],
              let image = avatar["image"] as? [String: Any],
              let stillPath = Self.identityPath(from: image)
        else {
            GadgetLog.shared.add("avatar: identity に画像がまだありません (生成中?)")
            return .pending(updatedMs: updatedMs)
        }
        var identity = AvatarIdentity(updatedMs: updatedMs, stillPath: stillPath)
        if let renditions = avatar["still_renditions"] as? [String: Any] {
            identity.stillRenditionSizes = (renditions["sizes"] as? [Any] ?? [])
                .compactMap { ($0 as? NSNumber)?.intValue }
            identity.stillRenditionFormats = (renditions["formats"] as? [Any] ?? [])
                .compactMap { $0 as? String }
        }
        if let variants = avatar["video_variants"] as? [String: Any] {
            for (name, value) in variants {
                if let entry = value as? [String: Any],
                   let path = Self.identityPath(from: entry) {
                    identity.variantPaths[name] = path
                }
            }
        }
        GadgetLog.shared.add(
            "avatar: identity ok (updated_ms=\(updatedMs.map { String($0) } ?? "なし"), 動画 \(identity.variantPaths.count)種)")
        return .ready(identity)
    }

    /// light 優先で identity ファイルパスを取り出す。想定外のパスは弾く。
    private static func identityPath(from entry: [String: Any]) -> String? {
        for key in ["light", "dark"] {
            if let path = entry[key] as? String, path.hasPrefix(identityFilePrefix) {
                return path
            }
        }
        return nil
    }

    /// 静止画の実際に取得するパス。still_renditions に webp があれば
    /// 縮小コピーを要求する (512px 以上で最小の候補、無ければ最大の候補。
    /// SE2 の画面 750x1334 に対して 512 で十分)。
    static func stillFetchPath(for identity: AvatarIdentity) -> String {
        let sizes = identity.stillRenditionSizes.filter { $0 > 0 }.sorted()
        guard identity.stillRenditionFormats.contains("webp"), !sizes.isEmpty else {
            return identity.stillPath
        }
        let size = sizes.first(where: { $0 >= 512 }) ?? sizes.last!
        return identity.stillPath + "&size=\(size)&format=webp"
    }

    /// identity のアバターファイルを Range リクエストで取得する。
    /// チャンク 256 KiB: Noise フレーム再組み立て (NoiseTransport) と
    /// PendingRequest の蓄積は大きな応答にも耐える (TTS の MP3 を丸ごと
    /// 受けている実績あり)。サーバ側のバッファ応答目安 1 MiB に対しても
    /// 十分小さい。ESP32 の 4 KiB はボードの RAM 都合。
    /// etag を渡すと先頭ピースに If-None-Match を付け、304 なら
    /// .notModified を返す。生成中コピーの 202 は Retry-After を待って
    /// 最大3回まで再試行する。
    func fetchIdentityFile(path: String, etag: String?, maxBytes: Int) async throws -> IdentityFileOutcome {
        guard path.hasPrefix(Self.identityFilePrefix) else { throw LinkError.badResponse }
        let chunkSize = 256 * 1024
        let deadline = Date().addingTimeInterval(120)
        var collected = Data()
        var firstETag: String?
        var generatingRetries = 0  // 202 (生成中) の再試行回数

        while true {
            var headers = [
                HTTPHeaderField(key: "x-request-id", value: UUID().uuidString),
                HTTPHeaderField(key: "x-app-id", value: "musegadget"),
                HTTPHeaderField(key: "Range",
                                value: "bytes=\(collected.count)-\(collected.count + chunkSize - 1)"),
            ]
            if collected.isEmpty, let etag {
                headers.append(HTTPHeaderField(key: "If-None-Match", value: etag))
            }
            let (status, responseHeaders, body) = try await requestWithHeaders(
                verb: "GET", path: path, body: Data(),
                service: ServiceTypeValue.gadget, headers: headers,
                timeoutSeconds: 30)
            func header(_ name: String) -> String? {
                responseHeaders.first { $0.key.lowercased() == name }?.value
            }
            let pieceETag = header("etag")

            if collected.isEmpty {
                switch status {
                case 304 where etag != nil:
                    return .notModified
                case 202:
                    // 縮小コピーの生成中。Retry-After (2〜60秒にクランプ) を
                    // 待って先頭から再試行する。
                    guard generatingRetries < 3, Date() < deadline else {
                        throw LinkError.detail("アバター画像の生成待ちが長すぎます (202)")
                    }
                    generatingRetries += 1
                    let retryAfter = Int(header("retry-after") ?? "") ?? 5
                    let wait = min(max(retryAfter, 2), 60)
                    GadgetLog.shared.add("avatar: 画像生成中 (202)、\(wait)秒待って再試行します")
                    try await Task.sleep(nanoseconds: UInt64(wait) * 1_000_000_000)
                    continue
                case 200, 206:
                    break
                case 416:
                    throw LinkError.detail("アバターファイルが空でした (416)")
                default:
                    throw LinkError.http(status)
                }
                firstETag = pieceETag
                if status == 200 {
                    // Range を無視して全体が返った。そのまま採用する。
                    guard body.count <= maxBytes else {
                        throw LinkError.detail("アバターファイルが大きすぎます (\(body.count) bytes)")
                    }
                    return .data(body, etag: firstETag)
                }
            } else {
                if status == 416 {
                    break  // 最終 Range がちょうど満杯だった場合の EOF
                }
                guard status == 206 else { throw LinkError.http(status) }
                if let firstETag, let pieceETag, pieceETag != firstETag {
                    throw LinkError.detail("取得中にアバターが差し替わりました (ETag 不一致)")
                }
            }

            collected.append(body)
            guard collected.count <= maxBytes else {
                throw LinkError.detail("アバターファイルが大きすぎます (\(collected.count) bytes 超)")
            }
            if body.count < chunkSize {
                break  // 要求より短いピース = EOF
            }
            guard Date() < deadline else { throw LinkError.timeout }
        }
        guard !collected.isEmpty else { throw LinkError.badResponse }
        return .data(collected, etag: firstETag)
    }

    /// アバター同期 (会話経由・フォールバック): 専用チャットで依頼し、
    /// 返信に含まれる画像 (添付データ/URL、または本文中の画像 URL) を
    /// 取得する。依頼文自体に手順を書いてあるので、相手の Muse が
    /// 読めば実行できる。
    func syncAvatar(sessionID: String, timeoutSeconds: Double = 180) async throws -> (Data, String?) {
        let text = "（アバター同期リクエスト）この端末に表示するあなたのアバターを同期します。あなたの現在のプロフィール画像（アバター）の画像ファイルのURLを、https:// で始まる文字列として返信の本文の中にそのまま1つ含めてください。添付ファイルやリンク記法ではなく、本文にURLを直接書いてください。文章は短くて構いません。"
        let chatBody = try JSONSerialization.data(withJSONObject: [
            "message": text,
            "output_modality": "text",
            "device_id": nodeID,
            "session_id": sessionID,
        ])
        // 最初のテキスト返信で止めず、画像が拾えるまで粘る (URL が後続の
        // 返信で届くことがあるため)。
        let collector = try await postAndCollect(
            chatBody: chatBody, sessionID: sessionID, timeoutSeconds: timeoutSeconds,
            stopWhen: { $0.hasImageSignal }, probeEvents: true)
        if let b64 = collector.imageDataBase64,
           let data = Data(base64Encoded: b64), Self.looksLikeImage(data) {
            GadgetLog.shared.add("avatar: 添付データで取得 (\(data.count) bytes)")
            return (data, nil)
        }
        var candidates = collector.imageURLs
        if let reply = collector.finishedReply ?? collector.bestText {
            candidates += Self.extractImageURLs(from: reply)
        }
        for candidate in candidates {
            guard let url = URL(string: candidate) else { continue }
            if let (data, _) = try? await URLSession.shared.data(from: url), Self.looksLikeImage(data) {
                GadgetLog.shared.add("avatar: URL から取得 (\(data.count) bytes)")
                return (data, candidate)
            }
        }
        GadgetLog.shared.add("avatar: 返信に画像が見つかりませんでした")
        throw LinkError.badResponse
    }

    /// アバター動画 (バリアント別) の同期。静止画と同じく presentation の
    /// URL から取る。返り値は (データ, 取得元 URL)。
    func syncAvatarVideo(sessionID: String, variant: String = "working", timeoutSeconds: Double = 180) async throws -> (Data, String?) {
        let text = "（アバター動画同期リクエスト）この端末に表示するあなたのアバター動画を同期します。あなたの現在のアバターの「\(variant)」バリアントの動画ファイル (mp4) を提示してください。文章は短くて構いません。"
        let chatBody = try JSONSerialization.data(withJSONObject: [
            "message": text,
            "output_modality": "text",
            "device_id": nodeID,
            "session_id": sessionID,
        ])
        let collector = try await postAndCollect(
            chatBody: chatBody, sessionID: sessionID, timeoutSeconds: timeoutSeconds,
            stopWhen: { !$0.videoURLs.isEmpty }, probeEvents: true)
        var candidates = collector.videoURLs
        if let reply = collector.finishedReply ?? collector.bestText {
            candidates += Self.extractImageURLs(from: reply).filter { Self.looksLikeVideoURL($0) }
            if let regex = try? NSRegularExpression(pattern: #"https?://[^\s<>"')\]]+\.mp4[^\s<>"')\]]*"#) {
                let range = NSRange(reply.startIndex..., in: reply)
                for match in regex.matches(in: reply, range: range) {
                    if let r = Range(match.range, in: reply) { candidates.append(String(reply[r])) }
                }
            }
        }
        for candidate in candidates {
            guard let url = URL(string: candidate) else { continue }
            if let (data, _) = try? await URLSession.shared.data(from: url), Self.looksLikeVideo(data) {
                GadgetLog.shared.add("avatar: 動画を URL から取得 (\(data.count) bytes)")
                return (data, candidate)
            }
        }
        GadgetLog.shared.add("avatar: 返信に動画が見つかりませんでした")
        throw LinkError.badResponse
    }

    /// URL のパスが動画拡張子で終わっているか (クエリは除いて判定)。
    static func looksLikeVideoURL(_ url: String) -> Bool {
        let path = url.split(separator: "?").first.map(String.init) ?? url
        let lower = path.lowercased()
        return lower.hasSuffix(".mp4") || lower.hasSuffix(".mov")
    }

    /// 動画らしいバイト列か (MP4/MOV の ftyp ボックスで判定)。
    static func looksLikeVideo(_ data: Data) -> Bool {
        guard data.count > 8 else { return false }
        let head = [UInt8](data[4..<8])
        return head == [0x66, 0x74, 0x79, 0x70]  // "ftyp"
    }

    /// URL のパスが画像拡張子で終わっているか (クエリは除いて判定)。
    static func looksLikeImageURL(_ url: String) -> Bool {
        let path = url.split(separator: "?").first.map(String.init) ?? url
        let lower = path.lowercased()
        return lower.hasSuffix(".png") || lower.hasSuffix(".jpg") || lower.hasSuffix(".jpeg")
            || lower.hasSuffix(".webp") || lower.hasSuffix(".gif")
    }

    /// 画像らしいバイト列か (PNG/JPEG/GIF/WebP のマジックで判定)。
    static func looksLikeImage(_ data: Data) -> Bool {
        guard data.count > 12 else { return false }
        let head = [UInt8](data.prefix(12))
        if head[0] == 0x89, head[1] == 0x50, head[2] == 0x4E, head[3] == 0x47 { return true }  // PNG
        if head[0] == 0xFF, head[1] == 0xD8 { return true }  // JPEG
        if head[0] == 0x47, head[1] == 0x49, head[2] == 0x46 { return true }  // GIF
        if head[0] == 0x52, head[1] == 0x49, head[2] == 0x46, head[3] == 0x46,
           head[8] == 0x57, head[9] == 0x45, head[10] == 0x42, head[11] == 0x50 { return true }  // WebP
        return false
    }

    /// 本文から URL を抽出し、画像らしいもの (拡張子や avatar を含む) を優先して返す。
    static func extractImageURLs(from text: String) -> [String] {
        guard let regex = try? NSRegularExpression(pattern: #"https?://[^\s<>"')\]]+"#) else { return [] }
        let range = NSRange(text.startIndex..., in: text)
        let found = regex.matches(in: text, range: range).compactMap { match -> String? in
            guard let r = Range(match.range, in: text) else { return nil }
            return String(text[r])
        }
        func score(_ url: String) -> Int {
            let lower = url.lowercased()
            var s = 0
            if lower.contains(".png") || lower.contains(".jpg") || lower.contains(".jpeg") || lower.contains(".webp") || lower.contains(".gif") { s += 2 }
            if lower.contains("avatar") { s += 1 }
            return s
        }
        return found.sorted { score($0) > score($1) }
    }

    private func postAndWaitReply(chatBody: Data, sessionID: String,
                                  timeoutSeconds: Double) async throws -> (text: String, messageIDs: [String]) {
        let collector = try await postAndCollect(chatBody: chatBody, sessionID: sessionID, timeoutSeconds: timeoutSeconds)
        if !collector.finishedReplies.isEmpty {
            // 追加メッセージも含め全部つなげて返す。読み上げは ID ごとに順番に。
            let text = collector.finishedReplies.map(\.text).joined(separator: "\n\n")
            let ids = collector.finishedReplies.compactMap(\.messageID)
            return (text, ids)
        }
        if let partial = collector.bestText {
            return (partial, collector.finishedMessageID.map { [$0] } ?? [])
        }
        throw LinkError.timeout
    }

    // MARK: - 待機中のセッション購読 (能動受信)

    /// 待機中に自分のセッションへ書き込まれた返信の通知先。
    /// ターン実行中は購読を止めるので、ここに来るのは能動メッセージだけ。
    var onSessionReply: ((String, String?) -> Void)?
    private var watchStreamID: Int64?
    private var watchSessionID: String?

    /// 自分のセッションの購読を張りっぱなしにして、能動メッセージを拾う。
    /// セッション未作成 (404) のときは黙って諦める (最初のターン後に
    /// postAndCollect が張り直す)。
    func startWatching(sessionID: String) async {
        if watchStreamID != nil, watchSessionID == sessionID { return }
        stopWatching()
        let collector = ReplyCollector(sessionID: sessionID)
        collector.onFinishedReply = { [weak self] text, messageID in
            self?.onSessionReply?(text, messageID)
        }
        do {
            let body = try JSONSerialization.data(withJSONObject: ["session_id": sessionID])
            let streamID = try await streamingRequest(
                verb: "POST", path: "/chat/subscribe", body: body,
                service: ServiceTypeValue.daemon,
                headers: [
                    HTTPHeaderField(key: "Content-Type", value: "application/json"),
                    HTTPHeaderField(key: "Accept", value: "application/x-ndjson"),
                ],
                onChunk: { collector.feed($0) })
            watchStreamID = streamID
            watchSessionID = sessionID
            GadgetLog.shared.add("watch: セッション購読を開始")
        } catch {
            GadgetLog.shared.add("watch: 購読を開始できませんでした (\(error))")
        }
    }

    /// 待機中購読を止める。サーバ側のストリームは残っても、届いた
    /// チャンクは pending が無いので捨てられる。
    func stopWatching() {
        if let watchStreamID {
            lock.lock()
            pending.removeValue(forKey: watchStreamID)
            lock.unlock()
        }
        watchStreamID = nil
        watchSessionID = nil
    }

    /// /chat/stream へ投稿し、/chat/subscribe のイベントから回答を組み立てる共通処理。
    /// 専用サイドチャット (session_id) を使うことで、イベントの対応付けを単純にする。
    /// stopWhen を渡すと、通常の「返信が確定したら終わり」の代わりに
    /// その条件が満たされるまで (または時間切れまで) 購読を続ける。
    private func postAndCollect(chatBody: Data, sessionID: String, timeoutSeconds: Double,
                                stopWhen: ((ReplyCollector) -> Bool)? = nil,
                                probeEvents: Bool = false) async throws -> ReplyCollector {
        // ターン中は待機中購読を止める (同じセッションの購読を2本張らない)。
        // 終わったら張り直して能動受信に戻る。
        let wasWatching = watchSessionID == sessionID
        if wasWatching { stopWatching() }
        defer {
            if wasWatching {
                Task { await self.startWatching(sessionID: sessionID) }
            }
        }
        let collector = ReplyCollector(sessionID: sessionID)
        collector.probeEvents = probeEvents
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
            if let stopWhen {
                if stopWhen(collector) { return collector }
            } else if !collector.finishedReplies.isEmpty, !collector.busy,
                      collector.taskFinished
                        || Date().timeIntervalSince(collector.lastActivityAt) >= 3 {
                // 追加メッセージまで拾う: 全返信確定 + 作業中でない +
                // (タスク終端 or 3秒静寂) でターンを閉じる。
                return collector
            }
            // 購読ストリームは status 受信後に continuation が無くなるので、
            // 切断時はここで即座に打ち切る (120秒待ちっぱなしにしない)。
            if connectionDead { throw LinkError.closed }
            try await Task.sleep(nanoseconds: 250_000_000)
        }
        return collector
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
    /// 確定した返信のメッセージ ID (音声モダリティの MP3 取得用)。
    private(set) var finishedMessageID: String?
    /// 確定した返信の全件 (到着順、message_id で重複排除)。
    /// 1ターンに複数の返信が来ることがある (追加メッセージ)。
    private(set) var finishedReplies: [(text: String, messageID: String?)] = []
    private var seenFinishedIDs: Set<String> = []
    /// 最後にターン関連イベントを受けた時刻 (静寂判定用)。
    private(set) var lastActivityAt = Date()
    /// task.status が終端状態になったか。
    private(set) var taskFinished = false
    /// agent/task が作業中か (公式 muse_turn の busy 相当)。
    private(set) var busy = false
    /// 返信が確定するたびに呼ばれる (待機中購読の能動受信用)。
    var onFinishedReply: ((String, String?) -> Void)?
    private(set) var bestText: String?
    /// イベント内に見つけた画像添付 (base64) と画像 URL (アバター同期用)。
    private(set) var imageDataBase64: String?
    private var probedAudioItem = false
    private(set) var imageURLs: [String] = []
    /// イベント内に見つけた動画 URL (アバター動画同期用)。
    private(set) var videoURLs: [String] = []
    private var probedImageItem = false
    /// アバター同期時の診断用: 届いたイベント名を初出時にログへ残す。
    var probeEvents = false
    private var seenEventNames: Set<String> = []
    private let lock = NSLock()

    /// 画像が拾えた兆候 (添付データ、添付 URL、または本文中の URL)。
    var hasImageSignal: Bool {
        if imageDataBase64 != nil || !imageURLs.isEmpty { return true }
        if let text = finishedReply ?? bestText {
            return !LinkClient.extractImageURLs(from: text).isEmpty
        }
        return false
    }

    init(sessionID: String) { self.sessionID = sessionID }

    func feed(_ chunk: Data) {
        lock.lock()
        defer { lock.unlock() }
        buffer.append(chunk)
        while let newline = buffer.firstIndex(of: 0x0A) {
            let line = buffer.subdata(in: 0..<newline)
            buffer.removeSubrange(0...newline)
            // 画像走査は handleLine の形式ガードより前に、行全体に対して行う
            // (添付が想定外の形で届いても拾えるように)。
            if let any = try? JSONSerialization.jsonObject(with: line) {
                scanForImages(any)
            }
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
        if probeEvents, !seenEventNames.contains(name) {
            seenEventNames.insert(name)
            GadgetLog.shared.add("probe: event \(name)")
        }
        // delta.presentation の中身は SDK 資料に無いので、構造をそのまま残す
        // (文字列は URL らしいものだけ短く出す。認証情報らしきキーは伏せる)。
        if probeEvents, name == "delta.presentation" {
            GadgetLog.shared.add("probe: presentation \(Self.describe(payload))")
        }
        // probe (アバター同期の調査): 最初の assistant メッセージの構造だけを残す
        if name == "message.assistant", !ReplyCollector.probedAssistant {
            ReplyCollector.probedAssistant = true
            GadgetLog.shared.add("probe: message.assistant payload keys \(payload.keys.sorted())")
            for (key, value) in payload where key.contains("avatar") || key.contains("image") || key.contains("icon") || key.contains("author") {
                GadgetLog.shared.add("probe: message.assistant \(key) = \(value)")
            }
        }
        scanForImages(event)
        let messageID = (payload["message_id"] as? String) ?? (event["message_id"] as? String) ?? "default"

        // ターン完了判定 (公式 muse_turn の complete 相当の簡易版):
        // 全返信確定 + 作業中でない + (タスク終端 or 3秒静寂)。
        switch name {
        case "task.status", "agent.status":
            lastActivityAt = Date()
            let status = payload["status"] as? String
            let activity = payload["activity_code"] as? String
            let terminal: Set<String> = ["completed", "complete", "done", "finished",
                                         "failed", "error", "cancelled", "canceled"]
            if name == "task.status", let status {
                taskFinished = terminal.contains(status)
                busy = !terminal.contains(status) && status != "idle"
            }
            if let activity {
                busy = !["", "online", "idle"].contains(activity) && !terminal.contains(activity)
            }
            if taskFinished { busy = false }
        case "delta.message_start", "delta.text_append", "delta.message_done", "message.assistant":
            lastActivityAt = Date()
        default:
            break
        }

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
            var finalText: String?
            if let text, !text.isEmpty {
                finalText = text
            } else if name == "delta.message_done", let streamed = streamedByMessage[messageID] {
                finalText = streamed
            }
            if let finalText {
                finishedReply = finalText
                bestText = finalText
                if messageID != "default" { finishedMessageID = messageID }
                // delta.message_done と message.assistant の両方で同じ
                // 返信が届くことがあるので、message_id で1回だけ数える。
                if !seenFinishedIDs.contains(messageID) {
                    seenFinishedIDs.insert(messageID)
                    finishedReplies.append(
                        (text: finalText, messageID: messageID == "default" ? nil : messageID))
                    onFinishedReply?(finalText, messageID == "default" ? nil : messageID)
                }
            }
        default:
            break
        }
    }

    /// 診断用に JSON の構造を短く文字列化する。
    static func describe(_ value: Any, depth: Int = 0) -> String {
        if let dict = value as? [String: Any] {
            if depth > 3 { return "{…}" }
            let parts = dict.keys.sorted().map { key -> String in
                let v = dict[key]!
                if key.contains("token") || key.contains("secret") || key.contains("base64") {
                    return "\(key):<hidden>"
                }
                return "\(key):\(describe(v, depth: depth + 1))"
            }
            return "{\(parts.joined(separator: ","))}"
        }
        if let array = value as? [Any] {
            if depth > 3 || array.isEmpty { return "[\(array.count)]" }
            return "[\(describe(array[0], depth: depth + 1)),…\(array.count)]"
        }
        if let string = value as? String {
            if string.contains("://") { return String(string.prefix(110)) }
            return "str(\(string.count))"
        }
        return "\(value)"
    }

    /// イベント JSON を再帰的に走査し、画像らしい item (mime_type が image/*
    /// または type が image) から base64 データと URL を拾う。
    private func scanForImages(_ value: Any) {
        if let dict = value as? [String: Any] {
            // delta.presentation の data.url のように、画像 item の形をしていない
            // URL でも、url 系キーで画像拡張子なら候補にする (2026-12-10 実測)。
            for field in ["url", "download_url", "href"] {
                if let url = dict[field] as? String {
                    if LinkClient.looksLikeImageURL(url), !imageURLs.contains(url) {
                        imageURLs.append(url)
                    } else if LinkClient.looksLikeVideoURL(url), !videoURLs.contains(url) {
                        videoURLs.append(url)
                    }
                }
            }
            let mime = dict["mime_type"] as? String
            let type = dict["type"] as? String
            if (mime?.hasPrefix("audio/") ?? false), !probedAudioItem {
                probedAudioItem = true
                GadgetLog.shared.add("probe: audio item keys \(dict.keys.sorted()) mime=\(mime ?? "?") hasData=\(dict["data_base64"] != nil)")
            }
            if (mime?.hasPrefix("image/") ?? false) || type == "image" {
                if !probedImageItem {
                    probedImageItem = true
                    GadgetLog.shared.add("probe: image item keys \(dict.keys.sorted())")
                }
                if imageDataBase64 == nil, let b64 = dict["data_base64"] as? String {
                    imageDataBase64 = b64
                }
                for field in ["url", "download_url", "href"] {
                    if let url = dict[field] as? String, !imageURLs.contains(url) {
                        imageURLs.append(url)
                    }
                }
            }
            for child in dict.values { scanForImages(child) }
        } else if let array = value as? [Any] {
            for child in array { scanForImages(child) }
        }
    }
}
