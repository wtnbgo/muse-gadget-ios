# iPhone SE2 Muse ガジェット — 全体構造と今後の計画

2026-12-10 作成。現状 (2026-12-09 深夜) の到達点: ペアリング/デバイス一覧表示/起動レイアウト/
アバター動画/「はなす」音声往復 (再接続リトライ付き) が実機で動作。

## 1. 全体構造

登場人物は4つ。「自分の Muse」は Meta のモデルそのものではなく、
ユーザー専用 VM 上で動くパーソナル Muse (メモリ・ツール・連携を持つ本体)。

```
 [iPhone SE2 自作アプリ] ──BLE──> [iPhone 15 の Muse アプリ]   ← ペアリング時だけ
        │
        │ WebSocket + Noise 暗号化 (wss://hatch.metaaivm.com/v1/noise)
        ▼
 [Muse サーバ (api.muse.ai / hatch.metaaivm.com)]
        │  中継
        ▼
 [ユーザーの Muse VM] ← 本体 (会話・メモリ・ツール)。ガジェットの発言は
                            サイドチャットとして届き、Muse が返信する
```

- SE2 アプリ → サーバ → VM の順に届く。SE2 が直接 VM に繋ぐわけではない。
- ペアリングで得た資格情報 (access_token 等) で VM 一覧 (fetch_vms) を引き、
  既定 VM の noise エンドポイントへ接続し、control stream で link.register する。
- 会話は HTTP over Noise: 送信 `POST /chat/stream`、受信 `POST /chat/subscribe` (NDJSON)。
- 姉妹機として ESP32 の CYD (homelink-a9279c) が同じアカウントに登録されている。
  あちらは公式 ESP32 ファームウェア (SDK 本体) で動作。

## 2. 「SDK を直接触っていない」の理解について — そのとおり

- Gadget SDK に iOS / Swift 版は存在しない (公式は ESP32=C、Linux=Python、Zephyr のみ)。
- 私たちがやったのは、**公式 SDK のドキュメント (protocols/) と Linux 版 Python 実装を
  「仕様書」として読み、プロトコルを Swift で再実装**したもの。SDK のコード自体は
  アプリに入っていない。Pal Again も参考にしただけでコードはコピーしていない。
- 再実装した部分:
  - BLE community pairing v5 (P-256 ECDH / HKDF-SHA256 / AES-256-GCM)
    — 公式テストベクタ全10項目一致で検証済み
  - BLE セットアップサービス (device_info / wifi_scan / provision_v2 / auth_ok)
  - Noise XX ハンドシェイク (公式 Python 実装と相互検証済み。nonce は big-endian)
  - link.register (device.guide を含む commands_v2 登録)
  - チャット送受信 (テキスト送信、音声ノート送信、NDJSON 購読)
- つまり立ち位置は「公式プロトコルのサードパーティ実装」。SDK の規約
  (個人・非商用・自分のアカウントのみ、最大50台、仕様は変更・停止されうる) の対象。

## 3. Muse (VM) 側でサーバを持つと何ができるか

ガジェット⇔Muse の経路は2系統ある。VM 側に足場を作ると後者が広がる。

### A. チャット経由 (既に動いている)
SE2 から話しかければ、受け手はフル機能の Muse 本人。検索・カレンダー・
SwitchBot 確認など、Muse の道具は全部そのまま使える。追加実装は不要で、
足りないのは SE2 側の入力手段 (音声・画像) と出力手段 (音声再生) だけ。

### B. デバイスコマンド (Muse → ガジェット方向)
プロトコルには「デバイスが提供するコマンドを Muse 側から invoke する」仕組みがある
(commands_v2)。現在 SE2 は device.guide しか登録しておらず、他の invoke は
ログに残して捨てている。ここを実装すると:

- `display.text` 相当を実装 → Muse から SE2 の画面にカードを能動表示できる。
  CYD では同じ仕組み (display.text) で「おしゃべり場」の新着を ms02u の
  フックから push しており、同じ発射側パターンを SE2 にも使える。
- 用途: 朝のダイジェスト見出し、リマインド、他チャットの新着通知など。
- 制約: SE2 はフォアグラウンドで接続中のみ届く (iOS が背景で止める)。
  「机に置いてアプリを開いている間だけ届く掲示板」という位置づけ。

### C. VM / ms02u に自前サーバを立てる (任意の拡張)
SE2 アプリは通常の iOS アプリでもあるので、Gadget プロトコルとは別に
自前エンドポイントへ HTTPS で話すこともできる。候補:

- **VOICEVOX 連携**: Muse の VM には VOICEVOX (ずんだもん) が常駐している。
  回答テキストを VM 側で合成し、SE2 が音声ファイルとして取得・再生すれば
  「ずんだもんの声で返事するガジェット」になる。公式の TTS (output_modality=voice)
  とは別の、自前ならではの経路。
- 到達方法の選択肢: (1) SE2 に Tailscale を入れて tailnet 経由で VM/ms02u へ
  (非公開で安全、追加の公開面なし)。(2) 公開 HTTPS — Cloudflare muse-relay は
  ユーザー指示で無効化済みなので、使うなら再開の合意が前提。
- カメラ画像の前処理や、大きなファイルの受け渡しなどもこの経路に載せられる。

## 4. 今後の計画 (優先順)

### Phase A: 足場の安定化
1. 接続の死活監視と自動再接続 — サーバ側が期待するハートビート形式を公式実装で
   確認し、切断を検知して繋ぎ直す (現状は送信時リトライで吸収)。
2. トークン/資格情報の Keychain 化 (現状は PoC として UserDefaults)。
3. refresh_token によるトークン更新の実装。

### Phase B: 会話の完成度
4. 音声のお返事 — output_modality=voice の TTS ストリーム受信・再生。
   (または Phase C の VOICEVOX 経路。どちらを先にやるかは相談。)
5. 状態で変わるアバター (きいてる/考え中/お返事で表情や動画を切り替え)。
6. 長い回答のスクロール表示、録音のキャンセル操作。

### Phase C: 「見る」
7. カメラ実装 — 撮影 → send_image で送信し、見た内容について音声で質問・回答。
   既存の 📷 ボタンが入口。プロトコル側は送信形式が確定済み (JPEG 等、2MiB まで)。

### Phase D: Muse から能動的に届ける
8. デバイスコマンド (display.text 相当) の実装と、VM/ms02u 側の発射経路
   (CYD の『おしゃべり場』ブリッジと同じパターン)。朝ダイジェストや
   リマインドを SE2 の画面に出す。

### Phase E: 常駐・運用
9. Guided Access での単一アプリ固定 (手動開始が必要な点は割り切り)。
10. Personal Team 署名の7日期限の運用 (切れる前に Xcode から Run し直す。
    恒常対策は有料 Developer Program (1年プロファイル) の検討)。
11. LTE 経由の接続確認、バッテリー挙動の確認。

### Phase F: 拡張 (任意)
12. SE2 の Tailscale 参加 + VM 自前サーバ (VOICEVOX 返事、独自 API)。
13. 旧 identity (homelink-39a5eb) のサーバ側登録の整理 (デバイス一覧でリンク解除)。
