# Muse Gadget プロトコル実装ノート (SE2 自作アプリ)

公式 Gadget SDK のドキュメント (`protocols/`) と Linux 版 Python 実装を仕様として読み、
iPhone SE2 向けに Swift で再実装した際の確定事項をまとめる。
出典は公式リポジトリ `facebookincubator/muse-gadget-sdk` (ローカル clone: `sdk-src/`、
本リポジトリには含めない)。「実測」と書いたものは SE2 実機 + 実アカウントで確認済み。

最終更新: 2026-12-10

## 0. 全体像

```
SE2 アプリ ──BLE──> Muse アプリ (iPhone 15)        … ペアリング/プロビジョニングのみ
SE2 アプリ ──WSS+Noise──> hatch.metaaivm.com ──> ユーザーの Muse VM … 会話
```

- SDK トークン (`mgst_...`) は gadgets.muse.ai で発行。**アカウントに1つだけ**で、
  最大50台のデバイスで共用する (機器別ではない。2026-12-09 ユーザー確認)。
- ペアリングで得る資格情報 (access_token / refresh_token 等) がデバイス個別のもの。
- アプリはフォアグラウンドの間だけ接続が生きる (iOS の制約)。

## 1. Identity

- ランダムなローカル MAC を1回生成して端末に保存し、ID を導く (公式 identity.py と同じ考え方)。
  - `device_id` = `hatch-link:<mac>`
  - `node_id` = `homelink-<mac 末尾6桁 (小文字)>`
  - BLE 広告名 = `MuseGadget<mac 末尾6桁 (大文字)>`
- アプリを削除すると保存データごと消え、再インストールで identity は再生成される (実測)。

## 2. BLE セットアップサービス

- Service UUID: `7FDD3D1C-38EA-46CF-8B46-314ECF5F240C`
  - RX (書込): `4D593029-28A2-4A6E-A1F0-3C2D5E8F9B01`
  - TX (通知/読取): `D75DC4CA-7B2B-4E9C-8F0A-1D2E3F4A5B6C`
- iOS をペリフェラルにすると manufacturer data は載せられない。サービス UUID + ローカル名で
  発見させる (公式の電話側アプリはこれで発見できる。実測)。
- チャンク分割: 先頭バイト `0xFE`, index, total, fragment… の形式。
  パケット最大は min(mtu-3, 160) バイト。
- TX の Read は最後に送った平文ステータスを返す。

### 2.1 平文アクション (暗号化なしで処理するもの)
`pairing_client_hello` / `pairing_encrypted` / `get_device_info` / `get_version`

### 2.2 device_info の契約 (門番ポイント — 実測で確定)

返す JSON の主な項目: `type: "device_info"`, `node_id`, `version`, `firmware_version`,
`build_sha`, `network_ready: true`, `device_id`, `mac`, `model: "hatch_link"`,
`pairing_protocol: 5`, `pairing_auth: "none"`, `pairing_auth_epoch: 0`,
`pairing_policy: "confirm_app"`。

- **`wifi` フィールドは送らないこと。** 欠落は仕様上 `"required"` 扱いで、
  Wi-Fi フロー形式のプロビジョニングになる (CYD と同じ)。
- `wifi: "none"` を申告すると、Muse アプリはそのデバイスを musegadgets 基盤前提で判定し、
  基盤を持たない自作デバイスは「設定する前にファームウェアをアップデートする必要があります」
  と弾かれる (get_device_info のプローブだけで切断され、hello が来ない)。**実測で確定した
  デバイス一覧に載らない問題の真因。**
- バージョン申告は `1.0.0` に統一する (現行 SDK の `esp32/version.txt` と同じ)。
  旧プレースホルダ `999.0.0` に揃えても警告は消えなかった。
- 平文 `get_version` には `"version:1.0.0"` をステータスとして返す (ESP32 の ble_server.c と同形)。

### 2.3 ペアリング (community pairing v5)

フロー: `pairing_client_hello` → `pairing_ready` → (暗号化) `pairing_client_finished`
→ ペアリング確定 → `pairing_confirmed` (SDK トークンを同梱) → (暗号化) `wifi_scan`
→ (暗号化) `provision_v2` → ステータス `wifi_connecting` / `wifi_connected` / `auth_ok`。

- 暗号: P-256 ECDH → トランスクリプトハッシュ → HKDF-SHA256 でセッション鍵導出 →
  AES-256-GCM レコード。ポリシーは `confirm_app` (物理ボタン不要、アプリ側の同意で確定)。
- **公式テストベクタ `linux/tests/vectors/link_pairing_v5.json` の全10項目と一致**を
  Mac 上の検証ハーネス (`app/tools/PairingVectorTest`) で確認済み。
- `wifi_scan` には公式 Linux 版と同じく
  `{"ssid": "Use current connection", "rssi": -40, "secure": false}` を1件返す。
  空リストだと Muse アプリの Wi-Fi 選択画面が先に進まない (実測)。
  iOS 側に実 Wi-Fi 設定は無いので、provision_v2 の ssid/password は検証だけして捨てる。
- provision_v2 の検証条件: ssid/password が文字列、access_token/refresh_token 非空、
  token_type = "device"、api_url / api_url_v2 / noise_host が許可リスト内
  (api: `https://api.muse.ai`, `https://hatch-api.meta.ai`)。
- `auth_ok` を返したら約1秒後に BLE セットアップ窓口を閉じる (公式の終わり方。
  公式 Linux は 1.5 秒後に BLE サーバ自体を停止する)。窓口を開けたままだと
  スマホ側アプリが完了画面で固まることがある (2026-12-20、Linux 自作実装で実測。
  ガジェット側から切断すれば解消し、登録自体はそれ以前に確定している)。
  ペアリング完了後に Muse アプリ側が BLE を切るのは正常。

## 3. VM への接続 (Noise over WebSocket)

1. `GET {api_url_v2}/fetch_vms` — Bearer = ペアリングで得た access_token、
   `X-API-Version: 1.0.0`。応答の各 VM: `vm_id`, `vm_name`, `vm_auth_token`,
   `vm_ws_url` または `vm_url`, `is_default`。既定 VM を選ぶ。
2. `wss://<noise_host>/v1/noise?vm_id=<vm_id>` へ WebSocket 接続 (Bearer = vm_auth_token)。
   noise_host の既定は `hatch.metaaivm.com`。
   - **vm_id のハイフンを %2D にエンコードしてはいけない** (サーバが VM を引けず
     アップグレード拒否。実測)。公式 Python の quote safe 集合に合わせ、そのまま送る。
3. Noise XX ハンドシェイク (initiator)。
   - **nonce の IV は `0x00000000 || nonce` を big-endian で並べる。** 標準 Noise の
     little-endian とは違う、公式実装独自の癖。公式 Python 実装 (NoiseXXResponder) との
     相互検証ハーネス (`app/tools/NoiseCrossTest`) でハンドシェイク3メッセージ・
     handshake hash・transport 復号まで一致確認済み。
4. transport は最大 65489 バイトでチャンク分割/再組み立てする。
   サービスフレーム (ApplicationRequest/Response, BodyChunk, Reset) の上に
   ServiceRequest/Response を載せる最小 protobuf ワイヤ形式。service 値は daemon=0、gadget=6。

## 4. link.register

- control stream (`POST /api/gadget/control`, service=gadget) を開き、`link.register` を送って
  ACK (status 200) を待つ。登録が完了するとサーバからエージェント名が配信される。
- 送る内容の要点: `node_id`, `display_name: "MuseGadget"`, `platform: "ios"`,
  `version: "1.0.0"`, `device_family: "gadget"`, `model_id: "iphone-se2-gadget"`,
  `metadata.model_name: "iPhone SE2"`, `is_wakeup_supported: false`, `commands_v2`。
  - `model_id` は `[a-z0-9-]{1,64}`、`muse-` 始まりは予約。`metadata.model_name` は印字可能 ASCII。
- `commands_v2` には `device.guide` を登録し、invoke にはガイド本文で応答する。
  それ以外の invoke と `link.unpaired` はログに残す (未実装コマンドの切り分け用)。
- リンク解除 (unpaired) されると保存資格情報は失効し、自動接続が HTTP 401 になる (実測)。

## 5. チャット

- 送信: `POST /chat/stream`、購読: `POST /chat/subscribe` (NDJSON ストリーム)。
  どちらも HTTP over Noise で送る。
- ヘッダ: stream には `Content-Type: application/json`, `x-request-id: <UUID>`,
  `x-app-id: musegadget`。subscribe には `Content-Type: application/json`,
  `Accept: application/x-ndjson`。
- **session_id は UUID 形式必須。** 固定文字列では subscribe / stream とも HTTP 400 (実測)。
  端末に UUID を1つ保存して専用サイドチャットとして使い続ける。
- 新規セッションへの subscribe は 404 になるため、公式 `send_and_wait` と同じ順序:
  「先に購読を試す → 404 なら送信してチャットを作る → 購読し直す」。
- 購読イベントは `{"type":"event","event":"<name>","payload":{...}}` 形式。
  回答の組み立てに使うのは `delta.text_append` (本文の差分)、
  `delta.message_done` / `message.assistant` (確定本文: display_text / content)。
  payload の session_id が自分のセッションと一致するものだけ拾う。
- テキスト送信の本文: `{message, output_modality: "text", device_id: <node_id>, session_id}`。
- 音声ノート送信 (公式 send_voice 形式):
  `{message, device_id, items: [{type: "file", mime_type: "audio/wav",
  filename: "voice_note.wav", data_base64}], session_id}`。
  WAV は最大 2MiB (16kHz/モノラル/16bit で約55秒が上限の目安)。
  `output_modality: "text"` を明示しても受理され、テキスト回答が返る (実測)。
- 画像送信 (公式 send_image 形式): items に image/jpeg 等の file を載せる (最大 2MiB)。
  SE2 側は未実装 (Phase C)。
- 音声回答: `output_modality: "voice"` を指定すると TTS ストリームで返る (未実装、Phase B)。

## 6. アバター取得経路の調査 (2026-12-10 probe 実測)

ユーザーの Muse アバター設定に SE2 の表示を同期させるため、接続時に届く
データの構造 (キー名のみ) を実機ログで調べた。結果、**リンク経路には
アバター情報は含まれない**:

- fetch_vms の VM エントリのキー: default / notary_token_expiration_ts /
  vm_auth_token / vm_id / vm_ingress_kind / vm_is_work / vm_name /
  vm_notary_tokens / vm_state / vm_type / vm_ws_url (画像系フィールドなし)
- link.register の応答: result は node_id / status のみ
- 登録後に届く制御メッセージは invoke 以外になし
- 公式のピクセルアバター (PIXEL_AVATAR.md) の still は、電話アプリが
  musegadgets BLE プロトコル (mgcommands.h の still image stream) で
  ガジェットへ届ける前提であり、リンク経路とは別系統。本アプリは
  セットアップサービスしか実装していないため、その経路は現状使えない
  (実装する場合は BLE プロトコル一式の追加実装になる)

残る現実的な同期経路は「会話経由」: アプリが専用チャットで同期を依頼し、
Muse が現在のアバター画像を添付して返し、アプリが返信ペイロードから
画像を取り出して表示・キャッシュする。

### BLE 本式ルート (mgcommands) の軽い調査 (2026-12-10、結論: 保留)

- mgcommands.h は 3,166 行の BLE プロトコル定義で、Control/Data の GATT
  サービス、トークン証明付きセッション、音声・動画・UI ストリーミング、
  タッチ入力、時計、ハプティクス等を含む。still 画像は動画ストリーミング
  機構 (mg_video_content_still) の一形態として電話 → ガジェットへ流れる。
- つまり本式ルートの実装は「セットアップサービスに小さなコマンドを足す」
  話ではなく、電話側レンダリング前提の表示パネルプロトコル一式を BLE で
  追加実装する話になる。自己完結した高機能端末である SE2 には過剰で、
  Muse アプリがリンク登録しただけの本デバイスに UI ストリームを
  開始するかどうかも未検証。
- 結論: **保留**。identity 方式 (下記) を正とし、会話経由はフォールバック。
  本式ルートは将来の再検討事項。

### 初回実機テストの失敗と修正 (2026-12-10 昼)

- 同期リクエストが約20回連打されるループが発生した。連鎖の内訳:
  取得失敗 → GadgetRuntime が切断・再接続して自動リトライ →
  ensureConnected 内の自動同期が needsSync のまま再発火 → 並行実行。
  対策: 同期の多重実行ガード、自動同期は起動につき1回だけ
  (ensureConnected の再接続では発火しない)、失敗時の自動リトライ廃止
  (手動ボタンからのみ)。
- 画像が拾えなかった原因: 返信側 Muse の画像は「添付」の形で届き、
  /chat/subscribe のイベントにはアプリが走査できる形で現れなかった
  (画像 item の probe は一度も発火せず)。URL 付き返信はアップロードの
  許可待ちで遅れ、その間にアプリ側の試行が先に失敗確定していた。
  対策: 依頼文で「URL を本文に直接書く」ことを明示し、アプリ側は
  最初のテキスト返信で打ち切らず、画像の兆候が拾えるまで購読を粘る
  (最大180秒)。イベント走査も形式ガードの前に行全体へ広げた。

### identity 方式アバター同期 (2026-12-17、第一候補)

公式 ESP32 のアバター同期と同じ正式経路。詳細な API 調査は
`files/GADGET_API.md` §3。

- Gadget サービス (service=6) で `GET /api/gadget/identity` を叩く。
  `gadget.identity.read` スコープが要る。応答 `result.avatar.image`
  (light/dark) と `result.avatar.video_variants` (idle/waking/working/
  making_something 等) がファイルパス (`/api/gadget/identity/avatar?...`)
  を示し、`result.updated_ms` がリビジョンになる。
- ファイルは同じ Gadget サービスで Range リクエスト (256 KiB チャンク)
  取得する。先頭ピースは 200/206、後続は 206 のみ受理。生成中コピーの
  202 は `Retry-After` (2〜60秒にクランプ) を待って最大3回再試行。
  ピース間の ETag 不一致は失敗として次回に回す。
- 静止画は `still_renditions` に webp があれば `&size=N&format=webp`
  (512px 以上で最小の候補) を付けて縮小コピーを取る。
- キャッシュ: `updated_ms` とファイル別 URL/ETag を保存し、不変なら
  ダウンロードを省略。変更時は `If-None-Match` 条件付き取得で 304 なら保持。
- アプリは接続直後 (起動につき1回) と設定画面の手動ボタンで確認する。
  手動ボタンは `updated_ms` 不変でも確認する (304 省略は許す)。
- identity が失敗した場合 (403 = スコープ欠落の可能性、通信エラー、
  パース失敗) は理由をログに残し、会話経由同期にフォールバックする。
  ただし接続直後の自動確認では、未同期/24時間超のときだけ会話経由の
  依頼を出す (チャット依頼の連打防止)。identity に画像がまだ無い
  (生成中) 場合は失敗扱いせず、手元に画像が無いときだけ会話経由を試す。

### 会話経由アバター同期の実装 (2026-12-10、フォールバック)

- アプリは接続時 (未同期または前回から24時間超) と設定画面の手動ボタンで、
  専用チャットへ自己記述の依頼文を送る: 「現在のアバター画像ファイルを
  返信に添付してください。添付できない場合は画像 URL を1つだけ含めてください」
- 返信側の処理 (LinkClient.syncAvatar): イベント JSON を再帰走査して
  画像 item (mime_type が image/* または type が image) の data_base64 /
  url を拾い、無ければ返信本文から URL を抽出 (画像拡張子や avatar を
  含むものを優先) してダウンロード。いずれも画像マジック (PNG/JPEG/GIF/WebP)
  で検証してから採用する。
- 保存先は Application Support の avatar_synced.img。ホーム画面は
  同期画像があれば最優先で表示し (静止画なので呼吸アニメーションを付ける)、
  無ければバンドル動画にフォールバックする。
- 2026-12-10 14:20 実測で判明した返信の実形: 画像 URL は本文ではなく
  **`delta.presentation` イベント**で届く。payload の `data.url` /
  `display_text` / `fallback_text` にファイル URL (例:
  `https://muse.ai/files/<id>/<id>/<id>/current-avatar.png`) が入る。
  SDK 資料・実装にこのイベントの記載は無い (テキスト系クライアントは無視する)。
  アプリの走査は「url 系キー + 画像拡張子」を候補として拾う。
- 同じ仕組みで動画も取れる: 現在のアバターには working 等の動画バリアントが
  あり (avatar.get の video_variants)、「アバター動画同期リクエスト」で
  working バリアントの mp4 を提示してもらうと presentation の data.url が
  mp4 になる。アプリは静止画の取得元 URL が変わった時 (アバター変更時) と
  動画未取得の時に動画も同期し、表示は 同期動画 → 同期静止画 → バンドル動画
  の順。外部サーバは不要 (生成は Muse 側の既存機能、配送は presentation)。

## 7. 接続の寿命 (実測)

- 登録完了後、しばらく (約90秒の事例) 放置するとサーバ側でソケットが切れており、
  次の送信が "Socket is not connected" (ENOTCONN) で失敗する。
- 現行の対策: 音声送信は失敗時にクライアントを捨てて再接続し、1回だけ再送する。
  死活監視 (ハートビート) は未実装 — 公式 ESP32 はハートビートを状態表示に含むが、
  この切断への直接の対策になるかは未検証 (Phase A の調査項目)。
- refresh_token は保存のみで、ローテーションは未実装。

## 8. 参考にした公式資料

- `protocols/DEVICE.md` — 自作クライアントも契約に従うべき旨と全体契約。
- `protocols/README.md` — device_info の項目仕様 (wifi の required/none/optional の定義を含む。
  ただし「none は BLE-only/Zephyr 向け」の記述を鵜呑みにすると §2.2 の門番に当たる。
  **成立している実機 (CYD) の申告を正とする**のが教訓)。
- `protocols/VIDEO.md` — Muse/電話 → ガジェットへの映像配信。Vision 入力とは別物。
- `linux/src/musegadget/` — pairing.py / ble_setup.py / link_client.py / muse_api.py /
  muse_turn.py / noise/ が事実上の仕様。
- `esp32/` — ble_server.c の get_version 応答や version.txt (1.0.0) を照合に使用。

## 音声のお返事 (TTS) — 2026-12-14 公式 Linux クライアントで確認

- 送信時に `output_modality: "voice"` を付けると、その返信は音声
  モダリティになる。あわせて `device: "mcu-wearable"` を付けると
  読み上げ向けの短い平文で返る (dictation 指定、任意)。
- 返信イベントの `payload.message_id` を使って、同じ Noise リンクで
  `GET /api/voice/tts-stream?message_id=<id>` (Accept: audio/mpeg)
  を叩くと MP3 が返る。404 のときは旧経路 `/voice/tts-stream`。
  TTS エンドポイントは音声モダリティの返信にしか使えない。
- 公式実装は `linux/src/musegadget/link_client.py` の `stream_tts`。

## デバイスコマンド受信 — 2026-12-14

- 制御ストリーム (`POST /api/gadget/control`) は双方向。VM からは
  `{"method":"link.invoke","id":...,"command":"display.text","params":{...}}`
  が届き、端末は `{"method":"link.result","id":<同じ id>,"ok":true,
  "payload":{...}}` (失敗時は `"ok":false,"error":"..."`) で返す。
- 使えるコマンドは `link.register` の `commands_v2` 宣言で決まる。
  本アプリは `device.guide` に加え `display.text` (text 必須、
  duration_ms 任意)、`display.draw_url` (https url 必須)、
  `display.show_animation` (消去) を宣言する。ESP32 SDK の語彙に合わせた
  (公式 ESP32 に display.text は無く画像系のみ。text は CYD 自作分と同じ)。
- 制御ストリームの keepalive は長さ 0 のメッセージ。接続の死活は
  公式クライアントと同じ WebSocket ping 20 秒間隔で見る。
