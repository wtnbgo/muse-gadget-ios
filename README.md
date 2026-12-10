# iPhone SE2 Muse ガジェット

手持ちの iPhone SE (第2世代) を、iOS はそのままに自作アプリで
Muse 専用AIガジェット (Charm 的な対話専用端末) にするプロジェクト。

公式 Gadget SDK に iOS 版は無いため、公式ドキュメントと Linux 版 Python 実装を
仕様として、Gadget プロトコルを Swift で再実装している (SDK のコードは含まない)。

## 構成

- `app/` — Xcode プロジェクト (SwiftUI, iOS 17+)。ソースの正はこちら。
  - `app/App/` — アプリ本体 (UI、BLE ペアリング、Noise、リンク、チャット)
  - `app/tools/` — 検証ハーネス (PairingVectorTest: 公式テストベクタ照合、
    NoiseCrossTest: 公式 Python 実装との相互検証)
- `files/` — ドキュメント
  - `DESIGN.md` — 調査結果とアーキテクチャ設計
  - `PROTOCOL.md` — プロトコルの確定事項 (実装ノート)
  - `BUILD.md` — ビルド計画と進捗・トラブル記録
  - `ROADMAP.md` — 全体構造と今後の計画
- `PREMISE.md` — プロジェクトの前提
- リポジトリに含めないもの: `sdk-src/` (公式 SDK の clone)、
  `ref-palagain/` (参考実装の clone)、`hidden_files/` (診断用。資格情報を含みうる)

## ビルドと実機投入

- 開発機は Mac mini (ユーザー go、Tailscale `mini`)。プロジェクトの実働コピーは
  `~/Developer/MuseGadgetSE2`。
- 署名は Personal Team (7日で期限切れ。切れたら Xcode から Run し直す)。
- このリポジトリ (VM 側) → mini への同期は **rsync --checksum** で行い、
  バイナリ素材は転送後に MD5 を検証する。素材を差し替えたら `touch` で
  時刻を進めないと Xcode の増分ビルドが再コピーを省略することがある。
  (経緯は `files/BUILD.md` の 2026-12-09 深夜の記録を参照)
- Xcode を開いたままプロジェクトファイルを外部から編集しない
  (競合ダイアログで編集が消える事故があったため)。
- 実機検証は Xcode のデバッガを切り離して (■ で停止後、手動起動) 行う。
  Attaching が固まるとプロセスが途中で止まり、固まったように見える。

## 状態 (2026-12-10)

実機で動作確認済み: BLE ペアリング v5 + プロビジョニング、デバイス一覧表示、
VM への自動接続・登録、アバター動画のホーム画面、「はなす」での音声往復
(録音 → 音声ノート送信 → テキスト回答表示、切断時は再接続して再送)。

未実装: 接続の死活監視、Keychain 化、音声回答の再生、カメラ画像送信、
デバイスコマンド (Muse → ガジェット方向の表示)。詳細は `files/ROADMAP.md`。
