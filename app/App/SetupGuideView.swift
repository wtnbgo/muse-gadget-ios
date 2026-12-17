import SwiftUI

/// 初期設定ガイド。ペアリングがまだの初回起動時に自動で開き、
/// 設定画面からいつでも開き直せる。手順を上から順にこなせば
/// 接続までたどり着けるように書く。
struct SetupGuideView: View {
    let isProvisioned: Bool
    /// 設定画面を開く導線 (ガイドを閉じてから呼ばれる)。設定内から開いた場合は nil。
    var onOpenSettings: (() -> Void)?

    @Environment(\.dismiss) private var dismiss

    private let steps: [(title: String, body: String)] = [
        ("もう1台の iPhone で じゅんび",
         "メインの iPhone の Muse アプリを ひらいて、設定 > デバイス で「Developer Mode」を オンに してください。ペアリングには この もう1台が ひつようです。"),
        ("SDK トークンを 発行",
         "パソコンの ブラウザで gadgets.muse.ai を ひらいて、SDK トークンを 発行してください (アカウントに 1つ、50台まで 共用できます)。"),
        ("トークンを このアプリに 保存",
         "このアプリの 設定 (ホーム画面の 顔を 長押し) を ひらいて、トークンを はりつけて「保存」を おしてください。トークンは この端末の Keychain に 保存されます。"),
        ("ペアリング",
         "設定の「ペアリング待機を開始」を おしたら、もう1台の Muse アプリで「デバイスを追加」を ひらき、MuseGadget ではじまる 名前を えらんでください。"),
        ("完了",
         "つながると アバターが 自動で 同期されます。ホーム画面の 大きな「はなす」ボタンを おしつづけて 話し、はなすと 送信されます。カメラボタンでは 写真を 撮って 声で 質問できます。"),
    ]

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                Text("はじめに")
                    .font(.system(size: 26, weight: .bold, design: .rounded))
                Text(LocalizedStringKey(isProvisioned
                     ? "ペアリングは 済んでいます。手順の かくにんに どうぞ。"
                     : "この iPhone を あなた専用の Muse ガジェットにするための 手順です。上から 順に 進めてください。"))
                    .font(.system(size: 14, design: .rounded))
                    .foregroundStyle(.secondary)

                ForEach(Array(steps.enumerated()), id: \.offset) { index, step in
                    HStack(alignment: .top, spacing: 12) {
                        Text("\(index + 1)")
                            .font(.system(size: 16, weight: .bold, design: .rounded))
                            .foregroundStyle(.white)
                            .frame(width: 28, height: 28)
                            .background(Circle().fill(Color(red: 0.98, green: 0.45, blue: 0.55)))
                        VStack(alignment: .leading, spacing: 4) {
                            Text(LocalizedStringKey(step.title))
                                .font(.system(size: 16, weight: .bold, design: .rounded))
                            Text(LocalizedStringKey(step.body))
                                .font(.system(size: 13, design: .rounded))
                                .foregroundStyle(.secondary)
                        }
                    }
                }

                if let onOpenSettings {
                    Button("設定を ひらく") {
                        dismiss()
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                            onOpenSettings()
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .frame(maxWidth: .infinity)
                }

                Text("メモ: 開発版は 署名の 期限 (7日) が くると 起動できなくなります。そのときは Mac の Xcode から Run し直してください。")
                    .font(.system(size: 11, design: .rounded))
                    .foregroundStyle(.secondary)

                Button("とじる") { dismiss() }
                    .buttonStyle(.bordered)
                    .frame(maxWidth: .infinity)
            }
            .padding(24)
        }
    }
}
