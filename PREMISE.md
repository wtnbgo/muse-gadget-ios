# iPhone SE2 Muse専用AIガジェット化プロジェクト — 前提

作成: 2026-12-08 / ユーザー提示のプロジェクト定義を前提として保存

## 目的
手持ちの iPhone SE 第2世代 (A13, 4.7") を、スマートフォンとしてではなく Muse と対話するための専用AIガジェットとして再利用する。目指す使用感は Muse Charm 的な「AIと対話することが主目的の小型端末」。

## 方針
- iOS は削除・置換しない。ハードウェア (LTE/Wi-Fi/BT/GPS/マイク/スピーカー/カメラ/タッチ/GPS/バッテリー) を使う基盤として残す。
- ユーザーが日常操作するのは自作 Muse 専用 iOS アプリだけにする。
- まず iPhone SE2 で UX と Muse 連携を検証 (Phase A)。有用なら Jelly Star / Android へ移植し、OS/Launcher 含めた完全専用化を検討 (Phase B/C)。

## UX 目標
- 起動 → 可能な限り直接 Muse 専用 UI へ。ホーム画面等は表に出さない。
- 音声: 大きな Talk ボタン / タップ → PTT 的にマイク入力 → Muse 送信 → 回答を表示 + 必要なら音声再生。
- カメラ: 簡単な操作で Camera/Vision モード → 撮影/プレビュー + 音声質問 → 画像+質問を Muse へ → 回答。
- 表示は最小限: Muse の状態、会話開始、カメラ、最新の回答、通信状態、バッテリー。
- 履歴を大量スクロールするチャット UI にはしない。大きな文字・大きなタップ領域。

## 専用化候補
Guided Access / Assistive Access / supervised device / Single App Mode。最終的に「起動 → Muse 専用アプリ」体験へ。

## 電力
カメラ/マイク/GPS 常時起動、常時通信、画面常時点灯を避ける。操作 → 対話 → 終了 → 待機 が基本ライフサイクル。

## フェーズ
- Phase 1: Muse 認証、テキスト質問、テキスト回答表示
- Phase 2: マイク入力、STT または Muse 側音声入力、音声対話、回答の音声再生
- Phase 3: カメラプレビュー、静止画、画像+質問送信、Vision 回答
- Phase 4: 専用ガジェット向け UI 作り直し、Single App Mode 等で端末専用化

## 実装前に確認すべきこと (推測で実装しない)
1. iOS アプリから Muse へ音声を入力する正式な方法
2. Muse から音声/テキスト回答を取得する方法
3. Muse へ画像入力できるか
4. iPhone カメラ → Muse Vision 相当が可能か
5. Muse Gadget SDK の iOS 対応範囲
6. Muse API / Model API / Gadget SDK の役割の違い
7. 認証方式
8. Muse アカウントに紐づく会話・Memory・Context が外部クライアントから使えるか
9. バックグラウンド処理や PTT の制限
10. 個人利用時の API・SDK 利用条件

## 関連する既存の文脈
- Muse Gadgets 開発は別チャットで進行中。CYD (ESP32) で Gadget SDK 実績あり、SDK は ms02u の ~/muse/muse-gadget-sdk、トークンは ms02u の ~/muse/gadget-token.txt のみ (値は記録しない)。
- Charm 風 PTT 設計 (CYD) は ON HOLD 中。本プロジェクトはそれとは別系統 (iPhone 自体をクライアントにする)。
- Muse 本体: iOS アプリ / Web (muse.ai) が公式クライアント。Model API は dev.meta.ai (Muse Wonder 等)。
