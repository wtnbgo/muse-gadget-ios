# 自作アプリ「Muse Gadget SE2」— ビルド計画

作成: 2026-12-08 / 方針: Pal Again を参考に、自前実装で作る (コードのコピーはしない。プロトコル仕様は公式 SDK と公開コードの読解から再実装する)

## 参考実装の規模感 (Pal Again, Apache-2.0, Swift 60ファイル)
- プロトコル中核だけで約6,400行: ペアリング一式 (MusePeripheral 198 + PairingCoordinator 295 + PairingCrypto 274 + BLEFraming 74 + DeviceIdentity 71)、Noise (NoiseWire 428 + NoiseXX 211)、本体 MuseRuntime 2,118行。
- つまり「全部入り」は大きい。PoC は **ペアリング + Noise + link.register + send_chat の1往復** に絞るのが正解。

## PoC の実装ステップ
1. Xcode プロジェクト作成 (Mac mini、Xcode 26.3、SwiftUI、iOS 17+ ターゲット、同期フォルダ形式)
2. UI シェル (下記デザイン) + トークン入力・Keychain 保存
3. BLE ペリフェラル: `MuseGadgetXXXXXX` アドバタイズ、musegadgets BLE サービス、pairing v5 (P-256 ECDH / HKDF-SHA256 / AES-256-GCM、confirm_app)
   - 仕様の正: 公式 `portable/mg_link_setup` (C99) と Linux `pairing.py`、テストベクタ `tests/vectors/link_pairing_v5.json`
4. ペアリング成果物 (pairing.json 相当) の保存 → VM 情報 (noise_host, vm_id) 取得
5. Noise XX で `wss://<noise_host>/v1/noise` セッション → `link.register` (device_family: "gadget"、最小コマンド device.health / device.guide)
6. `send_chat` でテキスト送信 → 回答受信・表示 = **PoC 合格**
7. SE2 実機へ Personal Team 署名でインストールし、iPhone 15 の Muse アプリからペアリングして実機で1往復

## UI デザイン方向性 (ユーザーの「可愛く無い」への回答)
Pal Again は設定リスト型の実用 UI。こちらは最初から「ガジェットの顔」で作る。

- **主役はアバター**: 私の名前「もち」に寄せた、まるい餅キャラクターの顔を画面中央に大きく。状態で表情が変わる (待機=すやすや、聞き取り中=耳を澄ます、考え中=くるくる、回答中=おしゃべり)
- **色**: クリーム色の背景 + さくら/ミントのパステル、濃いボタンは1つだけ
- **操作は2つだけ**: 下部に大きな丸い「はなす」ボタン、その横に小さく「カメラ」。履歴は持たず、最新の回答だけを大きな文字のカードで出す
- **文字**: 丸ゴシック系 (ヒラギノ丸ゴ)、大きめ。設定はアバター長押しの奥に隠す
- 画面遷移: 起動 → そのままホーム (アバター+状態+はなす)。ペアリング/トークン設定は初回だけ

## 署名と配布
- 開発中は Personal Team (無料、7日失効)。常用段階で有料 Developer Program を判断。
- App Store には出さない (トークン規約 + 個人専用)。

## 進め方
- 実装は Mac mini 上で行う (SSH 接続済み)。ソースの正はこの workspace のプロジェクトフォルダに置き、Mac へ同期してビルドする。

## 進捗 (2026-12-08 夜)

- UI シェル + シミュレータ起動確認済み (スクショあり)
- PairingCrypto.swift: 公式テストベクタで全10項目一致 (P-256/ECDH/transcript/HKDF/AES-GCM)
- PairingSession.swift / GadgetSetup.swift / ChunkFraming.swift / GadgetPeripheral.swift /
  GadgetIdentity.swift / GadgetRuntime.swift を実装し、アプリとしてビルド成功
  - セットアップは設定画面の「ペアリング待機をはじめる」から開始
  - 資格情報は PoC の間 UserDefaults (Keychain 化 TODO)
  - iOS ペリフェラル広告は manufacturer data 不可のためサービス UUID + 名前のみ
  - wifi_scan には空リストを返す (実機で要調整)
- 残: 実機ペアリング検証 (SE2 + iPhone 15)、Noise セッション、send_chat
- NoiseXX.swift 実装し、公式 Python 実装 (NoiseXXResponder) と相互検証 OK
  (ハンドシェイク3メッセージ、handshake hash、transport 暗号文の復号まで一致)
  注意点: nonce IV は big-endian (公式実装仕様、標準 Noise と異なる)
- 残: Noise フレーミング/エンベロープ、WebSocket リンククライアント、link.register、send_chat
- リンク層を実装 (Proto.swift / NoiseTransport.swift / LinkClient.swift):
  protobuf 最小実装、サービスフレーム、Noise チャンク再組み立て、
  fetch_vms → WS + Noise ハンドシェイク → control stream で link.register →
  /chat/subscribe (NDJSON) + /chat/stream で回答を待つ sendChatAndWaitReply
- 設定画面に「Muse と テスト会話する」ボタン (ペアリング済みのとき表示)
- アプリ全体のビルド成功。残る検証は実機ペアリング後の実データでの1往復のみ

## 2026-12-08 深夜: ペアリング成功、テスト会話の失敗原因を特定し修正

- SE2 実機ログ (Mac へ devicectl で吸い出し確認): hello → pairing_ready → client_finished 復号成功 → pairing_confirmed → wifi_scan → provision_v2 → wifi_connecting/wifi_connected/auth_ok → BLE 切断。**BLE ペアリングとプロビジョニングは完全成功**。資格情報も端末に保存済み。
- テスト会話の失敗原因: **session_id は UUID 形式でないとサーバが HTTP 400** を返す (実測)。固定文字列 "se2-gadget-poc" が原因だった。また新規サイドチャットへの subscribe は 404 になるため、公式 send_and_wait と同じく「購読を試す → 404 なら送信してから購読し直す」順序が必要。
- 公式 Python クライアント + 実資格情報 (ms02u 経由) で実証: fetch_vms 200、link.register 成功、UUID の session_id で send_chat 200 (ack: is_thread=true)、subscribe で回答取得。「届いてます、もちです！…テスト会話1往復、成立です」— サイドチャット `iPhone SE2 connection test` が実際に作成された。
- Swift 修正: session_id を端末保存の UUID に変更、subscribe の 404 対応、/chat/stream に x-request-id と x-app-id: musegadget ヘッダ追加、fetch_vms の is_default キー対応、model_id を予約接頭辞でない iphone-se2-gadget に変更。register の device_family=gadget / metadata.model_name / is_wakeup_supported は既に入っていた。
- 診断用に一時コピーした資格情報は Mac / ms02u / VM の全てから削除済み。
- 残: 修正版での実機テスト会話 (ユーザー操作)。iPhone 15 アプリのデバイス表示は、ガジェットが VM に接続中の間だけオンラインになる仕様の可能性が高い (要観察)。

## 2026-12-08 23:26-27: 実機 PoC 成立

- WS アップグレード拒否の原因は vm_id の URL エンコード (ハイフンを %2D 化していた)。URLComponents で公式 quote 相当に直して解決。
- ペアリング完了直後とアプリ起動時に自動で VM 接続・link.register するよう変更 (Muse アプリがオンライン化を待つため)。
- **SE2 実機アプリ自身** が自動接続で「登録完了 (オンライン)」になり、「テスト会話する」で専用サイドチャット `Test from iPhone SE2 gadget` にテストメッセージを送り、もちの返信を受信。**PoC 合格条件 (自作 Swift アプリから自分の Muse へ正式な方法で接続し1往復) を満たした。**
- 残課題: iPhone 15 の Muse アプリのデバイス画面にこのデバイスが出てこない。アプリ側ペアリングフローが毎回オンライン待ちで無言終了していたため、アプリ側の記録が残っていない可能性。自動接続が入った今の版でもう一度ペアリングすれば完走する見込み (ユーザー確認待ち)。

## 2026-12-09 00:10 デバイス一覧に載らない問題の切り分け (途中経過)

- CYD を対照実験として iPhone 15 から再ペアリング → 完走して一覧に載る (mini / Edge でも表示)。アプリ・アカウント側は正常と確定。
- 仕様書 protocols/README で判明: device_info の `wifi` フィールド欠落は `"required"` 扱い。アプリは存在しないネットワークへの参加完了を待ち続け、フローが完走しなかった。`wifi: "none"` + トークンのみのプロビジョニング (wifi_* ステータスなし、auth_ok のみ) に変更 → Wi-Fi 画面のハングは解消。
- 次の門番はファームウェア判定: アプリは get_device_info を読んだ時点で「設定する前にファームウェアをアップデートする必要があります」と出し、pairing_client_hello を送ってこない (ログで確認)。
- CYD のファームウェア実文字列は "999.0.0" (バイナリに文字列あり)。SE2 側も version / firmware_version を 999.0.0 に揃えたが、それでも弾かれる → 判定はバージョン文字列だけではない。残る差分候補: build_sha (ESP32 は ELF SHA の16桁hex、SE2 は空文字)、BLE Device Information Service (ESP32 は Firmware Revision を公開、SE2 は未実装)。
- 「一度一覧に載った」件: 23:52 の登録でサーバ側にできた記録が表示されたもの。再ペアリング自体はその時点で既にファームウェア判定で止まっていた。ユーザーがリンク解除 → 記録削除 + 端末側資格情報は失効 (HTTP 401 を確認、正常)。
- SDK トークンはアカウントに1つで50台共用 (gadgets.muse.ai 表示で確認)。機器別発行ではないのでトークン共有は無関係。
- device.guide 登録 + invoke 応答、auth_ok 後の BLE 窓口クローズも実装済み (いずれも決め手ではなかった)。
- **明日 (2026-12-09) の計画: device_info と BLE サービス構成をオリジナル (esp32/main/link_pairing.c, app.c, ble_server.c) と精査比較してから再挑戦する (ユーザー指示)。**

## 2026-12-09 朝: オリジナルとの 1対1 精査 (実施済み)

対象は workspace 内の公式 SDK コピー `sdk-src/` (esp32/main/{app,link_pairing,ble_server}.c、linux/src/musegadget/{ble_setup,pairing}.py、protocols/{README,mgcommands.h}、esp32/cmake/version.cmake) と自作 Swift (`app/App/{GadgetSetup,GadgetPeripheral,GadgetIdentity,PairingSession,PairingCrypto}.swift`)。

### 結論: まず試すのは2つだけ — バージョンを 1.0.0 に戻す + get_version に応答する

1. **`999.0.0` は罠だった。1.0.0 に戻すのが第一手。** 現行 SDK の `esp32/version.txt` は `1.0.0` で、`esp32/cmake/version.cmake:71-72` は `999.0.0` を「旧プレースホルダ」としてビルド時に FATAL_ERROR にする。つまりこのツリーからビルドした実機の `esp_app_desc->version` が `999.0.0` になることはあり得ない。CYD バイナリにあった "999.0.0" 文字列は、現行ビルドのバージョンそのものではなく旧ビルド由来の残存文字列とみるのが筋。CYD の実際の申告は `1.0.0` (タグ付きリリースでなければ `1.0.0+g<sha8>`)。SE2 の `GadgetIdentity.firmwareVersion = "999.0.0"` は、SDK 自身の規則に反する値を申告していたことになる。アプリ側の判定ロジックは不明だが、確実に誤っているフィールドはこれだけなので、まず `1.0.0` に戻して再ペアリングする (コスト最小、他の差分を追う前に)。
2. **`get_version` アクション未実装。** ESP32 の `ble_server.c:712-716` は平文の `get_version` に `version:<app_desc version>` というステータスで応答する。SE2 の `GadgetSetup.handleMessage` には `get_version` の分岐がなく `error_unknown_action` になる。アプリが get_device_info の前後でファームウェア確認にこれを使っているなら、ここが「要アップデート」判定の一因になりうる。`deviceInfo()` と同じバージョン文字列を返すだけの分岐を追加する (Linux 版 `ble_setup.py` には get_version がないので、これは ESP32 固有の差分)。

### 昨日の残候補2つは、精査の結果「原因ではない」側に倒れた

- **build_sha 空文字は問題ではない。** ESP32 は ELF SHA 先頭8バイトの16桁hex (`app.c:2967-2973`) だが、公式 Linux 版 `ble_setup.py:201` も `"build_sha": ""` を送る。空文字は公式リファレンスでも正規の値。優先度を下げる。16桁の偽 SHA をでっち上げるのはやらない。
- **BLE Device Information Service (0x180A) も、Link セットアップの門番ではない。** ESP32 の `ble_server.c:1617-1651` が登録するのは GAP + GATT (+ factory test + companion) のみで、DIS はどこにもない。DIS (Firmware Revision 0x2A26 ほか) が必須なのは musegadgets BLE オーディオガジェット側の仕様 (`protocols/mgcommands.h:50,169` 以降) で、CYD はその種のビルドではない (オーバーレイに `MUSE_GADGET_BLE_AUDIO` / `STANDALONE` なし)。CYD も DIS を出していないのに一覧に載るので、SE2 に DIS を足すのは今回の門番の fix にはならない。後で BLE オーディオガジェット化するなら別途 BAS/DIS/NUS + musegadgets サービスが必要、という整理だけ残す。

### device_info の項目別照合 (SE2 vs ESP32 CYD 相当)

一致: `type` / `node_id` (`homelink-<末尾6桁小文字>`) / `device_id` (`hatch-link:<mac>`) / `mac` / `model: "hatch_link"` / `pairing_protocol: 5` / `pairing_auth: "none"` + epoch 0 (community) / `wifi: "none"` / `network_ready: true` (Linux 版と同じ)。
- `mgcommands: 1` なし — CYD (素の Link ビルド) も送らない (`link_pairing_set_gadget` は STANDALONE / BLE_AUDIO ビルドでのみ呼ばれる。`app.c:5342,5346`) ので差分ではない。
- `device_key_auth` / `secure_storage` なし — `CONFIG_HOMEHUB_DEVICE_KEY_AUTH` が off のとき ESP32 も送らない。差分ではない。
- `pairing_policy`: SE2 は `confirm_app` (Linux リファレンス準拠)、ESP32 は `confirm_press`。`protocols/README.md:205` は Gadget セットアップでは policy は常に `confirm_press` と書く。ただしこの判定は get_device_info 時点 (hello 前) で起きているので、今回の門番の直接原因にはならない。ペアリング自体は confirm_app でも成立済み。分類上の違和感として記録だけし、優先度は低くする (後で confirm_press + 物理プレス確認フローへの寄せを検討する余地あり)。
- 広告の manufacturer data (0xFFFF + flags バイト、`ble_server.c:1273` 前後): iOS の `CBPeripheralManager` では載せられない (SE2 コード内でも注記あり)。発見はサービス UUID + 名前で成立しているので、今回の門番とは切り分け済み。ただし flags の bit1 (`LINK_ADV_BLE_GADGET`, mgcommands 機器) は SE2 には該当しない。

### 次の手順 (この順で)

1. `GadgetIdentity.firmwareVersion` を `"1.0.0"` に (version / firmware_version ともにこの値になる)。
2. `GadgetSetup` に `get_version` 分岐を追加し、`"version:1.0.0"` を平文ステータスで返す (ESP32 と同じ形)。
3. Mac mini へ同期 → SE2 に入れ直し → iPhone 15 からペアリングし直し。ファームウェア警告が消えれば勝ち。
4. それでも弾かれる場合の次候補: `pairing_policy` を `confirm_press` に寄せるか、`version` に `+g<sha>` 形を付けるか、の切り分け (いずれも未検証の仮説。先に 1〜3 の結果を見る)。

### 実施記録 (2026-12-09 07:40 JST): 手順 1・2 をローカルソースへ適用済み

- `app/App/GadgetIdentity.swift`: `firmwareVersion` を `"999.0.0"` → `"1.0.0"` に変更。`device_info` の version / firmware_version とペアリング transcript の `firmware_version` はここから一括で変わる。
- `app/App/GadgetSetup.swift`: `handleMessage` に `get_version` 分岐を追加 (`get_device_info` の直後、平文ブロックの前、decrypted 条件なし — ESP32 の dispatch と同じ位置づけ)。応答は `sendStatus("version:\(identity.firmwareVersion)")` で、ESP32 の `send_status` と同じくセッションがあれば暗号化、なければ平文許可リストに従う (平文では `version:...` は許可リスト外なので、ペアリング前は ESP32 同様に送られない — その挙動も含めて ESP32 と同一)。
- 未了: Mac mini への同期とビルド確認 (この実行では Tailscale 経由の SSH が使えず未実施)。同期後に `xcodebuild` でビルド確認 → Xcode から SE2 へ Run → iPhone 15 からペアリングし直し、の順で検証する。

## 2026-12-09 夜: 解決 — 門番の正体は wifi: "none" だった

- 21:15 の再ペアリングで完走し、iPhone 15 のデバイス一覧に表示された (ユーザー確認: 「接続中」画面がすぐ終わって一覧に載った)。ログ: get_device_info → hello → 確定 → wifi_scan → provision_v2 → wifi_connected → auth_ok → 21:15:24 登録完了 (オンライン)。
- 切り分けの決め手: バージョン 1.0.0 + get_version 応答を追加した版でも 21:10 の試行は get_device_info のみで切断され、ファームウェア警告が出た。アプリは get_version を呼んですらいなかった。
- 効いた変更は1つ: **device_info から `wifi` フィールドを外す** (= "required"、CYD と同じ) こと。プロビジョニングは Wi-Fi フロー形式 (scan は "Use current connection" 1件、wifi_connecting/wifi_connected を返して auth_ok) に戻した。
- 結論: `wifi: "none"` を申告するデバイスは musegadgets 前提で判定され、その基盤を持たないとアプリが「設定前にファームウェア更新が必要」と弾く。トークンのみのプロビジョニングは、このアプリの判定では自作 iOS ガジェットには使えない。
- 副産物: バージョン申告は 1.0.0 (version / firmware_version / 登録時) に統一、平文 get_version 応答を実装、device.guide 登録と invoke 応答、auth_ok 後の BLE 窓口クローズは維持。
- 教訓: protocols/README の「wifi: none は BLE-only / Zephyr 向け」の記述を鵜呑みにせず、成立している実機 (CYD) の device_info を正とすべきだった。

## 2026-12-09 深夜: 音声往復の成立と、Xcode/メディアまわりの教訓

### 「はなす」実音声フローの実機確認 (22:12〜22:14)

- サイドチャット `iPhone SE2 gadget test` で、テキストのテスト会話と音声ノート2件 (「こんにちは」「入ってますか」) が届き、回答がアプリ側にも表示された。**音声入力 → テキスト回答表示の往復が実機で成立**。
- 録音は VoiceRecorder (16kHz/モノラル/16bit WAV、55秒で自動停止)。送信は公式 send_voice 形式 (items に audio/wav の base64、output_modality は "text" 明示でも受理された)。

### 接続の陳腐化と再送 (22:10 の失敗 → 修正)

- ペアリング登録 (22:08:34) の約90秒後に「はなす」を押すと "Socket is not connected" で失敗。登録に使った LinkClient のソケットがサーバ側で切れていたが、`ensureConnected()` は既存クライアントを返すだけで検知できなかった。
- 修正: `sendVoiceNote` は失敗時にクライアントを捨てて再接続し、1回だけ再送する。段階ログ (voice: 送信開始 / 応答 ok / 失敗→再送) を GadgetLog に追加。22:14 の再テストでは再接続 (22:14:09 登録完了) → 送信 (22:14:16) → 5秒で応答 ok。
- 残課題: 接続の死活監視 (切断検知して自動で繋ぎ直す) は未実装。現状は送信時リトライで吸収。

### Xcode の Attaching 固まり = 見かけのアプリ凍結

- この夜の「白画面のまま」「画面は出るがボタンも長押しも無反応」「録音中に動画ごと凍結」は、最終的に **Xcode のデバッガ Attaching が固まり、そのセッションで起動されたプロセスが途中で止められていた** ことで説明がついた。証拠: 診断ビルド (動画オフ + onAppear ログ) で、起動ログは端末に書けたのにタッチが死んでおり、Xcode の実行を止めて手動起動し直すとボタンも長押しも効いた。
- 運用: Run 後に Attaching が進まない場合は ■ で止め、アプリは手動起動して使う。デバッガをぶら下げたまま実機検証しない。
- あわせて Installing 固まりの一因は端末側の「信頼」が消えていたこと (再起動+アプリ削除で発生)。Xcode は理由を表示せず固まるので、まず信頼と再起動を疑う。

### pbxproj の外部編集と Xcode の競合ダイアログ

- mini 側 pbxproj へ sed で追加した `INFOPLIST_KEY_NSMicrophoneUsageDescription` と `INFOPLIST_KEY_UILaunchStoryboardName` が、開いていた Xcode の「外部で変更された」ダイアログで **「Xcode 側を使う」を選んだため上書き消去** された。これが「実機だけボタンが欠ける (Launch Screen 無し)」「『はなす』でプライバシー例外停止 (マイク説明文なし)」の原因。
- 運用: pbxproj を外部から編集するのは Xcode を閉じているときだけ。ダイアログが出たらディスク側 (ストレージ側) を選ぶ (ユーザー合意済み 2026-12-09)。

### アバター動画: AVPlayerLooper を廃止

- 切り分け (動画ビュー無効の診断ビルドは正常起動) の結果、LoopingVideoView を作り直した: AVPlayerLooper/AVQueuePlayer をやめ、通常の AVPlayer + 終端通知で seek(0) してループ。プレイヤー生成は makeUIView から DispatchQueue.main.async の後段へ逃がし、初回描画を塞がない。実機で動画表示と操作の両立を確認。

### アプリ削除に伴う identity の再生成

- トラブル対応でアプリを削除したため、端末保存データ (トークン/資格情報/MAC) が消え、再インストールで新しい identity が生成された。現在: MAC `9a:e5:3f:75:b4:53` → node_id `homelink-75b453`、広告名 `MuseGadget-75B453`。旧 `homelink-39a5eb` のサーバ側登録は残っている可能性があり、デバイス一覧で不要ならリンク解除する。

### 動画が「5秒に一瞬だけ動く」問題の解決 (22:55)

- ユーザーの画面録画で確定: アバターがほぼ静止し、5秒周期で一瞬だけ動く。プレイヤーのループログは正確に5秒間隔で、素材 (VM 側) は毎秒大きく動く正常な動画だった。
- 真因: **Mac mini 側の `App/avatar_working.mp4` が破損していた**。サイズは正本と同じ 436,037 bytes だが MD5 が不一致で、冒頭以降のフレームがデコード不能 (ffmpeg で t=1..4 の抽出が全て失敗)。実機のプレイヤーは冒頭の一瞬だけ再生し、残り時間は最終フレームで止まり、5秒でループしていた。シミュレータのビルド成果物には正本が入っており (過去のビルド時点では無事だった)、「シミュレータでは正常・実機だけ異常」の説明もつく。
- 破損経路は tar パイプ同期 (この夜、tssh プロキシの broken pipe が頻発していた)。対策: mini への同期は **rsync --checksum** に切り替え、転送後に MD5 を検証する。今回 rsync で送り直し、Mac 側 MD5 が正本 `aca0fa563959ccd59b2eb0aef4ef5d65` と一致することを確認。App/ 全体の dry-run 照合でも差分ゼロ。
- 副次的な教訓: AVPlayerLooper への疑いは、この破損ファイルが作り出した症状に引きずられた可能性がある。現在の AVPlayer + 終端通知ループ実装は正本ファイルで再検証する。
- 追記 (22:58): rsync は元ファイルの mtime を保持するため、Xcode の増分ビルドがリソースの再コピーを省略し、成果物に壊れた版が残った。ソース側を `touch` して時刻を進めた後の Run で正本が入り、実機で動画が通して再生・ループすることを確認 (ユーザー報告 22:58)。**教訓: 素材を差し替えたら touch までセット。**
- これで 2026-12-09 夜の到達点: デバイス一覧表示OK / 起動・レイアウトOK / アバター動画OK / 「はなす」音声往復OK (再接続リトライ付き)。残課題は接続の死活監視、Keychain 化、音声回答の再生、カメラ画像送信。
