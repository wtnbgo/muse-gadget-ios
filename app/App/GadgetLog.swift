import Foundation

/// 設定画面で見られる簡易イベントログ。ペアリングのどこまで進んだかを切り分けるため。
final class GadgetLog: ObservableObject {
    static let shared = GadgetLog()
    @Published private(set) var lines: [String] = []
    private let formatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        return f
    }()

    func add(_ text: String) {
        let line = "\(formatter.string(from: Date())) \(text)"
        DispatchQueue.main.async {
            self.lines.append(line)
            if self.lines.count > 60 { self.lines.removeFirst(self.lines.count - 60) }
            UserDefaults.standard.set(self.lines, forKey: "gadgetLogLines")
        }
        print("[gadget] \(line)")
    }

    private init() {
        lines = UserDefaults.standard.stringArray(forKey: "gadgetLogLines") ?? []
    }
}
