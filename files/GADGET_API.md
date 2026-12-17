# Gadget API 調査メモ

公式 Muse Gadget SDK のローカル clone (`sdk-src/`) を読み、Linux クライアントと
ESP32 ファームウェアが実際に使っている API 面をまとめたもの。2026-12-17 調査。

凡例: **[文書]** = ドキュメント記載、**[コード]** = 実装・パーサから確認、
**[推論]** = 明記がなく推測。出典は SDK 内の相対パスで示す。

## 1. 接続レイヤ

### 1.1 REST (api.muse.ai)

ペアリングで得たデバイストークン (access / refresh) を使う HTTPS API。
ベース URL は provision_v2 の `api_url_v2` (許可リストは
`https://api.muse.ai` と `https://hatch-api.meta.ai` のみ)、無ければ
`https://api.muse.ai` **[コード]** (`linux/src/musegadget/muse_api.py: api_root`,
`server_hosts.py`)。

| エンドポイント | 認証 | 内容 |
|---|---|---|
| `GET /fetch_vms` | `Authorization: Bearer <access_token>`、`X-API-Version: 1.0.0` | リースされた VM 一覧。応答 `vm_list[]` の各要素に `vm_ws_url` (旧 `vm_url`)、VM 認証トークン、`vm_name`、`vm_id`、`default`。401 はトークン失効 (リトライ無意味) **[コード]** (`muse_api.py: fetch_vms_with_status`) |
| `POST /device_token/refresh` | `Authorization: Bearer hatch_refresh:<refresh_token 本体>` | トークンペアの回転。body は `{"device_id": <node_id>, "sdk_token": ...}` (sdk_token は任意)。応答は `payload` で包まれる場合があり、`access_token` と `refresh_token` を含む。401 はペアリング喪失で再ペアリングが必要 **[コード]** (`muse_api.py: refresh_device_token`) |

注意点 **[コード]** (`muse_api.py`, `linux/AGENTS.md`「Talking to the Muse」):

- refresh では access_token を提示しない。サーバが 200 で代替トークンを返しても
  全エンドポイントで拒否される組み合わせがあり、動いている資格情報を上書きしてしまうため。
- refresh_token に既に `hatch_refresh:` プレフィックスが付いている場合、二重に付けない。
- トークンを運ぶリクエストのリダイレクトは同一オリジン内のみ、最大5回。
  refresh は 307/308 のみ追随する。
- Linux サービスは期限前にトークンを回転し、`fetch_vms` が 401 なら強制 refresh して1回だけ再試行する
  (`linux/src/musegadget/service.py: _maybe_refresh`)。

### 1.2 Noise WebSocket

- `wss://<noise_host>/v1/noise?vm_id=<vm_id>` に接続。`noise_host` の既定・許可値は
  `hatch.metaaivm.com` のみ **[コード]** (`server_hosts.py`)。アップグレード時に
  `Authorization: Bearer <vm_auth_token>`。401/403 は VM 資格情報の取り直しが正しく、
  同じベアラーの再試行ではない **[文書]** (`linux/AGENTS.md`)。
- 任意でクエリ `&app_id=` を付けられる。音声通話の identity は接続全体で固定され、
  値は正の int64 か `hatch-web` **[コード]** (`link_client.py: noise_url, validate_app_id`)。
- Noise XX ハンドシェイク (msg3 の payload は空。認証はアップグレード時のベアラー)
  の後、1本のセッション上で HTTP 風リクエストを多重化する。
- WebSocket ping は 20 秒間隔 **[コード]** (`link_client.py: PING_INTERVAL_S`)。

### 1.3 サービスタイプと HTTP over Noise のフレーミング

セッション内の各リクエストは protobuf 風エンベロープで、宛先サービスを指定する
**[コード]** (`linux/src/musegadget/noise/envelope.py: ServiceType`)。

| 値 | 名前 | 用途 |
|---|---|---|
| 0 | Daemon | VM のデーモン。チャット、音声、ファイル等ほぼ全て |
| 1 | Sentinel | SDK 内に使用箇所なし |
| 2 | Vault | 同上 |
| 3 | Authd | 同上 |
| 6 | Gadget | VM の Gadget API。「デバイス資格情報向けの面」 |

- ESP32 / Linux が実際に使うのは Daemon と Gadget のみ **[コード]**。
  Sentinel/Vault/Authd は他クライアント向け予約で、ガジェット資格情報では
  到達できない可能性が高い **[推論]**。
- フレーム種別は request (verb/path/headers/body/end_body)、response
  (status/headers/body/end_body)、body_chunk、reset (code/reason)。
  stream_id で多重化し、リクエスト・レスポンス双方とも body を分割送信できる
  (half-close 可) **[コード]** (`noise/envelope.py`, `streaming.py`)。
- daemon 宛ては service フィールドを省略する (既定値 0)。
- 制御ストリーム (`POST /api/gadget/control`, service=Gadget) だけが例外で、
  body を開いたまま長さプレフィックス (u32 LE) 付き JSON メッセージを双方向に運ぶ。
  長さ 0 のメッセージは keepalive。VM の上限は制御メッセージあたり 256 KiB
  **[コード][文書]** (`link_client.py` 冒頭, `linux/AGENTS.md`)。
- 一般リクエストの共通ヘッダは `x-request-id: <UUID>` と `x-app-id: musegadget`
  **[コード]** (`link_client.py: _http_headers`)。バッファ応答の上限は 1 MiB が目安
  **[文書]** (`linux/README.md`「History and user-VM files」)。
- BLE のみガジェットは電話リレー経由で、制御ストリームは daemon の
  `POST /link-control` に乗り、ガジェットは mgcommands の device session 越しに
  同じエンベロープを送受信する **[文書]** (`protocols/mgcommands.h` Device session,
  `esp32/docs/product-integration.md`)。

## 2. エンドポイントカタログ

Noise セッション内 (特記なきものは Daemon サービス)。REST は §1.1 参照。

| メソッド / パス | サービス | 用途 | 備考 |
|---|---|---|---|
| `POST /api/gadget/control` | Gadget | 制御ストリーム。`link.register` / `link.invoke` / `link.result` / `link.unpaired` / `link.error_report` | §6 |
| `GET /api/gadget/me` | Gadget | Muse の名前。応答 `result.muse_name` | 登録後1回読む。拒否されてもセッションは続く **[コード]** (`link_client.py: _read_muse_name`) |
| `GET /api/gadget/identity` | Gadget | アバター identity。`gadget.identity.read` スコープ必須 | §3 |
| `GET /api/gadget/identity/avatar?...` | Gadget | アバターファイル取得 (Range) | §3 |
| `POST /api/gadget/tunnel` | Gadget | ホームネットワーク・トンネル (IP パケットを BodyChunk で運ぶ) | ESP32 のみ **[文書]** (`product-integration.md`) |
| `POST /chat/stream` | Daemon | チャット送信 (テキスト/音声ノート/画像)。応答は ack (`message_id` 等) のみ | §4 |
| `POST /chat/subscribe` | Daemon | 返信イベント購読 (NDJSON)。body `{}` か `{"session_id": ...}` | §4。存在しない session は 404 |
| `GET /chat/history?limit=N` | Daemon | チャット履歴取得 | サーバ側で有効化されている場合のみ **[文書]** (`linux/README.md`) |
| `GET /api/voice/tts-stream?message_id=` | Daemon | 音声モダリティ返信の MP3 取得。旧経路 `/voice/tts-stream` は 404 時フォールバック | §5 |
| `POST /voice/realtime?call_id=` | Daemon | ライブ音声通話 (NDJSON 双方向、PCM16LE 24kHz base64) | §5 |
| `GET /voice/calls/media-endpoint` | Daemon | 映像通話のメディア終端 (host/port/vip_type) | §5 |
| `POST /voice/calls/join` | Daemon | 映像通話 JOIN (SRTP 鍵を含む payload_b64) | §5 |
| `POST /voice/end-call` | Daemon | 通話終了クリーンアップ | §5 |
| `POST /api/voice/dictation?sample_rate_hz=` | Daemon | 音声ディクテーション (NDJSON) | ESP32 のみ **[コード]** (`esp32/main/muse_chat_session.cpp`) |
| `GET /fs/raw/<path>` | Daemon | VM ファイル読み取り (Range 対応) | §7 |
| `POST /fs/upload` | Daemon | VM へファイル書き込み (multipart) | §7 |
| `POST /fs/read`, `POST /fs/write` | Daemon | 所有者専用。デバイス資格情報は 403 | **[文書]** (`linux/README.md`) |
| `GET /identity` | Daemon | 旧経路の名前取得 `result.name`。gadget ロールには未含有で 403/404 になりうる | ESP32 `main/mg_face.c` **[コード]** |
| `POST /link-control` | Daemon | BLE ガジェットの制御ストリーム (電話リレー) | **[文書]** |

スコープとして文書化されているのは `gadget.identity.read` のみ。
他のエンドポイントは「gadget role の権限を VM が検査する」以上の明記がない
**[文書]** (`protocols/mgcommands.h` Device session)。

## 3. `/api/gadget/identity` 詳細

ESP32 のアバター同期 (`CONFIG_MUSE_AVATAR_SYNC`、実験的・既定 OFF) が使う正式経路。
出典は `esp32/docs/avatar-sources.md`「Data and refresh behavior」と
`esp32/main/avatar_identity.c/.h`。

### 3.1 identity 取得

- Gadget サービスで `GET /api/gadget/identity`。credential の
  `gadget.identity.read` スコープが必要 **[文書]**。
- 応答スキーマ **[コード]** (`avatar_identity_parse`):

```json
{"ok": true,
 "result": {
   "updated_ms": 1234567890000,
   "avatar": {
     "image": {"light": "/api/gadget/identity/avatar?...",
               "dark":  "/api/gadget/identity/avatar?..."},
     "still_renditions": {"sizes": [512], "formats": ["webp"]},
     "video_variants": {
       "idle": {"light": "...", "dark": "..."},
       "waking": {"light": "...", "dark": "..."},
       "working": {"light": "...", "dark": "..."},
       "making_something": {"light": "...", "dark": "..."},
       "waiting_for_subagents": {"light": "...", "dark": "..."},
       "milestone_level_up": {"light": "...", "dark": "..."}
     }
   }
 }}
```

- `ok: true` と `result` オブジェクトは必須。未知フィールドは許容される。
- `result.updated_ms`: identity または任意のアバターファイルが変わると変化する
  リビジョン。名前変更でも変わる。省略されうる。
- `result.avatar.image`: 静止画 URL。`light` 優先、なければ `dark`。
  `avatar` や `image` が無い/null の場合は「生成中かもしれない」不在であり、
  Built-in アバター選択を意味しない。
- `result.avatar.still_renditions`: 静止画コピーの `sizes` と `formats`。
  `formats` に `webp` があれば、URL に `&size=N&format=webp` を付けて縮小コピーを
  要求できる。ESP32 はデコード上限 466px をカバーする最小サイズ (現行 512) を選ぶ。
  リストが無い旧 VM では URL をそのまま取得する。
- `result.avatar.video_variants`: 上記6キーの各クリップ light/dark URL。
  欠落/null 可。ESP32 のアニメーション用パーサは `idle` が取れることを必須とする。
  供給されるのは idle と work 系 MP4 で、電話アプリ内部の全挙動名が
  ここに揃うわけではない **[文書]** (同「Phone animation development preview」)。
- 名前フィールドは identity 側では未記載。名前は `/api/gadget/me` の
  `result.muse_name` で取る。
- ESP32 パーサの上限: body 8 KiB、URL 511 バイト、URL は
  `/api/gadget/identity/avatar?` で始まるもののみ受理。

### 3.2 アバターファイル取得

- identity が渡した URL をそのまま Gadget サービスで GET する。
  Range リクエストで少しずつ読む。ESP32 のチャンクは最大 4 KiB
  (ボードの応答上限も尊重)。全体締切 60 秒 **[文書][コード]**。
- ステータス処理 **[コード]** (`avatar_identity_piece_reply`):
  - 先頭ピース: `206` または `200` で受理。後続ピースは `206` のみ。
  - `304`: `If-None-Match` を送っていた場合のみ「変更なし」。
  - `202`: 先頭ピースのみ「コピー生成中」。`Retry-After` 秒 (無ければ5) を
    2〜60 秒にクランプして最大3回再試行し、それ以降は通常バックオフ。
- ETag: 表示中画像と同一 URL (size/format 込み) の強い ETag を持つ場合のみ
  先頭ピースに `If-None-Match` を付ける。304 なら画像保持＋新リビジョンのみ記録。
  後続ピースの ETag が先頭と違えば同期を失敗させる (`If-Range` は使わない)。
- ESP32 が受理する静止画は静的 WebP のみ、符号化 512 KiB 以下、各辺 2048px 以下。
  これは ESP32 のデコーダ都合であり、API 自体の制約ではない **[推論]**。
  iOS は WebP/JPEG/PNG をそのまま表示できるので、size 指定のコピーを
  画面解像度に合わせて選べばよい。

### 3.3 更新周期 (ESP32)

- 接続後、wake 時に前回チェックが古ければ、起床中は15分ごと。
  手動 Refresh は合体され、音声・スリープ・前景表示を優先して延期される。
  ポーリングのために画面を起こさない **[文書]**。
- ネットワーク失敗バックオフは1分から倍増、上限1時間、ジッタ付き。
- path と `updated_ms` が不変ならダウンロード自体を省略する。

## 4. チャット / ターンモデル

出典: `linux/src/musegadget/link_client.py` (`send_chat` / `send_voice` /
`send_image` / `subscribe_chat`) と `muse_turn.py`。

### 4.1 `POST /chat/stream`

body フィールド:

| フィールド | 内容 |
|---|---|
| `message` | テキスト本文。items がある場合、Muse は items だけを読むので、テキストは先頭の text item としても入れる |
| `device_id` | node_id。ターンの帰属と、後続のデバイスコマンドの戻り先になる |
| `session_id` | 任意。サイドチャット指定。未知の ID は新規作成。省略時はメインチャット。UUID 形式必須 (実測)。`chat_id` は API フィールドではなく無視される **[文書]** |
| `output_modality` | `"text"` / `"voice"`。voice だと返信が音声モダリティになり TTS 取得可能 |
| `device` | 任意のデバイス級ヒント。`"mcu-wearable"` で読み上げ向けの短い平文を要求。device_id やモダリティは変えない |
| `items` | 添付。`{"type":"text","text":...}`、`{"type":"file","mime_type":"audio/wav","filename":"voice_note.wav","data_base64":...}` (音声ノート、WAV 2 MiB 以下)、`{"type":"image","mime_type":"image/jpeg|png|gif|webp","data_base64":...}` (画像 2 MiB 以下、Vision 入力) |

- ヘッダ: `Content-Type: application/json`、`x-request-id`、`x-app-id: musegadget`。
- 応答は ack のみで、`result.message_id` (と `reply_to_message_id`、`session_id`、
  `is_thread`) を含む。返信本文は購読側に現れる。
- body が 64 KiB を超える場合はストリーム送信で 16 KiB ずつ送る **[コード]**。

### 4.2 `POST /chat/subscribe`

- body `{}` (メインチャット) か `{"session_id": ...}`。
  `Accept: application/x-ndjson`。存在しない session は 404
  (新規サイドチャットは先に送信して作成する必要がある)。
- イベントは `{"type":"event","event":"<名前>","payload":{...}}` の NDJSON。
  1イベント上限の目安は 256 KiB **[コード]** (`MAX_CHAT_EVENT_BYTES`)。
- Linux クライアントが処理するイベント種別 **[コード]** (`muse_turn.py`):
  - 状態: `agent.status` / `task.status`。payload に `activity_code`
    (working / responding / idle / online / thinking / researching / planning /
    listening / speaking / processing / generating / executing)、
    `activity_text`、`status` (終端は completed / failed / errored /
    cancelled / canceled)、`task_id`、親メッセージ ID。
  - メッセージ: `delta.message_start` / `delta.text_append` (payload.text) /
    `delta.message_done` / `message.assistant`。確定テキストは
    `display_text` → `transcript` → `content` の順で拾う。
    `display_text_ready: false` の `message.assistant` はまだ確定ではない。
  - その他 (提示物など) は `muse_turn.py` では無視される。実機観測では
    `delta.presentation` や `message.user` も流れる (自アプリの probe ログ)。
- イベントとリクエストの対応付けは、ack の user message ID と
  `reply_to_message_id` / `parent_message_id` の親子連鎖で行う。
  専用サイドチャットを所有する場合は、そのチャットの全イベントが現在のターンに属し、
  過去ターンの ID を退役させてリプレイを除外する (`ReplayScope`)。

### 4.3 ターン完了判定 (複数返信)

`MuseTurn.complete()` **[コード]**: ack 済みで、busy でなく、未応答の
フォローアップがなく (または 30 秒静寂)、全返信が done で、
かつ (タスク終端を受信済み、または 3 秒静寂) のとき完了。
`settled()` はタスク終端必須で、返信が空なら 1 秒、あれば 3 秒の猶予後に確定。
つまり「最初の確定返信で止める」のではなく、複数メッセージとタスク状態を
見て静寂で閉じるのが公式クライアントの作り。

## 5. 音声・通話

### 5.1 音声ノートと TTS

- 音声ノートは §4.1 の `send_voice` (WAV、2 MiB 以下、約55秒が上限の目安)。
- TTS: `GET /api/voice/tts-stream?message_id=<返信ID>`、`Accept: audio/mpeg`。
  音声モダリティの返信にしか使えない。404 なら旧経路 `/voice/tts-stream` を試す
  **[コード]** (`link_client.py: stream_tts`)。バッファ上限の目安 8 MiB。

### 5.2 ライブ音声通話 (`/voice/realtime`)

出典: `linux/src/musegadget/voice_call.py`。

- Noise セッション上の双方向 NDJSON ストリーム。WebRTC ではない。
  `POST /voice/realtime?call_id=<UUID>` を開き、イベントを1行 JSON で送受信する。
- 開始イベント `{"type":"hatch.voice.call.start","call_id":...,"device_id":...,
  "call_media_type":"audio","proactive_greeting_enabled":false}` (任意で `thread_id`)。
  デバイス級 (`mcu-wearable`) は付けない。付けると「自分宛てでない発話」として
  冒頭が捨てられるため **[コード]** コメント。
- 音声は PCM16LE モノラル 24 kHz を base64 で運ぶ。入力は
  `input_audio_buffer.append` / `commit`、出力は
  `continuous_audio_video.delta` (audio_delta) や
  `response.output_audio.delta` 等。半二重が既定で、割り込み (barge-in) 処理あり。
- ターン管理イベント `hatch.voice.turn_started` 等で発話と応答の対応を取る。
- 終了は `POST /voice/end-call` (body に call_id 等)。接続時の app_id は
  Noise アップグレードのクエリで固定する (§1.2)。
- 制御ストリームや `link.register` は不要で、通話専用セッションを別に張れる
  (`register_device=False`) **[文書]** (`linux/AGENTS.md`「Realtime voice」)。

### 5.3 映像通話 (`/voice/calls/*`)

出典: `linux/src/musegadget/video_call.py`、`rtc/` (join/media/opus/rtp/srtp/stun)。

- シグナリングは Noise 上、メディアは直接 SRTP。DTLS は無く、JOIN に SRTP 鍵が入る。
  接続性確認は ICE-lite (UDP、失敗時 TCP フォールバック)。
- 手順: `GET /voice/calls/media-endpoint` で終端 (host/port/vip_type) を取得 →
  `POST /voice/calls/join` に `{"payload_b64": <JOIN>, "call_id":...,
  "call_media_type":"video", "device_id":..., "proactive_greeting_enabled":false}`
  → 応答 `payload_b64` を解析してメディア接続。
- 音声は Opus 双方向、映像は Muse 側 H.264 の下り (約 1 Mbit/s)。
  ガジェットのカメラ映像を送る経路ではない **[コード]** 冒頭 docstring。
- 終了は同じく `POST /voice/end-call`。
- `protocols/VIDEO.md` の動画は別物で、スマホ→ガジェット画面への表示出力
  (H.264 constrained baseline / VP8、Wi-Fi TCP 7766 + mDNS、または BLE)。
  Vision 入力ではない **[文書]**。

### 5.4 ディクテーション

ESP32 は `POST /api/voice/dictation?sample_rate_hz=%d` (NDJSON、Daemon) を使う
**[コード]**。Linux クライアントには無い。詳細は未調査。

## 6. デバイスコマンド

出典: `protocols/DEVICE.md`、`linux/src/musegadget/link_client.py`、
`commands.py`、`executor.py`、`device_guide.py`、`esp32/main/app.c` ほか。

### 6.1 `link.register` / `commands_v2`

制御ストリーム上の JSON メッセージ。長さプレフィックス付き (§1.3)。

```json
{"type": "req", "id": "<UUID>", "method": "link.register",
 "params": {
   "node_id": "homelink-xxxxxx",
   "display_name": "...",
   "platform": "linux",
   "version": "...",
   "device_family": "gadget",
   "model_id": "muse-gadget-linux",
   "metadata": {"model_name": "Linux gadget"},
   "is_wakeup_supported": false,
   "commands_v2": { "<command>": {"description": "...",
                                  "required": {"<param>": {"type": "string",
                                                           "description": "..."}},
                                  "optional": {},
                                  "timeout_ms": 10000} }
 }}
```

- `device_family` は SDK 製デバイス全て `"gadget"`。`"link"` は Muse 自社製品のみ。
- `model_id` は `[a-z0-9-]{1,64}`、ハードウェアを指して安定であること。
  `muse-` / `esp-link` 始まりは予約。`metadata.model_name` は 1〜128 文字の
  printable ASCII (`"` と `\` を除く) **[文書]** (`protocols/DEVICE.md`)。
- コマンド名は小文字ドット区切り `<domain>.<verb>`、最大 48 バイト。
  パラメータ type は `string|integer|number|boolean|object|array`。
  description は最大 300 バイトで、Muse が読むため動作・範囲・戻り値を書く。
  `timeout_ms` 既定 10000 **[文書]** (`protocols/README.md` Skills)。
  (commands_v2 の正確なスキーマは文書に無く、skills の形状と実装からの確認。)
- `is_wakeup_supported: true` を載せると、セッションが閉じている間の invoke で
  VM がスマホ経由の wake を試みる (20 秒で戻らなければ `node_offline`)
  **[文書]** (`protocols/mgcommands.h` Device session)。
- 登録応答は同じ `id` で返り、`error` があるか `ok: false` なら登録拒否。
  登録成功後に `GET /api/gadget/me` で名前を読むのが Linux の作り。
- 制御ストリームの受信イベント: `link.invoke`、`link.unpaired` / `node.unpaired`
  (デバイス削除)。クラッシュ報告は登録後に一度だけ `link.error_report` を送る
  (§6.4)。

### 6.2 `link.invoke` / `link.result`

```json
// VM → device
{"method": "link.invoke", "id": "...", "command": "display.text",
 "params": {...}, "timeout_ms": 10000}
// device → VM
{"method": "link.result", "id": "<同じ id>", "ok": true, "payload": {...}}
{"method": "link.result", "id": "<同じ id>", "ok": false, "error": "..."}
```

- 同時実行は Linux で最大4件。制御メッセージ上限 256 KiB のため、
  コマンド出力はストリームあたり 96 KiB で切るのが Linux の作り **[文書]**。
- カスタムコマンドは自由に定義できる。Linux では `<name>.json` を置くだけで
  追加でき (exec + description + required/optional + timeout_ms)、
  予約プレフィックスは `system.` / `file.` / `device.` / `link.` **[コード]**
  (`commands.py`)。特権コマンドは無く、列挙したものは全て invoke 可能なので、
  安全なものだけを列挙すること **[文書]** (`protocols/README.md` Skills)。

### 6.3 組み込みコマンド群 (SDK 実装に見えるもの)

ボード・ビルド設定で有無が変わる。

| コマンド | 内容 | 出典 |
|---|---|---|
| `device.guide` | 使い方ガイド Markdown (最大 4096 バイト) と任意の構造化 `capabilities` を返す。実行時 discovery の唯一の入口 | `protocols/DEVICE.md` |
| `device.health` | バッテリー・稼働状態等 | ESP32 / Linux 共通 |
| `display.draw_url` | https 画像 (baseline JPEG / 生 RGB565) を取得して描画 | ESP32 |
| `display.draw_file` | VM 上ファイル (`/fs/raw/` 経由) を描画。BLE のみビルドではこちらだけ | ESP32 |
| `display.show_image` | VM 上 JPEG を `duration_ms` (1000〜60000) 表示 | ESP32 |
| `display.show_animation` | 画像を消してステータス表示に戻す | ESP32 |
| `display.draw_gray4_url` / `draw_gray16_url` | e-paper 向けグレースケール描画 | ESP32 |
| `face.set` | watch-face 用アバター JPEG の用意完了通知。ガジェットが自接続で読む | ESP32 |
| `sensors.read` | オンボード空気センサー (CO2/tVOC/温湿度/気圧等) | ESP32 |
| `ble.state/power/advertise/scan/connect/disconnect/discover/read/write/subscribe` | ガジェットの BLE セントラル機能を Link 越しに操作 | ESP32 |
| `device.discover` | LAN 走査 (ARP/mDNS/SSDP 等)。トンネル有効ビルドのみ | ESP32 |
| `net.forward` | LAN ポートを VM 側へ TTL 付き転送 (tcp/udp) | ESP32 |
| `device.list_vms` / `set_vm` / `reset_vm` / `unpair` | VM 切替・ペアリング解除 | ESP32 |
| `camera.capture` | 静止 JPEG 1枚 (base64 返却は明示 invoke 時のみ) | ESP32 |
| `voice.configure` | スピーカ音量 0〜100 | ESP32 |
| `wakeword.disable` | wake word 待受の即時停止 | ESP32 |
| `system.run` | シェルコマンド実行 (Linux。出力上限あり、timeout 最大 600 秒) | Linux `executor.py` |
| `file.read` / `file.write` | デバイス側ファイルの 64 KiB 単位読み書き (base64、sha256 検証付き原子 publish) | Linux `executor.py`, `fileops.py` |
| `app.*` / `files.*` | WASM Apps とガジェット内ファイル管理 | ESP32 `muse_apps` |
| `bug.report`, `wg1200.notify` | バグ報告 / 天気ステーション通知 | ESP32 |

`display.text` は ESP32 ツリーに存在しない (自アプリと CYD 自作分の語彙)。
`device.ota` は公開 SDK ビルドでは広告されない製品拡張 **[文書]**。

### 6.4 `link.error_report`

クラッシュした次の登録後に一度だけ送る。`id` なし・応答なし・512 バイト未満。
例外の型と発生箇所のみで、メッセージ・パス・ログ・識別子は含めない
**[文書]** (`protocols/ERROR_REPORT.md`)。

## 7. ファイル転送

### 7.1 VM ファイル (`/fs/raw`, `/fs/upload`) — Daemon サービス

出典: `linux/README.md`「History and user-VM files」、`esp32/main/image_fetch.c`。

- `GET /fs/raw/<path>`: VM ファイルルート相対パスの生バイト列。
  パスはスラッシュ以外をパーセントエンコードする。
  `Range: bytes=0-65535` のように部分読みでき、応答は `206` (その範囲) か
  `200` (全体)。ESP32 実装では、offset>0 での 200 は失敗、
  `416` は EOF (空ファイル、または最終 Range がちょうど満杯) として扱う。
  チャンクは応答バッファ上限に合わせ、ESP32 では描画しながら次を要求する。
- `POST /fs/upload`: multipart/form-data。テキストフィールド `path` (必須)、
  `overwrite` (`true`/`1` で置換)、`create_parent` (`false`/`0` でなければ
  親フォルダ作成)、`file` パートにバイト列。全体書き込みのみで append は無い。
- 一覧・stat・削除 API は無い。`POST /fs/read` / `POST /fs/write` は所有者専用で
  デバイス資格情報は 403。
- これらは「サーバ側で有効化されている場合」の device-token 操作と明記されている。
  バッファ応答上限 1 MiB のため、Range は控えめに使うこと **[文書]**。
- `display.draw_file` の実体はこの経路で、提示イベントの `sandbox://workspace/...`
  パスは `/fs/raw/workspace/...` に対応する **[推論]** (パス対応は実測未確認)。

### 7.2 デバイス側ファイル (コマンド経由)

Linux の `file.read` / `file.write` は Muse→デバイス方向の読み書きで、
64 KiB チャンク、base64、offset 指定、最終チャンクで sha256 検証して
原子的に publish する **[コード]** (`fileops.py`)。VM ファイルとは別物。

## 8. この API で作れるもの / 現行 iOS アプリとの差分

### 8.1 能力一覧

1. **会話**: テキスト/音声ノート (WAV 2MiB)/画像 (Vision、2MiB) 送信、
   サイドチャット、複数返信のターン完了判定、状態イベント表示。
2. **音声出力**: 音声モダリティ返信 + TTS MP3 取得。
3. **ライブ通話**: Noise 上 NDJSON の音声通話 (PCM 24kHz、割り込み可)。
   映像通話は SRTP + Opus + H.264 下りのみ (カメラ上りは無い)。
4. **アバター/identity**: `/api/gadget/identity` で静止画 (size/format 指定コピー) と
   6種の動画バリアントを、公開リンク・許可なしに取得。`updated_ms`/ETag で差分同期。
5. **名前取得**: `/api/gadget/me` で Muse の名前。
6. **能動表示・デバイス操作**: `commands_v2` 宣言 + `link.invoke` で、
   Muse から画面表示・センサー・BLE・カメラ・音量等を操作。カスタムコマンド自由。
7. **VM ファイル**: `/fs/raw` 読み取り、`/fs/upload` 書き込み (有効化サーバのみ)。
   チャット履歴取得 `/chat/history` も同条件。
8. **ホームネットワーク**: `/api/gadget/tunnel` + `device.discover` / `net.forward`
   で LAN 機器への到達 (ESP32 実装)。
9. **運用**: トークン回転、再接続バックオフ、`link.unpaired` 検知、
   `link.error_report`、wake 対応宣言。

作れない/無いもの: ガジェットカメラの映像を Vision へ流す経路 (VIDEO.md は
表示出力)、ファイル一覧・削除、他クライアント向けサービス (Sentinel/Vault/Authd)
への到達、アプリが前面に無い間の接続維持 (iOS 制約)。

### 8.2 現行 iOS アプリとの差分と機会

実装済み: BLE ペアリング、fetch_vms、Noise、control + register、
display.text/draw_url/show_animation、chat 送受信、音声ノート、画像送信、
TTS、死活監視・自動再接続。

未実装・改善余地:

- **identity 方式アバター同期** (下記 §8.3)。現行のチャット経由同期は
  presentation が `sandbox://` パスのみで壊れている。
- **トークン回転**: `/device_token/refresh` 未実装。7日署名より先に
  トークン期限が来ると再ペアリングになる。
- **ターン完了判定**: 現行は最初の確定返信で止める作りで、追加メッセージが
  届かない問題が実機で確認されている。`muse_turn.py` 方式
  (複数返信保持 + タスク終端/静寂判定) への移行が本筋。
- **`display.draw_file`**: `/fs/raw/` 経由で VM 画像を直接表示。
  identity 同期の副産物として安く追加できる。
- **`device.health`**: バッテリー残量・状態を返す標準コマンド。
- **`/chat/history`、`/fs/upload`**: 履歴表示や、録音・写真の VM 保存に使える
  (サーバ有効化が前提)。
- **ライブ音声通話** (`/voice/realtime`): NDJSON + PCM base64 なので
  iOS でも実装可能。ただし前面維持と音声セッション設計が要る。
- **`link.error_report`**: クラッシュ後の次回登録で一度だけ送る。

### 8.3 identity 方式アバター同期の実装メモ (Swift)

1. **経路**: 既存 Noise セッションで service=Gadget (6) の
   `GET /api/gadget/identity`。ヘッダは通常リクエストと同様
   `x-request-id` / `x-app-id: musegadget` を付ける **[推論]** (Linux の
   `/api/gadget/me` と同じ形)。現行 `NoiseTransport` はサービス指定付き
   リクエストに対応済みなので、追加はパースと取得処理のみ。
2. **パース**: `ok` と `result` を確認し、`result.updated_ms`、
   `result.avatar.image.light` (無ければ dark)、
   `result.avatar.still_renditions`、`result.avatar.video_variants` の
   idle/waking/working/making_something を拾う。未知フィールドは無視。
   URL は `/api/gadget/identity/avatar?` で始まるものだけ受理する。
3. **静止画**: renditions に webp があれば `&size=512&format=webp` 程度を付ける
   (SE2 画面は 750x1334 なので 512〜1024 が妥当)。無ければ URL そのまま。
4. **ファイル取得**: Gadget サービスで Range 取得。iOS は応答バッファに
   余裕があるので 64 KiB〜256 KiB チャンクでよい **[推論]**。
   先頭ピースは 200/206、後続は 206 のみ受理。202 は `Retry-After`
   (2〜60 秒にクランプ) を待って最大3回。
5. **キャッシュ**: `updated_ms` と各 URL・ETag を保存し、不変なら取得を省略。
   変更時は先頭ピースに `If-None-Match` を付け、304 なら保持。
   ピース間の ETag 不一致は失敗として次回に回す。
6. **更新契機**: 接続直後と、前面滞在中は15分ごと程度。手動同期ボタンは
   即時チェックに変える。チャット経由の同期リクエストは廃止できる。
7. **スコープ欠落時のフォールバック**: `gadget.identity.read` が無い資格情報では
   403 が返るはず **[推論]**。その場合は現行の一時リンク方式
   (許可カード付きアップロード) を保険として残し、ログに理由を残す。
   まず実機で identity を叩いてスコープ有無を確認するのが先決。
