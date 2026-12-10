import Foundation

// 公式 Python 実装 (NoiseXXResponder) との相互検証用ハーネス。
// 手順: msg1 を出し、msg2 ファイルを読み、msg3 と transport 暗号文を出す。
// 引数: <workdir>
func hex(_ d: Data) -> String { d.map { String(format: "%02x", $0) }.joined() }
func unhex(_ s: String) -> Data {
    var d = Data()
    var i = s.startIndex
    while i < s.endIndex {
        let j = s.index(i, offsetBy: 2)
        d.append(UInt8(s[i..<j], radix: 16)!)
        i = j
    }
    return d
}

let dir = CommandLine.arguments[1]
let initiator = NoiseXXInitiator()
initiator.initialize()
let msg1 = initiator.writeMessage1()
try hex(msg1).write(toFile: "\(dir)/msg1.hex", atomically: true, encoding: .utf8)

// msg2 が現れるまで待つ
var msg2: Data?
for _ in 0..<100 {
    if let text = try? String(contentsOfFile: "\(dir)/msg2.hex", encoding: .utf8) {
        msg2 = unhex(text.trimmingCharacters(in: .whitespacesAndNewlines))
        break
    }
    Thread.sleep(forTimeInterval: 0.2)
}
guard let msg2 else { print("TIMEOUT waiting msg2"); exit(1) }

do {
    let payload = try initiator.readMessage2(msg2)
    print("msg2 payload: \(payload.count) bytes")
    let msg3 = try initiator.writeMessage3()
    try hex(msg3).write(toFile: "\(dir)/msg3.hex", atomically: true, encoding: .utf8)
    let (send, _) = initiator.split()
    let ct = try send.encrypt(ad: Data(), plaintext: Data("hello noise".utf8))
    try hex(ct).write(toFile: "\(dir)/transport.hex", atomically: true, encoding: .utf8)
    try hex(initiator.handshakeHash).write(toFile: "\(dir)/hash.hex", atomically: true, encoding: .utf8)
    print("SWIFT-OK")
} catch {
    print("SWIFT-FAIL \(error)")
    exit(1)
}
