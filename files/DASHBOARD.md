# ガジェット状態ダッシュボードの作り方

Muse 側からガジェットの状態を確認できるようにするための資料です。
デバイス側に `device.health` コマンドを用意し、Muse 側でそれを
集めて画面 (Space) に並べる、という2部構成です。
各自の環境で同じ形を準備できます。

## 1. デバイス側: device.health コマンド

### 宣言 (link.register の commands_v2)

```json
"device.health": {
  "description": "Report this gadget's connection health: link state, session subscription, token age, avatar revision, last proactive message time. No secrets are included.",
  "required": {},
  "optional": {}
}
```

### 応答 (link.invoke への link.result)

`ok: true` で、`payload` に状態を入れます。秘密情報
(トークン値、資格情報) は絶対に含めないでください。

```json
{
  "method": "link.result",
  "id": "<invoke の id>",
  "ok": true,
  "payload": {
    "node_id": "homelink-xxxxxx",
    "provisioned": true,
    "connected": true,
    "watching": true,
    "voice_reply_enabled": true,
    "session_id_prefix": "0123abcd",
    "connected_at": 1797757000,
    "last_proactive_at": 1797757500,
    "access_token_saved_at": 1797750000,
    "noise_host": "hatch.metaaivm.com",
    "avatar_updated_ms": 1797681228595,
    "battery_level": 82
  }
}
```

フィールドの意味:

| フィールド | 意味 |
|---|---|
| node_id | デバイスの node_id |
| provisioned | ペアリング資格情報を持っているか |
| connected | Muse へのリンクが生きているか |
| watching | 待機中購読 (能動受信) が張れているか |
| voice_reply_enabled | 読み上げ ON/OFF |
| session_id_prefix | 専用セッション ID の先頭8文字 (全体は出さない) |
| connected_at | 接続した時刻 (epoch 秒) |
| last_proactive_at | 能動メッセージ最終受信 (epoch 秒、無ければ省略) |
| access_token_saved_at | アクセストークン保存時刻 (epoch 秒。期限の目安は約24時間後) |
| noise_host | 接続先ホスト |
| avatar_updated_ms | 同期済みアバターの版 (identity の updated_ms) |
| battery_level | バッテリー残量 % (取れなければ -1 か省略) |

無い項目は省略して構いません。時刻は epoch 秒で統一すると、
ダッシュボード側で「◯分前」のような表示に変換できます。

## 2. Muse 側: 集めて画面にする

利用者の Muse に、たとえば次のように頼みます。

> ガジェットの状態ダッシュボードを作って。デバイス一覧から
> ガジェット (device_family が gadget のもの) を拾って、
> オンライン状態と最終接続時刻を並べて。device.health が
> 使えるデバイスは、それも呼んで詳細を出して。
> 1時間ごとに更新して。

Muse 側の手順の目安:

1. デバイス一覧でガジェットを特定する (名前・プラットフォーム・
   オンライン状態・最終接続時刻が取れます)。
2. `device.health` を宣言しているデバイスにはそれを呼び、
   payload を詳細として並べる。オフラインのデバイスは
   最終接続時刻だけ出す。
3. Space (Web ページ) として1画面にまとめ、サイドバーに置く。
4. 定期タスクで1時間ごとに再取得して画面を更新する。
   更新時刻を画面に明記し、古い情報を最新のように見せない。
5. 状態が変わったとき (オフライン化、トークン期限接近など) だけ
   チャットでも知らせるようにすると、画面を開かなくても気づけます。

## 注意

- ダッシュボードに載せるのは状態だけにし、トークンや
  セッション ID 全体は載せないでください。
- ガジェットは前面時・電源投入時だけオンラインになるものが
  多いので、「オフライン = 異常」とは限りません。最終接続時刻と
  あわせて判断してください。
- アプリ内での見方は DIAGNOSTICS.md を参照してください。
