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

- **はなす**: 大きなボタンを押して話すと、音声が自分の Muse に届き、
  テキストで回答が返ります。話し終わると無音を検知して自動で送信します
- **みせる**: カメラで撮って、そのまま声で質問すると、写真について
  Muse が答えます (質問文は端末内で文字起こしします)
- **アバター同期**: 自分の Muse の現在のアバター (静止画と動画) が
  端末に同期され、状態 (待機 / 録音中 / 考え中 / 回答) に応じて
  表示が切り替わります。初期状態は NOIMAGE で、同梱素材はありません
- **初期設定ガイド**: 初回起動時に、ペアリングまでの手順をアプリ内で
  案内します
- **日英 UI**: 画面表示は日本語 / 英語に対応しています

## 制限・注意

- iOS の制約により、接続が生きるのはアプリが前面にある間だけです
- ペアリングには、Muse アプリ (Developer Mode) を入れた別の電話が
  必要です
- 無料の Personal Team 署名では 7 日で期限が切れます (Xcode から
  Run し直せば復活します)
- 音声でのお返事 (TTS) は任意機能です: iOS 18 以降で、参照音声 reply-reference.wav をアプリに同梱した場合だけ有効になります (初回に約1.46 GiB のモデルを取得します)。同梱しない場合は従来どおりテキスト表示のみです
- お返事の音声モデルは Irodori-TTS-v5-Small-MF (Aratako 作、モデルカード: https://huggingface.co/Aratako/Irodori-TTS-v5-Small-MF) で、Core ML 版は https://huggingface.co/AILogDev/Irodori-TTS-v5-Small-MF-CoreML から取得します。ライセンスは MIT で、追加の倫理条件 (同意のない実在の人物の声の複製や、誤情報目的の利用は禁止) が付きます。合成には Corvelis/irodori-tts-coreml (Apache-2.0) を使います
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

## 構成

- `app/` — Xcode プロジェクト (SwiftUI, iOS 17+)
  - `app/App/` — アプリ本体 (UI、BLE ペアリング、Noise、リンク、チャット)
  - `app/tools/` — 検証ハーネス (公式テストベクタ照合など)
- `files/` — ドキュメント (SETUP / DESIGN / PROTOCOL / BUILD / ROADMAP)

## 状態

個人プロジェクトの初版 (v0.1) です。実機 (iPhone SE 第2世代、
iOS 26.2) で、ペアリング・音声会話・アバター同期・カメラ質問を
確認しています。

## ライセンス

MIT License (LICENSE ファイルを参照)。
