# Muse Gadget for iPhone

<img src="files/icon.png" width="120" alt="Muse Gadget icon">

[English](README.en.md)

手持ちの iPhone を、iOS はそのままに、自作アプリで
自分の Muse (Meta のパーソナル AI エージェント) 専用の対話ガジェットに
するプロジェクトです。大きなボタンを押して話しかけると、自分の Muse が
答えてくれる、Charm 的な専用端末を目指しています。

公式 Gadget SDK に iOS 版は無いため、公式ドキュメントと Linux 版 Python
実装を仕様として読み、Gadget プロトコル (BLE ペアリング、Noise 暗号化、
リンク接続) を Swift で再実装しました。SDK のコード自体は含みません。

## できること

- **はなす**: 大きなボタンを押しっぱなしで話し、離すと音声が自分の
  Muse に届き、回答がテキスト表示され、声でも読み上げられます
  (設定で OFF 可)。押しっぱなしのまま指をずらすと、離したとき
  破棄になります
- **みせる**: カメラで撮って、そのまま声で質問すると、写真について
  Muse が答えます (質問文は端末内で文字起こしします)
- **アバター同期**: 自分の Muse の現在のアバター (静止画と動画) が
  端末に同期され、状態 (待機 / 録音中 / 考え中 / 回答) に応じて
  表示が切り替わります。初期状態は NOIMAGE で、同梱素材はありません
- **端末内読み上げ**: chibi-tts + chibi-yomi (Simulacra、Apache-2.0、
  合計約10MB) を同梱。設定で「サーバ (アカウントの声)」「全部
  端末内 chibi」「サーバ優先、無いものだけ chibi」を選べます。
  最後の方式では、サーバ音声を取得できない能動メッセージや
  ブリーフィングも端末内の声 (mio / yamato) で読み上げられます
- **能動表示**: Muse 側から `display.text` / `display.draw_url` で
  ホーム画面にテキストや画像のカードを表示できます
  (`display.show_animation` で消去)
- **初期設定ガイド**: 初回起動時に、ペアリングまでの手順をアプリ内で
  案内します
- **日英 UI**: 画面表示は日本語 / 英語に対応しています

## 制限・注意

- iOS の制約により、接続が生きるのはアプリが前面にある間だけです
- ペアリングには、Muse アプリ (Developer Mode) を入れた別の電話が
  必要です
- 無料の Personal Team 署名では 7 日で期限が切れます (Xcode から
  Run し直せば復活します)
- キーワード呼びかけ (ウェイクワード) は実験実装のため封印中です
  (`WakeFeature.isEnabled` で有効化できますが、認識は不安定です)
- このアプリに Gadget SDK トークンは含まれません。利用者各自が
  自分の Muse アカウントで発行したトークンを入力して使います。
  トークンの規約 (Gadget SDK Token Terms of Use) では、トークンの
  利用は個人・非商用・自分のアカウントの範囲に限られ、トークンを
  埋め込んだデバイスの販売・公開・ストア掲載には Meta の書面許可が
  必要です。アプリ (コード) 自体のライセンスは MIT です

## 必要なもの

- iPhone SE (第2世代) など、iOS 17 以降の iPhone
- Muse アプリを入れた別の電話 (ペアリング用)
- Mac + Xcode (ビルドと実機インストール用)
- Muse アカウントと Gadget SDK トークン (gadgets.muse.ai で発行)

## セットアップ

詳しくは [files/SETUP.md](files/SETUP.md) を参照してください。
アプリ初回起動時に表示される初期設定ガイドでも手順を確認できます。

## 仕組み

```text
[このアプリ] ──BLE──> [別の電話の Muse アプリ]   (ペアリング時だけ)
      │ WebSocket + Noise 暗号化
      ▼
[Muse サーバ] ──中継──> [あなたの Muse]
```

プロトコルの詳細は [files/PROTOCOL.md](files/PROTOCOL.md)、
設計の経緯は [files/DESIGN.md](files/DESIGN.md)、今後の計画は
[files/ROADMAP.md](files/ROADMAP.md) にあります。

## ドキュメント

自分の Muse にこのリポジトリの URL を渡して作業させる場合は、
[AGENTS.md](AGENTS.md) を読ませてください。依頼ごとの手順書への
案内と、守るべき約束事がまとまっています。

人間が読む場合は、目的別に次の順番です。

- 始める: [files/SETUP.md](files/SETUP.md) (セットアップ)、
  [files/BUILD.md](files/BUILD.md) (ビルド)
- 状態を見る: [files/DIAGNOSTICS.md](files/DIAGNOSTICS.md)
  (アプリ内「つながりかた」の見方)、
  [files/DASHBOARD.md](files/DASHBOARD.md)
  (Muse 側ダッシュボードの作り方。device.health コマンドの形と、
  自分の Muse に作らせる手順つき)
- 能動的に流す: [files/PUSH.md](files/PUSH.md)
  (定期タスクからガジェットへ情報を流す指示書)
- 深く知る: [files/PROTOCOL.md](files/PROTOCOL.md) (プロトコル)、
  [files/GADGET_API.md](files/GADGET_API.md) (Gadget API 調査)、
  [files/DESIGN.md](files/DESIGN.md) (設計)、
  [files/ROADMAP.md](files/ROADMAP.md) (計画)

## 構成

- `app/` — Xcode プロジェクト (SwiftUI, iOS 17+)
  - `app/App/` — アプリ本体 (UI、BLE ペアリング、Noise、リンク、チャット)
  - `app/tools/` — 検証ハーネス (公式テストベクタ照合など)
- `files/` — ドキュメント (上記「ドキュメント」参照)

## 状態

個人プロジェクトの初版 (v0.1) です。実機 (iPhone SE 第2世代、
iOS 26.2) で、ペアリング・音声会話・アバター同期・カメラ質問を
確認しています。

## ライセンス

MIT License (LICENSE ファイルを参照)。
