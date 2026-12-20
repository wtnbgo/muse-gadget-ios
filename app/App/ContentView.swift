import AVKit
import SwiftUI

/// ホーム画面。中央に Muse のアバター (お仕事中の動画)、下に大きな「はなす」ボタンと
/// 最新の回答カードだけ。「はなす」は押しっぱなしで録音し、離すと送信する
/// (押しっぱなしのまま指をずらすと、離したとき破棄になる)。
struct ContentView: View {
    enum FaceState: String {
        case idle = "まってるよ"
        case listening = "きいてるよ…"
        case thinking = "かんがえ中…"
        case speaking = "おへんじ"
    }

    @State private var state: FaceState = .idle
    @State private var latestReply: String = ""
    @State private var showSettings = false
    @State private var showGuide = false
    @State private var didAutoShowGuide = false
    @State private var showCamera = false
    /// 「はなす」を押している最中か (押しっぱなし録音の指の状態)。
    @State private var talkPressed = false
    /// 押したまま指をずらして「離すと破棄」が有効になっているか。
    @State private var talkCancelArmed = false
    /// 今の押下で録音を始めたか。写真/呼びかけの録音中に押されても
    /// その録音を止めないための区別。
    @State private var talkOwnsRecording = false
    @State private var talkPressStartedAt: Date?
    /// 録音開始処理 (許可確認含む) の多重実行ガード。
    @State private var recordingStartInFlight = false
    /// 撮影済みで、音声質問の録音を待っている写真。
    @State private var pendingImage: Data?
    @StateObject private var runtime = GadgetRuntime()
    @StateObject private var recorder = VoiceRecorder()
    @StateObject private var wakeListener = WakeWordListener()
    @AppStorage("wakeWordEnabled") private var wakeWordEnabled = false
    @AppStorage("wakeName") private var wakeName = "Muse"

    var body: some View {
        ZStack {
            Color(red: 1.0, green: 0.98, blue: 0.93)
                .ignoresSafeArea()

            VStack(spacing: 16) {
                Spacer()

                // 今の Muse のアバター (お仕事中の動画ループ) を出す。
                // 長押しで設定画面を開くのは従来どおり。
                AvatarImage(syncRevision: runtime.avatarRevision, faceVariant: avatarVariant)
                    .frame(width: 200, height: 200)
                    .onLongPressGesture { showSettings = true }

                Text(LocalizedStringKey(state.rawValue))
                    .font(.system(size: 20, weight: .semibold, design: .rounded))
                    .foregroundStyle(Color(red: 0.35, green: 0.28, blue: 0.25))

                // 録音中だけ入力レベルの波形を出す (声が入っているか目で分かるように)。
                // 高さは固定して、表示の有無でレイアウトが跳ねないようにする。
                WaveformView(levels: recorder.levels)
                    .frame(height: 40)
                    .opacity(state == .listening ? 1 : 0)

                // Muse から display.text / display.draw_url で送られてきた
                // 表示物。タップで消える。
                if let pushedImage = runtime.pushedImage {
                    Image(uiImage: pushedImage)
                        .resizable()
                        .scaledToFit()
                        .frame(maxHeight: 220)
                        .clipShape(RoundedRectangle(cornerRadius: 24))
                        .shadow(color: .black.opacity(0.08), radius: 8, y: 3)
                        .padding(.horizontal, 24)
                        .onTapGesture { runtime.clearPushed() }
                } else if let pushedText = runtime.pushedText {
                    Text(pushedText)
                        .font(.system(size: 20, weight: .semibold, design: .rounded))
                        .foregroundStyle(Color(red: 0.20, green: 0.28, blue: 0.38))
                        .multilineTextAlignment(.center)
                        .padding(16)
                        .frame(maxWidth: .infinity)
                        .background(
                            RoundedRectangle(cornerRadius: 24)
                                .fill(Color(red: 0.90, green: 0.96, blue: 1.0))
                                .shadow(color: .black.opacity(0.06), radius: 8, y: 3)
                        )
                        .padding(.horizontal, 24)
                        .onTapGesture { runtime.clearPushed() }
                }

                // 最新の回答だけを大きく出す (履歴は持たない)。
                // 長い回答はカードの中でスクロールできるようにする。
                ScrollView {
                    Text(latestReply.isEmpty
                         ? String(localized: "まだ おへんじは ないよ。\n「はなす」を おしつづけて はなしかけてね。")
                         : latestReply)
                        .font(.system(size: 20, weight: .medium, design: .rounded))
                        .foregroundStyle(Color(red: 0.25, green: 0.22, blue: 0.20))
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: .infinity)
                        .padding(16)
                }
                .frame(maxHeight: 190)
                .background(
                    RoundedRectangle(cornerRadius: 24)
                        .fill(.white)
                        .shadow(color: .black.opacity(0.06), radius: 8, y: 3)
                )
                .padding(.horizontal, 24)

                Spacer()

                HStack(spacing: 20) {
                    // 録音中は「やめる」(破棄)、それ以外はカメラ。
                    if state == .listening {
                        Button {
                            cancelRecording()
                        } label: {
                            Text("やめる")
                                .font(.system(size: 16, weight: .bold, design: .rounded))
                                .frame(width: 64, height: 64)
                                .background(Circle().fill(Color(red: 0.92, green: 0.92, blue: 0.90)))
                                .foregroundStyle(Color(red: 0.45, green: 0.40, blue: 0.38))
                        }
                    } else {
                        Button {
                            showCamera = true
                        } label: {
                            Image(systemName: "camera.fill")
                                .font(.system(size: 24))
                                .frame(width: 64, height: 64)
                                .background(Circle().fill(Color(red: 0.85, green: 0.95, blue: 0.90)))
                                .foregroundStyle(Color(red: 0.25, green: 0.40, blue: 0.33))
                        }
                        .disabled(state == .thinking)
                    }

                    // はなす: 押しっぱなしで録音、離すと送信。
                    // 押したまま指をずらすと「離すと破棄」になる。
                    talkButton
                }
                .padding(.bottom, 24)
            }
        }
        .sheet(isPresented: $showSettings) {
            SettingsView(runtime: runtime)
        }
        .fullScreenCover(isPresented: $showCamera) {
            CameraPicker { image in
                showCamera = false
                if let image, let jpeg = Self.jpegForSending(image) {
                    // 撮ったら続けて声で質問する (録音が終わったら写真+質問で送信)
                    pendingImage = jpeg
                    Task { await startRecording() }
                }
            }
            .ignoresSafeArea()
        }
        .onAppear {
            recorder.onAutoStop = {
                // 自動モードの話し終わり、または55秒上限 (押しっぱなしでも来る)
                Task { @MainActor in
                    if state == .listening {
                        talkOwnsRecording = false
                        talkCancelArmed = false
                        await finishRecording()
                    }
                }
            }
            recorder.onAutoCancel = {
                Task { @MainActor in
                    if state == .listening { cancelRecording() }
                }
            }
            wakeListener.onWake = {
                Task { @MainActor in
                    if state == .idle { await startRecording() }
                }
            }
            if !WakeFeature.isEnabled, wakeWordEnabled {
                // 封印: 保存済みの ON 設定を落として、聞き取りが残らないようにする
                wakeWordEnabled = false
            }
            updateWakeListening()
            // 初回 (未ペアリング) は初期設定ガイドを自動で開く
            if !runtime.isProvisioned, !didAutoShowGuide {
                didAutoShowGuide = true
                showGuide = true
            }
        }
        .sheet(isPresented: $showGuide) {
            SetupGuideView(isProvisioned: runtime.isProvisioned, onOpenSettings: {
                showSettings = true
            })
        }
        .onChange(of: showSettings) { _, open in
            // 設定を開いている間 (とくに登録中) は聞き取り係とマイクを奪い合わない
            if open {
                wakeListener.stop()
            } else {
                updateWakeListening()
            }
        }
        .onChange(of: state) { _, _ in updateWakeListening() }
        .onChange(of: runtime.isSpeaking) { _, speaking in
            if !speaking, state == .speaking { state = .idle }
            // 能動メッセージの読み上げでも「おへんじ」表示にする
            if speaking, state == .idle { state = .speaking }
        }
        .onChange(of: wakeWordEnabled) { _, _ in updateWakeListening() }
        .onChange(of: wakeName) { _, _ in
            wakeListener.stop()
            updateWakeListening()
        }
    }

    /// 押しっぱなしの「はなす」ボタン。Button ではなく DragGesture で
    /// 触れた瞬間と離した瞬間を取る (minimumDistance 0)。
    private var talkButton: some View {
        let holding = talkPressed && talkOwnsRecording
        return HStack(spacing: 10) {
            Image(systemName: talkCancelArmed ? "trash.fill" : "mic.fill")
            Text(LocalizedStringKey(
                talkCancelArmed ? "はなすと やめる"
                    : holding ? "はなすと そうしん" : "はなす"))
                .lineLimit(1)
                .minimumScaleFactor(0.65)
        }
        .font(.system(size: 24, weight: .bold, design: .rounded))
        .foregroundStyle(.white)
        .frame(width: 190, height: 68)
        .background(Capsule().fill(
            talkCancelArmed
                ? Color(red: 0.45, green: 0.40, blue: 0.40)
                : state == .listening
                    ? Color(red: 0.90, green: 0.30, blue: 0.35)
                    : Color(red: 0.98, green: 0.55, blue: 0.60)))
        .shadow(color: .black.opacity(0.12), radius: 8, y: 4)
        .scaleEffect(talkPressed ? 1.06 : 1.0)
        .opacity(state == .thinking ? 0.5 : 1.0)
        .animation(.easeOut(duration: 0.12), value: talkPressed)
        .animation(.easeOut(duration: 0.12), value: talkCancelArmed)
        .contentShape(Capsule())
        .gesture(
            DragGesture(minimumDistance: 0)
                .onChanged { value in
                    if !talkPressed {
                        talkPressed = true
                        talkPressStartedAt = Date()
                        talkCancelArmed = false
                        talkOwnsRecording = false
                        if state == .idle || state == .speaking {
                            talkOwnsRecording = true
                            Task { await startRecording(silenceAutoStop: false) }
                        }
                    }
                    if talkOwnsRecording {
                        // 指がボタンから大きく離れたら「離すと破棄」
                        let d = hypot(value.translation.width, value.translation.height)
                        talkCancelArmed = d > 90
                    }
                }
                .onEnded { _ in
                    let held = talkPressStartedAt.map { Date().timeIntervalSince($0) } ?? 0
                    let cancel = talkCancelArmed
                    let owns = talkOwnsRecording
                    talkPressed = false
                    talkCancelArmed = false
                    talkOwnsRecording = false
                    talkPressStartedAt = nil
                    guard owns else { return }
                    Task { await talkReleased(heldSeconds: held, cancelArmed: cancel) }
                }
        )
        .accessibilityLabel(Text("はなす"))
        .accessibilityHint(Text("おしつづけて はなして、はなすと そうしん されます"))
    }

    /// 「はなす」を離したとき。短い誤タップと無言は静かに破棄し、
    /// それ以外は録音を止めて送信する。
    private func talkReleased(heldSeconds: TimeInterval, cancelArmed: Bool) async {
        // 許可確認などで録音開始がまだ終わっていない場合は、開始側が
        // 「もう離れている」ことに気づいて片付ける (startRecording 参照)。
        guard state == .listening else { return }
        if cancelArmed || heldSeconds < 0.4 || !recorder.hasSpoken {
            cancelRecording()
            return
        }
        await finishRecording()
    }

    /// 録音開始 (ボタンとキーワード呼びかけの共通経路)。
    /// silenceAutoStop は写真+音声質問と呼びかけ用。押しっぱなしでは
    /// false にして、離すまで録音を続ける。
    private func startRecording(silenceAutoStop: Bool = true) async {
        // 連打や呼びかけと重なって二重に始めない
        guard state != .listening, state != .thinking,
              !recorder.isRecording, !recordingStartInFlight else { return }
        recordingStartInFlight = true
        defer { recordingStartInFlight = false }
        // 声のおへんじが再生中なら止める。送られてきた表示物も新しい
        // 会話の開始で消す (display.text の約束どおり)。
        runtime.stopSpeaking()
        runtime.clearPushed()
        // 録音側がオーディオセッションを組み替える前に、聞き取り係を
        // 必ず止める (動いたまま組み替えるとエンジン側で例外になる)。
        wakeListener.stop()
        guard await recorder.requestPermission() else {
            latestReply = "マイクの しようが きょか されなかったよ。\nせっていで ゆうこうに してね。"
            updateWakeListening()
            return
        }
        do {
            try recorder.start(silenceAutoStop: silenceAutoStop)
            state = .listening
            if !silenceAutoStop, !talkPressed {
                // 押しっぱなしなのに、録音が始まる前に指が離れていた
                // (許可ダイアログ等)。録音しっぱなしにせず静かに破棄する。
                cancelRecording()
            }
        } catch {
            latestReply = "ろくおんを はじめられなかったよ。"
            updateWakeListening()
        }
    }

    /// 画面状態に対応するアバター動画バリアント。
    private var avatarVariant: String {
        switch state {
        case .idle: return "idle"
        case .listening: return "waking"
        case .thinking: return "working"
        case .speaking: return "making_something"
        }
    }

    /// キーワード待機の有効/無効と画面状態に合わせて聞き取り係を動かす。
    /// 録音・送信・お返事の間はマイクが競合するので止める。
    private func updateWakeListening() {
        wakeListener.wakeName = wakeName
        if WakeFeature.isEnabled, wakeWordEnabled, state == .idle {
            wakeListener.start()
        } else {
            wakeListener.stop()
        }
    }

    /// 録音を破棄して待機に戻る (送信しない)。写真待ちも一緒に破棄する。
    private func cancelRecording() {
        _ = recorder.stop()
        pendingImage = nil
        state = .idle
    }

    /// 送信用に長辺 1280px へ縮小し、2MiB に収まるまで JPEG 品質を落とす。
    static func jpegForSending(_ image: UIImage) -> Data? {
        var source = image
        let maxSide: CGFloat = 1280
        let longest = max(image.size.width, image.size.height)
        if longest > maxSide {
            let scale = maxSide / longest
            let size = CGSize(width: image.size.width * scale, height: image.size.height * scale)
            let renderer = UIGraphicsImageRenderer(size: size)
            source = renderer.image { _ in image.draw(in: CGRect(origin: .zero, size: size)) }
        }
        var quality: CGFloat = 0.8
        var data = source.jpegData(compressionQuality: quality)
        while let d = data, d.count > 1_800_000, quality > 0.2 {
            quality -= 0.15
            data = source.jpegData(compressionQuality: quality)
        }
        return data
    }

    private func finishRecording() async {
        guard let wav = recorder.stop(), !wav.isEmpty else {
            pendingImage = nil
            state = .idle
            return
        }
        state = .thinking
        // 写真待ちがある場合は、録音を文字起こしして写真への質問として送る
        if let image = pendingImage {
            pendingImage = nil
            let question = await SpeechTranscriber.transcribe(wavData: wav)
                ?? "この写真に何が写っていますか？短く教えてください。"
            GadgetLog.shared.add("image: 質問「\(question.prefix(30))」")
            do {
                let reply = try await runtime.sendImage(image, question: question)
                latestReply = reply
                state = .speaking
                DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) {
                    if state == .speaking, !runtime.isSpeaking { state = .idle }
                }
            } catch {
                latestReply = String(localized: "おへんじが もらえなかったよ。") + "\n(\(error.localizedDescription))"
                state = .idle
            }
            return
        }
        do {
            let reply = try await runtime.sendVoiceNote(wav)
            latestReply = reply
            state = .speaking
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) {
                if state == .speaking, !runtime.isSpeaking { state = .idle }
            }
        } catch {
            latestReply = String(localized: "おへんじが もらえなかったよ。") + "\n(\(error.localizedDescription))"
            state = .idle
        }
    }
}

/// アバター表示。初期状態は NOIMAGE (描画顔) で、初回接続時の同期で
/// 取得したものに差し替わる。優先順位は、状態に対応する同期動画 →
/// working 動画 → 同期静止画 → 描画顔。バンドル素材は持たない
/// (個人のアバターを同梱しないため。公開方針とも一致)。
struct AvatarImage: View {
    var syncRevision: Int = 0
    var faceVariant: String = "idle"
    @State private var syncedImage: UIImage?
    @State private var videoURLs: [String: URL] = [:]
    @State private var bob = false

    var body: some View {
        Group {
            if let url = videoURLs[faceVariant] ?? videoURLs["working"] {
                LoopingVideoView(url: url)
                    .id(url)
            } else if let syncedImage {
                Image(uiImage: syncedImage)
                    .resizable()
                    .scaledToFit()
                    .offset(y: bob ? -4 : 4)
            } else {
                MochiFace(state: .idle)
            }
        }
        .background(Color.white)
        .clipShape(RoundedRectangle(cornerRadius: 36))
        .shadow(color: .black.opacity(0.08), radius: 10, y: 4)
        .onAppear { reloadSynced() }
        .onChange(of: syncRevision) { _, _ in reloadSynced() }
    }

    private func reloadSynced() {
        var urls: [String: URL] = [:]
        for variant in AvatarStore.usedVariants where AvatarStore.videoExists(variant: variant) {
            urls[variant] = AvatarStore.videoFileURL(variant: variant)
        }
        videoURLs = urls
        // 消去されたら表示も落とす (残像を出さない)
        guard let data = AvatarStore.data(), let image = UIImage(data: data) else {
            syncedImage = nil
            return
        }
        syncedImage = image
        withAnimation(.easeInOut(duration: 2.2).repeatForever(autoreverses: true)) {
            bob = true
        }
    }
}

/// 動画を無音ループ再生するだけのビュー。
/// AVPlayerLooper は実機 (iOS 26.2) で makeUIView 内の生成がメインスレッドを
/// 塞いで起動画面から進まなくなったため使わない。プレイヤー生成は初回描画の
/// 後ろに回し、ループは終端通知で先頭へ戻して行う。
struct LoopingVideoView: UIViewRepresentable {
    let url: URL

    func makeUIView(context: Context) -> PlayerLayerView {
        let view = PlayerLayerView()
        view.playerLayer.videoGravity = .resizeAspectFill
        DispatchQueue.main.async { view.startLooping(url: url) }
        return view
    }

    func updateUIView(_ uiView: PlayerLayerView, context: Context) {}

    static func dismantleUIView(_ uiView: PlayerLayerView, coordinator: ()) {
        uiView.stopLooping()
    }

    final class PlayerLayerView: UIView {
        override class var layerClass: AnyClass { AVPlayerLayer.self }
        var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }
        private var player: AVPlayer?
        private var endObserver: NSObjectProtocol?
        private var statusObservation: NSKeyValueObservation?
        private var loopCount = 0

        func startLooping(url: URL) {
            let item = AVPlayerItem(url: url)
            let player = AVPlayer(playerItem: item)
            player.isMuted = true
            player.actionAtItemEnd = .none
            // ローカルファイルなので、再生維持のための先読み待ちをしない
            player.automaticallyWaitsToMinimizeStalling = false
            endObserver = NotificationCenter.default.addObserver(
                forName: .AVPlayerItemDidPlayToEndTime, object: item, queue: .main
            ) { [weak self, weak player] _ in
                guard let player else { return }
                // 既定トレランスの seek は着地点が曖昧で、終端付近に戻って
                // 「一瞬動いて止まる」を繰り返すことがある。ゼロトレランスで
                // 正確に先頭へ戻し、完了してから再生を再開する。
                player.seek(to: .zero, toleranceBefore: .zero, toleranceAfter: .zero) { finished in
                    if finished { player.play() }
                }
                if let self, self.loopCount < 3 {
                    self.loopCount += 1
                    GadgetLog.shared.add("video: loop \(self.loopCount)")
                }
            }
            // アイテムの準備ができてから再生する (準備前に play すると
            // プレイヤーが止まったままになることがある)
            statusObservation = item.observe(\.status, options: [.new]) { [weak player] item, _ in
                if item.status == .readyToPlay { player?.play() }
            }
            self.player = player
            playerLayer.player = player
            if item.status == .readyToPlay { player.play() }
        }

        func stopLooping() {
            if let endObserver { NotificationCenter.default.removeObserver(endObserver) }
            endObserver = nil
            statusObservation = nil
            player?.pause()
            player = nil
        }
    }
}

/// まるい餅の顔。状態で目と口が変わる。
struct MochiFace: View {
    var state: ContentView.FaceState

    var body: some View {
        ZStack {
            // 餅の体
            RoundedRectangle(cornerRadius: 70)
                .fill(.white)
                .shadow(color: .black.opacity(0.08), radius: 10, y: 4)

            // ほっぺ
            HStack(spacing: 74) {
                Circle().fill(Color(red: 1.0, green: 0.78, blue: 0.80)).frame(width: 26, height: 26)
                Circle().fill(Color(red: 1.0, green: 0.78, blue: 0.80)).frame(width: 26, height: 26)
            }
            .offset(y: 18)

            // 目
            HStack(spacing: 44) {
                eye
                eye
            }
            .offset(y: -8)

            // 口
            mouth
                .offset(y: 24)
        }
    }

    @ViewBuilder private var eye: some View {
        switch state {
        case .idle:
            Capsule().fill(Color(red: 0.25, green: 0.22, blue: 0.20)).frame(width: 10, height: 16)
        case .listening:
            Circle().fill(Color(red: 0.25, green: 0.22, blue: 0.20)).frame(width: 14, height: 14)
        case .thinking:
            Capsule().fill(Color(red: 0.25, green: 0.22, blue: 0.20)).frame(width: 14, height: 6)
        case .speaking:
            Capsule().fill(Color(red: 0.25, green: 0.22, blue: 0.20)).frame(width: 10, height: 16)
        }
    }

    @ViewBuilder private var mouth: some View {
        switch state {
        case .idle:
            Image(systemName: "mouth")
                .font(.system(size: 16))
                .foregroundStyle(Color(red: 0.25, green: 0.22, blue: 0.20))
        case .listening, .thinking:
            Circle().fill(Color(red: 0.25, green: 0.22, blue: 0.20)).frame(width: 8, height: 8)
        case .speaking:
            Ellipse().fill(Color(red: 0.45, green: 0.25, blue: 0.25)).frame(width: 16, height: 20)
        }
    }
}

struct SettingsView: View {
    @ObservedObject var runtime: GadgetRuntime
    @ObservedObject private var log = GadgetLog.shared
    @State private var token: String = ""
    @State private var showGuideInSettings = false
    /// 実行中のボタン操作名 (押下フィードバック用)。非 nil の間は進捗を出す。
    @State private var busyLabel: String?
    @State private var clearedFlash = false

    /// 時間のかかるボタンを、進捗表示つきで実行する。
    private func runBusy(_ label: String, _ action: @escaping () async -> Void) {
        busyLabel = label
        Task {
            await action()
            busyLabel = nil
        }
    }
    @AppStorage("wakeWordEnabled") private var wakeWordEnabled = false
    @AppStorage("wakeName") private var wakeName = "Muse"
    @AppStorage("wakeRegisteredFragmentsText") private var registeredText = ""
    @StateObject private var enroller = WakeEnroller()

    private var registeredList: [String] {
        registeredText.split(separator: "\n").map(String.init)
    }

    var body: some View {
        ScrollView {
        VStack(spacing: 20) {
            Text("せってい")
                .font(.system(size: 22, weight: .bold, design: .rounded))
            Text("Muse Gadget の SDK トークン (mgst_...)")
                .font(.system(size: 14, design: .rounded))
                .foregroundStyle(.secondary)
            SecureField("mgst_...", text: $token)
                .textFieldStyle(.roundedBorder)
                .padding(.horizontal, 24)
            Button("ほぞんする") {
                runtime.sdkToken = token
                token = ""
            }
            .buttonStyle(.borderedProminent)
            if !runtime.sdkToken.isEmpty {
                Text("トークンは ほぞん ずみ")
                    .font(.system(size: 14, design: .rounded))
                    .foregroundStyle(.secondary)
            }

            Divider().padding(.horizontal, 24)

            Text(runtime.setupStateText)
                .font(.system(size: 15, design: .rounded))
                .foregroundStyle(.secondary)
            HStack(spacing: 16) {
                Button("ペアリング待機を はじめる") {
                    runtime.startSetupAdvertising()
                }
                .buttonStyle(.borderedProminent)
                Button("とめる") {
                    runtime.stopSetupAdvertising()
                }
                .buttonStyle(.bordered)
            }
            Button("初期設定ガイドを みる") { showGuideInSettings = true }
                .buttonStyle(.bordered)
                .sheet(isPresented: $showGuideInSettings) {
                    SetupGuideView(isProvisioned: runtime.isProvisioned, onOpenSettings: nil)
                }
            if runtime.isProvisioned {
                Text("ペアリング情報は ほぞん ずみ")
                    .font(.system(size: 14, design: .rounded))
                    .foregroundStyle(.secondary)
                Button("Muse と テスト会話する") {
                    runBusy("テスト会話") { await runtime.testChat() }
                }
                .buttonStyle(.borderedProminent)
                .disabled(busyLabel != nil)
                Button("アバターを 同期する") {
                    runBusy("アバター同期") { await runtime.syncAvatar(force: true) }
                }
                .buttonStyle(.bordered)
                .disabled(busyLabel != nil)
                Button("同期したアバターを けす") {
                    runtime.clearAvatar()
                    clearedFlash = true
                    DispatchQueue.main.asyncAfter(deadline: .now() + 3) { clearedFlash = false }
                }
                .buttonStyle(.bordered)
                Toggle(isOn: $runtime.voiceReplyEnabled) {
                    Text("おへんじを 声で よむ")
                }
                .font(.system(size: 15, design: .rounded))
                .padding(.horizontal, 40)
                Picker("読み上げエンジン", selection: $runtime.ttsEngine) {
                    Text("サーバ (アカウントの声)").tag("server")
                    Text("全部 端末内 chibi").tag("chibi")
                    Text("サーバ優先、無いものだけ chibi").tag("fallback")
                }
                .font(.system(size: 15, design: .rounded))
                .padding(.horizontal, 40)
                if runtime.ttsEngine != "server" {
                    Picker("chibi の声", selection: $runtime.chibiVoice) {
                        Text("mio").tag("mio")
                        Text("yamato").tag("yamato")
                    }
                    .font(.system(size: 15, design: .rounded))
                    .padding(.horizontal, 40)
                    Button("chibi の声を テストする") {
                        runtime.speakTextChibi("こんにちは。端末内の声で読み上げています。")
                    }
                    .buttonStyle(.bordered)
                }
                Toggle(isOn: $runtime.notificationsEnabled) {
                    Text("通知で しらせる (朝8:55 + 能動メッセージ)")
                }
                .font(.system(size: 15, design: .rounded))
                .padding(.horizontal, 40)
                Button("お返事の声を テストする") {
                    runBusy("お返事の声の テスト") { await runtime.testVoiceReply() }
                }
                .buttonStyle(.bordered)
                .disabled(busyLabel != nil)
                // 押したことが分かるように、実行中はその場で進捗を出す
                if let busyLabel {
                    HStack(spacing: 8) {
                        ProgressView()
                        Text(LocalizedStringKey(busyLabel))
                        Text("を しています…")
                    }
                    .font(.system(size: 14, weight: .bold, design: .rounded))
                    .foregroundStyle(Color(red: 0.85, green: 0.35, blue: 0.40))
                }
                if clearedFlash {
                    Text("けしました")
                        .font(.system(size: 14, weight: .bold, design: .rounded))
                        .foregroundStyle(Color(red: 0.85, green: 0.35, blue: 0.40))
                }
                if !runtime.avatarSyncText.isEmpty {
                    Text(runtime.avatarSyncText)
                        .font(.system(size: 14, design: .rounded))
                        .foregroundStyle(.secondary)
                }
            }

            // よびかけ設定は封印中は出さない (WakeFeature.isEnabled で切替)
            if WakeFeature.isEnabled {
            Divider().padding(.horizontal, 24)

            Toggle(isOn: $wakeWordEnabled) {
                Text("『ねえ \(wakeName)』で よびかけ")
            }
                .font(.system(size: 15, design: .rounded))
                .padding(.horizontal, 40)
                .onChange(of: wakeWordEnabled) { _, newValue in
                    if newValue {
                        Task { _ = await WakeWordListener.requestAuthorization() }
                    }
                }
            if wakeWordEnabled {
                HStack(spacing: 10) {
                    Text("よびかけの なまえ")
                        .font(.system(size: 14, design: .rounded))
                    TextField("Muse", text: $wakeName)
                        .textFieldStyle(.roundedBorder)
                }
                .padding(.horizontal, 40)
                Text("あなたの Muse の なまえに あわせてね。")
                    .font(.system(size: 12, design: .rounded))
                    .foregroundStyle(.secondary)
            }
            if wakeWordEnabled {
                if enroller.isRunning {
                    Text(enroller.statusText)
                        .font(.system(size: 14, weight: .bold, design: .rounded))
                    if !enroller.collected.isEmpty {
                        Text("とれた ことば: \(enroller.collected.joined(separator: "、"))")
                            .font(.system(size: 12, design: .rounded))
                            .foregroundStyle(.secondary)
                    }
                    Button("やめる") { enroller.cancel() }
                        .buttonStyle(.bordered)
                } else {
                    Button("よびかけを とうろくする") {
                        enroller.onFinish = { fragments in
                            if !fragments.isEmpty {
                                registeredText = fragments.joined(separator: "\n")
                            }
                        }
                        Task {
                            if await WakeWordListener.requestAuthorization() {
                                enroller.start()
                            }
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    Text("『ねえ \(wakeName)』とだけ、3回 呼んでください。\nききとった とおりの ことばを おぼえます。")
                        .font(.system(size: 12, design: .rounded))
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                    if !registeredList.isEmpty {
                        Text("とうろくずみ: \(registeredList.joined(separator: "、"))")
                            .font(.system(size: 12, design: .rounded))
                            .foregroundStyle(.secondary)
                        Button("とうろくを クリア") { registeredText = "" }
                            .font(.system(size: 12, design: .rounded))
                    }
                    if !enroller.statusText.isEmpty {
                        Text(enroller.statusText)
                            .font(.system(size: 12, design: .rounded))
                            .foregroundStyle(.secondary)
                    }
                }
            }
            Text("アプリを ひらいている あいだだけ、よびかけを まちます。\nきこえたら そのまま ろくおんが はじまります。\nでんちの へりは はやくなります。")
                .font(.system(size: 12, design: .rounded))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            }

            Divider().padding(.horizontal, 24)
            HStack(spacing: 12) {
                Text("つながりかた")
                    .font(.system(size: 15, weight: .bold, design: .rounded))
                Button("こうしん") { runtime.refreshDiagnostics() }
                    .font(.system(size: 13, design: .rounded))
                    .buttonStyle(.bordered)
            }
            VStack(alignment: .leading, spacing: 3) {
                ForEach(Array(runtime.diagnosticLines.enumerated()), id: \.offset) { _, line in
                    Text(line)
                        .font(.system(size: 13, design: .rounded))
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .padding(.horizontal, 24)
            .onAppear { runtime.refreshDiagnostics() }

            Divider().padding(.horizontal, 24)
            Text("ログ (最新14行)")
                .font(.system(size: 15, weight: .bold, design: .rounded))
            VStack(alignment: .leading, spacing: 3) {
                ForEach(Array(log.lines.suffix(14).enumerated()), id: \.offset) { _, line in
                    Text(line)
                        .font(.system(size: 11, design: .monospaced))
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .padding(.horizontal, 16)
            Spacer()
        }
        .padding(.top, 32)
        .padding(.bottom, 48)
        }
    }
}

/// 標準カメラ UI (UIImagePickerController) の SwiftUI ラッパー。
struct CameraPicker: UIViewControllerRepresentable {
    let onPick: (UIImage?) -> Void

    func makeUIViewController(context: Context) -> UIImagePickerController {
        let picker = UIImagePickerController()
        picker.sourceType = UIImagePickerController.isSourceTypeAvailable(.camera) ? .camera : .photoLibrary
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ controller: UIImagePickerController, context: Context) {}

    func makeCoordinator() -> Coordinator { Coordinator(onPick: onPick) }

    final class Coordinator: NSObject, UIImagePickerControllerDelegate, UINavigationControllerDelegate {
        let onPick: (UIImage?) -> Void
        init(onPick: @escaping (UIImage?) -> Void) { self.onPick = onPick }

        func imagePickerController(_ picker: UIImagePickerController,
                                   didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]) {
            onPick(info[.originalImage] as? UIImage)
        }

        func imagePickerControllerDidCancel(_ picker: UIImagePickerController) {
            onPick(nil)
        }
    }
}

/// 録音レベルの波形 (直近40点 ≒ 2秒分を縦バーで流す)。
struct WaveformView: View {
    let levels: [CGFloat]

    var body: some View {
        HStack(spacing: 3) {
            ForEach(0..<40, id: \.self) { index in
                let level: CGFloat = index < levels.count ? levels[index] : 0
                Capsule()
                    .fill(Color(red: 0.90, green: 0.30, blue: 0.35).opacity(0.85))
                    .frame(width: 4, height: 4 + level * 32)
            }
        }
        .animation(.easeOut(duration: 0.08), value: levels)
    }
}

#Preview {
    ContentView()
}
