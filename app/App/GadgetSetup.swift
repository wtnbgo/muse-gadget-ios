import Foundation

/// BLE セットアップの司令塔。公式 ble_setup.py の SetupController を仕様として再実装。
/// 交通整理だけを行い、暗号は PairingSession、フレーミングは ChunkFraming が持つ。
final class GadgetSetup {
    struct Transport {
        var sendPackets: ([Data]) -> Void
        var mtu: () -> Int
        var disconnect: () -> Void
    }

    private static let sensitiveActions: Set<String> = [
        "provision", "provision_v2", "wifi_scan", "ota", "device.ota",
        "unpair", "set_wifi", "set_auth",
    ]
    private static let plaintextStatuses: Set<String> = [
        "error_encryption_required", "error_pairing_invalid_hello",
        "error_pairing_unavailable", "error_pairing_decrypt",
    ]
    private static let allowedAPIURLs: Set<String> = [
        "https://api.muse.ai", "https://hatch-api.meta.ai",
    ]
    private static let allowedNoiseHosts: Set<String> = ["hatch.metaaivm.com"]

    private let pairing: PairingSession
    private let identity: GadgetIdentity
    private let transport: Transport
    private let assembler = ChunkAssembler()

    /// provision_v2 が確定したときに呼ばれる (資格情報の保存と通常運用への切替は呼び出し側)。
    var onProvisioned: ((PairingSession.Credentials) -> Void)?

    private var plaintextBlocked = false
    private var provisioning = false
    private(set) var lastPlaintextStatus: Data?

    init(pairing: PairingSession, identity: GadgetIdentity, transport: Transport) {
        self.pairing = pairing
        self.identity = identity
        self.transport = transport
    }

    // MARK: - Transport entry points

    func onWrite(_ packet: Data) {
        if let message = assembler.feed(packet) {
            handleMessage(message, decrypted: false)
        }
    }

    func onDisconnect() {
        GadgetLog.shared.add("BLE 切断")
        assembler.reset()
        plaintextBlocked = false
        pairing.reset()
    }

    // MARK: - Dispatch

    private func handleMessage(_ raw: Data, decrypted: Bool) {
        guard let object = try? JSONSerialization.jsonObject(with: raw),
              let command = object as? [String: Any]
        else {
            GadgetLog.shared.add("RX 不正なJSON (\(raw.count) bytes)")
            sendStatus("error_invalid_command")
            return
        }
        let action = command["action"] as? String ?? ""
        GadgetLog.shared.add("RX \(action)\(decrypted ? " (暗号化)" : "")")

        if !decrypted, action == "pairing_client_hello" {
            handleHello(command)
        } else if !decrypted, action == "pairing_encrypted" {
            handleRecord(command)
        } else if action == "get_device_info" {
            sendJSON(deviceInfo())
        } else if action == "get_version" {
            // ESP32 ble_server.c:712-716 と同じ形: "version:<app_desc version>"
            // というステータスで応答する。sendStatus は ESP32 の send_status
            // と同じく、セッションがあれば暗号化、なければ平文許可リストに従う。
            sendStatus("version:\(identity.firmwareVersion)")
        } else if !decrypted, plaintextBlocked {
            // ペアリング開始後の平文コマンドは無視 (公式どおり)
        } else if !decrypted, Self.sensitiveActions.contains(action) {
            sendStatus("error_encryption_required")
        } else if decrypted, action == "pairing_client_finished" {
            handleClientFinished(command)
        } else if decrypted, Self.sensitiveActions.contains(action), !pairing.confirmed {
            sendStatus("error_pairing_confirm_required")
        } else if decrypted, action == "wifi_scan" {
            // iPhone は自分でオンライン。公式 Linux 版と同じく
            // 「現在の接続を使う」という open 扱いのエントリを1件返す
            // (secure=false なのでアプリはパスワード欄を出さない)。
            sendEncryptedJSON([
                "type": "wifi_scan_result",
                "networks": [["ssid": "Use current connection", "rssi": -40, "secure": false]],
            ])
        } else if decrypted, action == "provision_v2" {
            handleProvision(command)
        } else {
            sendStatus("error_unknown_action")
        }
    }

    private func deviceInfo() -> [String: Any] {
        var info: [String: Any] = [
            "type": "device_info",
            "node_id": identity.nodeID,
            "version": identity.firmwareVersion,
            "firmware_version": identity.firmwareVersion,
            "build_sha": "",
            "network_ready": true,
            // wifi フィールドは送らない (= "required"、CYD と同じ)。
            // "none" を送るとアプリがファームウェア判定で弾く疑いが
            // 濃くなったため、2026-12-09 夜の実験で欠落に戻した。
        ]
        for (k, v) in pairing.deviceInfo() { info[k] = v }
        return info
    }

    private func handleHello(_ command: [String: Any]) {
        do {
            let ready = try pairing.handleHello(command)
            plaintextBlocked = true
            GadgetLog.shared.add("TX pairing_ready")
            sendJSON(ready)
        } catch let error as PairingSession.PairingError {
            GadgetLog.shared.add("hello 失敗: \(error.status)")
            sendStatus(error.status)
        } catch {
            GadgetLog.shared.add("hello 失敗: 不明")
            sendStatus("error_pairing_invalid_hello")
        }
    }

    private func handleRecord(_ envelope: [String: Any]) {
        do {
            let plaintext = try pairing.decrypt(envelope: envelope)
            handleMessage(Data(plaintext.utf8), decrypted: true)
        } catch let error as PairingSession.PairingError {
            GadgetLog.shared.add("復号失敗: \(error.status)")
            sendStatus(error.status)
            transport.disconnect()
        } catch {
            GadgetLog.shared.add("復号失敗: 不明")
            sendStatus("error_pairing_decrypt")
            transport.disconnect()
        }
    }

    private func handleClientFinished(_ command: [String: Any]) {
        let generation = pairing.handleClientFinished(command)
        guard generation != 0 else {
            GadgetLog.shared.add("client_finished 却下 (状態/期限/カウンタ)")
            sendStatus("error_pairing_decrypt")
            transport.disconnect()
            return
        }
        GadgetLog.shared.add("ペアリング確定")
        sendStatus("pairing_confirmed", generation: generation)
    }

    private func handleProvision(_ command: [String: Any]) {
        func text(_ key: String) -> String { command[key] as? String ?? "" }
        // Wi-Fi フロー (required): ssid/password は文字列として来ることだけ
        // 確認し、値は使わない (端末は自分でオンライン)。
        guard command["ssid"] is String,
              command["password"] is String,
              !text("access_token").isEmpty,
              !text("refresh_token").isEmpty,
              text("token_type") == "device"
        else {
            sendStatus("error_missing_credentials")
            return
        }
        let api = text("api_url"), api2 = text("api_url_v2"), noise = text("noise_host")
        guard (api.isEmpty || Self.allowedAPIURLs.contains(api)),
              (api2.isEmpty || Self.allowedAPIURLs.contains(api2)),
              (noise.isEmpty || Self.allowedNoiseHosts.contains(noise))
        else {
            sendStatus("error_invalid_host")
            return
        }
        if provisioning {
            sendStatus("error_operation_in_progress")
            return
        }
        let generation = pairing.markProvisioning()
        guard generation != 0 else {
            sendStatus("error_pairing_confirm_required")
            return
        }
        provisioning = true
        GadgetLog.shared.add("provision_v2 受信 (host: \(noise.isEmpty ? "既定" : noise))")
        sendStatus("wifi_connecting", generation: generation)
        sendStatus("wifi_connected", generation: generation)
        let credentials = PairingSession.Credentials(
            accessToken: text("access_token"),
            refreshToken: text("refresh_token"),
            username: text("username"),
            apiURL: api, apiURLv2: api2, noiseHost: noise)
        if pairing.isProvisioning(generation: generation) {
            onProvisioned?(credentials)
            sendStatus("auth_ok", generation: generation)
            // 公式実装は auth_ok を送ったらセットアップ窓口 (BLE) を閉じる。
            // アプリはそれを完了の合図として待つようなので、auth_ok が
            // 届く時間を置いてから BLE を閉じる。
            let transport = self.transport
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
                GadgetLog.shared.add("BLE セットアップ窓口を閉じます")
                transport.disconnect()
            }
        }
        provisioning = false
    }

    // MARK: - Sending

    private func sendStatus(_ status: String, generation: Int = 0) {
        if let envelope = pairing.encryptStatus(status, generation: generation) {
            GadgetLog.shared.add("TX status \(status)")
            sendText(compactJSON(envelope))
            return
        }
        GadgetLog.shared.add("TX status \(status) (平文可否チェック)")
        guard generation == 0, !plaintextBlocked, Self.plaintextStatuses.contains(status) else { return }
        lastPlaintextStatus = Data(status.utf8)
        transport.sendPackets([Data(status.utf8)])
    }

    private func sendJSON(_ object: [String: Any]) {
        sendText(compactJSON(object))
    }

    private func sendEncryptedJSON(_ object: [String: Any], generation: Int = 0) {
        guard let envelope = pairing.encryptJSON(compactJSON(object), generation: generation) else { return }
        sendText(compactJSON(envelope))
    }

    private func sendText(_ text: String) {
        transport.sendPackets(ChunkFraming.encode(Data(text.utf8), mtu: transport.mtu()))
    }
}
