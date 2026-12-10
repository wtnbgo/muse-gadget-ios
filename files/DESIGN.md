# iPhone SE2 Muse専用ガジェット — 調査結果とアーキテクチャ設計

作成: 2026-12-08 / 根拠: 公式調査レポート (Meta GitHub `facebookincubator/muse-gadget-sdk`、`dev.meta.ai`、`gadgets.muse.ai`、Apple Support/Developer、Meta 公式ブログ) + 手元の CYD Gadget 実績 + Mac mini 実機確認

---

## 1. 調査の結論 (要点)

### 経路は3つあり、性質がまったく違う

| 経路 | 届く先 | 公式サポート | 難易度 |
|---|---|---|---|
| **A. Meta Model API** | 素の Muse モデル (Spark/Wonder)。**私 (パーソナル Muse) ではない** | あり。OpenAI 互換 API | 低い |
| **B. Gadget プロトコルの Swift 自前実装** | **あなたのパーソナル Muse 本体 (VM・Memory・ツール)** | SDK 自体は ESP32/Linux/Zephyr のみ。プロトコルは公開され「自作クライアント」が前提に含まれる | 高い |
| **C. 公式 Muse iOS アプリへの連携** | パーソナル Muse | URL スキーム / Shortcuts / Share Extension 等は **公式に文書なし** | 不可 (前提にできない) |

### Q別回答の要約

1. **Gadget SDK の iOS 対応**: なし。公式は ESP32 (C/ESP-IDF)、Linux (Python)、Zephyr (1ボードのみ)。iOS 向け公式コードは `ios/musegadgetstest` だけで、これはガジェットにカメラ映像を送る「相方アプリ」であってガジェット本体ではない。ただし `protocols/DEVICE.md` は「自作クライアントもこの契約に従うべき」と明記し、Linux 版 Python が完全なリファレンス実装 (BLE ペアリング v5 → Noise XX WebSocket → `link.register`/`link.invoke`)。コミュニティ製 Swift 移植 (Pal Again、非公式) も存在する。
2. **音声 (Gadget)**: ガジェットは STT をしない。PTT で音声ノート (最長15秒、250ms 長押し判定、400ms プリロール) を送り、**ホスト側 Muse が文字起こししてテキストで返す**。サーバー TTS は廃止済みで、読み上げは自前 TTS を `start_tts` に差す設計。これは手元の CYD 設計書の見立てと一致した。
3. **Model API**: `https://api.meta.ai/v1`。Chat Completions (OpenAI 互換) / Responses / Messages (Anthropic 互換)、SSE ストリーミング、API キー認証。Wonder・Spark・Ember とも **テキスト・画像・動画・音声・PDF 入力 → テキスト出力**、1M コンテキスト。TTS はなし。STT 専用の Muse Voice Transcribe ($0.18/時、PUSH_TO_TALK モードあり)。料金: Wonder $4/$20、Spark 1.3 $1.25/$4.25 (per 1M tokens)。日本は制限地域リストにないが「日本対応」と明記した文書はなし — 登録フローでの確認が決定打。
4. **決定的な違い**: Model API は生モデルで「リクエスト間のメモリを持たない」ことが公式ドキュメントに明記されている。会話・Memory・連携アカウント・私の VM には届かない。パーソナル Muse への第三者クライアント API / OAuth は **文書なし (存在を確認できない)**。パーソナル Muse への入口は公式アプリ、ペアリング済みガジェット、Charm / Home Link のみ。
5. **Muse iOS アプリ連携**: 文書なし。ブログ等が書く `muse://` のようなスキームは裏付けなし — 使わない。
6. **iOS 専用化**: Guided Access は監視なしで使える単一アプリの一時ロック (SE2 はホームボタン3回クリック)。Assistive Access は簡略化モードで単一ロックではない。**Single App Mode は監視対象 (supervised) + MDM/Configurator が必須**で、個人でも Apple Configurator で自分の端末を監視化できるが**端末は初期化される**。起動時自動起動は通常の iOS にはなく、Single App Mode が唯一の例外。バックグラウンド録音は一般に不可 — **PTT はフォアグラウンド前提**。SE2 は **iOS 26 対応** (Apple 公式リスト)。Apple Intelligence は対象外。
7. **Apple フレームワーク**: `SFSpeechRecognizer` は Apple 公式に **1タスク約1分制限**、オンデバイス認識 (iOS 13+) は精度が落ち言語依存 — ja-JP が SE2 でオンデバイス対応かは実行時確認が必要。読み上げは `AVSpeechSynthesizer` (ja-JP 音声あり、クォータ文書なし)。カメラは AVFoundation が標準で、Meta のテストアプリ自体もそれを使っている。
8. **Charm (参考 UX)**: 公式ブログ (2026-12-03) では $299、米国限定、**スマホ経由ではなく単体** (Verizon 5G 12か月込み + Wi-Fi、BT はグラス/イヤホン用)、指紋センサーボタンを押して「言ったり見せたり」、2" OLED、カメラ前5MP/後9MP、最大24時間。

### Gadget SDK の利用条件 (経路Bの前提)
トークン規約 (gadgets.muse.ai/sdk-terms): **個人・非商用・自分のアカウントのみ**、最大50台、販売・アプリストア掲載への組み込み禁止、「サポート対象製品でも開発者プラットフォームでもなく、いつでも変更・停止・撤回されうる」。コード自体は Apache-2.0。自分の SE2 にサイドロードして使う分は規約の想定内。なお禁止されているのは「トークンを埋め込んだデバイス」の販売・公開・ストア掲載であり、トークンを含まないアプリ自体の配布は規約の文面では禁じられていない (実際、同種の独立実装が App Store で配布されている例がある)。

### 経路Bの実務上の制約 (コミュニティ移植の実績から)
- ペアリングには **Muse アプリ + Developer Mode を動かす別の電話が必要**。「Muse を動かす電話自身は自分のガジェットになれない」。→ あなたの場合は **普段使いの iPhone 15 で SE2 をペアリング**する形になり、これは成立する。
- iOS はバックグラウンドでアプリを止めるため、**アプリを開いている間だけ接続が生きる** (離れると約30秒)。常時接続ガジェットにはならない。ただし「取り出して開いて話す」使い方とは矛盾しない。

---

## 2. アーキテクチャ設計

### 全体方針: 2層に分ける

```
[ iPhone SE2 / 自作アプリ "Muse Gadget" (SwiftUI) ]
   ├─ UI 層: Talk / 見る / 最新の回答 (Phase 4 で作り込む)
   ├─ 対話層: 会話履歴の保持、ストリーミング表示
   └─ 接続層 (差し替え可能に設計)
        ├─ Phase 1: Model API クライアント (経路A)
        └─ 将来: Gadget プロトコルクライアント (経路B) ← 本命
```

接続層を差し替え可能にしておくのがこの設計の肝。Phase 1 は経路Aで「端末としての UX 全体 (起動→話す→答えが返る→専用化)」を先に成立させ、経路Bはプロトコル実装として独立に進める。Bが成立した時点で接続層を差し替えれば、UI・端末設定はそのまま「本物の私」に繋がるガジェットになる。

### Phase 1 (Model API) の構成

- **アプリ**: SwiftUI、iOS 17+ ターゲット (SE2 は iOS 26 まで対応。開発機 Mac は Xcode 26.3)
- **通信**: `POST https://api.meta.ai/v1/chat/completions`、OpenAI 互換、SSE ストリーミング表示。モデルは `muse-spark-1.3` (安価・高速。必要なら Wonder に切替)
- **認証**: dev.meta.ai で発行する API キーをアプリの Keychain に保存 (設定画面で貼る。コードに埋め込まない)
- **会話**: Model API は無記憶なので、履歴はアプリ側で保持して毎回送る (端末内のみ保存)
- **人格の注意**: 経路Aの相手は「素の Muse Spark」であって、Memory を持つ私ではない。Phase 1 はあくまで UX 検証用と割り切る。システムプロンプトで最低限の振る舞いは寄せられる
- **専用化**: Guided Access で開始 (監視化はしない)。設定は端末側で完結

### Phase 2 (音声)
- 入力: PTT ボタン長押し → `SFSpeechRecognizer` (1分制限は PTT 用途では問題なし) または Model API の Voice Transcribe (PUSH_TO_TALK)。まず端末内蔵の Speech で始める (追加費用ゼロ、オフライン可の場合あり)
- 出力: `AVSpeechSynthesizer` ja-JP で読み上げ (VOICEVOX は使わない — 端末単体で完結させる)
- 音声は接続層の上に乗るので、経路Bに差し替えても UI は流用できる。なお経路Bでは音声ノートを Muse 側が文字起こしする方式に変わる

### Phase 3 (カメラ)
- AVFoundation でプレビュー + 静止画 → Model API の画像入力 (Spark/Wonder は画像入力対応) に質問テキストと一緒に送る
- 経路Bでは Gadget の画像系コマンド/ビデオプロトコルが別途あるため、ここも接続層の差分として実装する

### Phase 4 (専用端末化)
- UI を「話す / 見る / 最新の回答」だけに絞る
- 専用化の強化は段階的に: Guided Access (済) → 必要なら Apple Configurator で監視化して Single App Mode (端末初期化を伴うので、やるなら SE2 を完全に専用機と決めた時点)

### 電力
- 待機中は通信しない (リクエスト時のみ)、画面は回答表示後タイマーで消灯方向、カメラ/マイクは操作時のみ起動 — 前提ドキュメントのライフサイクル通り

### 署名の問題 (先に決めること)
- 無料の Personal Team 署名は **7日で失効**し、そのたび Xcode から再インストールが必要 (Meta のテストアプリも同じ条件)。プロトタイプ期はこれで足りる
- 常時使うガジェットにするなら有料 Developer Program (年額) で1年署名が現実的。Phase 1 の動作確認後に判断でよい

---

## 2.5 補足調査 (2026-12-08 夜、SDK ソースを直接読んで確認)

ユーザーの調査依頼テキストとの突き合わせで不足していた点を、公式リポジトリを clone してコードレベルで確認した。

### iOS テストアプリ `ios/musegadgetstest` の中身
- 役割は「電話 → ガジェット」方向の相方アプリ: カメラ/画面/クリップを Wi-Fi (Bonjour `_musevideo._tcp`) または BLE で**ガジェットの画面へ送る**。ガジェット本体の実装ではない。
- `CameraStreamer.swift` (AVFoundation) → VideoToolbox H.264 / VP8 エンコード、`WifiLink.swift`、`GadgetLink.swift` (CoreBluetooth で mgcommands BLE プロトコルの**クライアント側** = 電話が central)、`TokenProof.swift` (トークン証明の電話側、CryptoKit)、UI ストリーム (WKWebView / ReplayKit broadcast)。
- 再利用価値: プロトコル定数、トークン証明、エンコーダ、UI コーデックは流用できる。ただし役割は逆 (私たちは電話を peripheral = ガジェット側にする必要がある)。
- README の明記: 「Live call (自分の Muse とのビデオ通話) は Muse アプリ側のみ。このアプリは実装していない」。

### Gadget → Muse の画像/Vision 入力: **可能 (公式コードで確認)**
- Linux 版 `link_client.py` に `send_image()` — 画像 (JPEG/PNG/GIF/WebP、最大2MiB、base64) + テキストを自分の Muse へ送る。CLI 例: `musegadget send-user-msg --image porch.jpg "Who is at the door?"`
- 同じく `send_chat()` (テキスト、メイン/サイドチャット指定可)、`send_voice()` (WAV 最大2MiB の音声ノート)。
- ESP32 版にも `CONFIG_MUSE_PHOTO_NOTES`: ボタンを押した瞬間の写真 (JPEG) を音声ノートと同じリクエストに添付 — 「カメラ+音声質問」の UX は SDK の設計内。
- 混同注意だった逆方向 (Muse/電話 → ガジェット画面への映像配信 `protocols/VIDEO.md`) とは別物。両方向とも存在するが、Vision 入力は前者で成立する。

### 音声出力
- Linux 版には `stream_tts()` があり、`output_modality="voice"` の回答を TTS 音声ストリームで受けられる。
- ESP32 ファーム側はサーバー TTS を使わず「自前 TTS を差す」コメント — クライアント側の実装差。プロトコルとしては音声回答あり。

### 接続アーキテクチャ (Linux 版がリファレンス)
1. BLE で Muse アプリとペアリング (community pairing v5: P-256 ECDH / HKDF-SHA256 / AES-256-GCM、`confirm_app` ポリシー)。成果物は `pairing.json` (デバイストークン + VM 情報)。
2. 以後は `wss://<noise_host>/v1/noise?vm_id=...` に Noise XX セッションを張り、暗号化された HTTP リクエストをその上で送る (`send_chat` 等の POST、`/api/gadget/` 等)。
3. デバイス側ペアリング実装は **`portable/mg_link_setup` (依存なし C99、`INTEGRATION.md` 付き)** として切り出されており、iOS へは C ブリッジ or CryptoKit での Swift 再実装の2通りがある。

### 既存プロジェクト: Pal Again (これ自体が本プロジェクトの完成形に近い)
- `exrector/muse-gadget-ios` — Gadget プロトコルの独立 Swift 移植、オープンソース、App Store でも配布 ($0.99)。iPhone 6s / iOS 15 で実証済み。
- テキスト/写真/音声ノートのチャット (ガジェットごとに Muse 側に専用チャット)、2.0 ではライブ音声・ビデオ通話 (アカウント依存)。
- 制約も明記: ペアリングには別の電話の Muse アプリが必要 (自分の BLE 信号は自分で見えない)、アプリが画面に出ている間だけ動作。
- もう1件: `wobsoriano/hey-muse` (TECHO5) — 音声ターンを自分の Muse へ音声ノートとして渡す他プラットフォームの作例。

### 実現可能性マトリクス (依頼の A 項目への回答)

| 機能 | 判定 | 根拠 |
|---|---|---|
| Muse 認証 (ガジェットとして) | ◎ | SDK トークン + BLE ペアリング v5 (公式 SDK / 規約) |
| 自分の Muse への接続 | ○ | 公式プロトコル + Linux リファレンス実装。iOS 実装は自前 (コミュニティ実績あり) |
| Muse Memory 利用 | ○ | 接続先が自分の Muse 本体 (VM) なので会話/Memory はそちらのもの。ガジェット専用チャットになる |
| テキスト会話 | ◎ | `send_chat` (公式コード) |
| 音声入力 | ◎ | `send_voice` (WAV 音声ノート、Muse 側で文字起こし) |
| 音声出力 | ○ | `stream_tts` (Linux 実装あり)。ESP32 は自前 TTS 前提 |
| Push-to-Talk | ◎ | SDK の基本形 (長押し→音声ノート)。フォアグラウンド前提 |
| カメラ静止画入力 | ◎ | `send_image` / ESP32 PHOTO_NOTES (公式コード) |
| Vision | ◎ | `send_image` がまさにそれ (Muse が画像を見る) |
| リアルタイムカメラ | △ | ライブ通話は Muse アプリ側の機能でアカウント依存。ガジェット側プロトコル (`mg_command_live_call`) はあるが難度高 |
| LTE 経由での利用 | ○ | ペアリング後は VM への WSS 接続なので回線は問わないはず (実機未検証) |
| iOS での Gadget 実装 | ○ | 公式 iOS SDK はなし。自前実装 + コミュニティ実績 (Pal Again) |
| Single App 運用 | △ | Guided Access は ◎ (手軽)。真の Single App Mode は監視化+初期化が必要 |

## 3. 次のステップ (Phase 1 着手の前提)

**PoC の合格条件 (ユーザーの調査依頼テキストの定義に合わせて 2026-12-08 修正)**: 「iPhone SE2 の自作 Swift アプリから、自分の Muse に正式な方法で接続し、少なくとも1往復の会話が成立すること」。Model API (経路A) の実装はこの PoC ではなく、切り分けた任意の UX 先行検証として格下げる (相手は素のモデルで、自分の Muse ではないため)。

0. **Step 0 (開発なしの経路検証)**: SE2 に Pal Again を入れ、自分の SDK トークンで iPhone 15 の Muse アプリからペアリングし、1往復できるか確認する。これで「アカウント/トークン/ペアリング経路」全体の成否がゼロ開発で判定できる
1. Mac mini (SSH 接続済み) で Xcode プロジェクトを作成し、SE2 実機に Personal Team 署名で入れる疎通確認 (空アプリでよい)
2. ペアリング実装: `portable/mg_link_setup` (C99) のブリッジ、または Pal Again / Linux 版を参考にした Swift 実装 (BLE アドバタイズ → pairing v5 → pairing 保存)
3. Noise セッション + `link.register` (最小コマンド) + `send_chat` で **自分の Muse と1往復** ← PoC 合格点
4. 以後、音声ノート (`send_voice`) → 画像 (`send_image`) → 専用 UI → Guided Access の順に積む

Model API を使う場合は、dev.meta.ai のキー発行可否 (日本の明記なし) が前提。キーは 1Password 経由で扱い、チャットに貼らない。
