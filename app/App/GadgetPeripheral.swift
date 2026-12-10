import CoreBluetooth
import Foundation

/// Link setup サービスを公開する BLE ペリフェラル。
/// UUID は公式契約 (protocols / INTEGRATION.md) のとおり。
/// iOS のペリフェラル広告では manufacturer data を載せられないため、
/// サービス UUID とローカル名で発見してもらう。
final class GadgetPeripheral: NSObject {
    static let serviceUUID = CBUUID(string: "7FDD3D1C-38EA-46CF-8B46-314ECF5F240C")
    static let receiveUUID = CBUUID(string: "4D593029-28A2-4A6E-A1F0-3C2D5E8F9B01")
    static let transmitUUID = CBUUID(string: "D75DC4CA-7B2B-4E9C-8F0A-1D2E3F4A5B6C")

    var onWrite: ((Data) -> Void)?
    var onDisconnect: (() -> Void)?
    /// TX 特性の Read で返す値 (最後の平文ステータス)
    var statusValue: (() -> Data?)?

    private let localName: String
    private var manager: CBPeripheralManager!
    private var transmit: CBMutableCharacteristic?
    private var central: CBCentral?
    private var pending: [Data] = []
    private var shouldAdvertise = false

    private(set) var mtu = 23

    init(localName: String) {
        self.localName = localName
        super.init()
    }

    func start() {
        shouldAdvertise = true
        if manager == nil {
            manager = CBPeripheralManager(delegate: self, queue: .main)
        } else if manager.state == .poweredOn {
            publish()
        }
    }

    func stop() {
        shouldAdvertise = false
        manager?.stopAdvertising()
        manager?.removeAllServices()
        transmit = nil
        central = nil
        pending.removeAll()
    }

    func send(_ packets: [Data]) {
        pending.append(contentsOf: packets)
        drain()
    }

    func disconnect() {
        // CBPeripheralManager には接続を直接切る API がないが、広告停止に
        // 加えてサービスを全て取り下げるとリンクは実質終了する。
        // 公式実装は auth_ok の後にセットアップ窓口を閉じるので、それに倣う。
        manager?.stopAdvertising()
        manager?.removeAllServices()
        transmit = nil
        central = nil
        pending.removeAll()
    }

    private func publish() {
        guard shouldAdvertise, transmit == nil else { return }
        let receive = CBMutableCharacteristic(
            type: Self.receiveUUID,
            properties: [.write, .writeWithoutResponse],
            value: nil, permissions: [.writeable])
        let tx = CBMutableCharacteristic(
            type: Self.transmitUUID,
            properties: [.read, .notify],
            value: nil, permissions: [.readable])
        let service = CBMutableService(type: Self.serviceUUID, primary: true)
        service.characteristics = [receive, tx]
        transmit = tx
        manager.add(service)
    }

    private func drain() {
        guard let manager, let transmit, let central else { return }
        while let packet = pending.first {
            guard manager.updateValue(packet, for: transmit, onSubscribedCentrals: [central]) else { return }
            pending.removeFirst()
        }
    }
}

extension GadgetPeripheral: CBPeripheralManagerDelegate {
    func peripheralManagerDidUpdateState(_ peripheral: CBPeripheralManager) {
        if peripheral.state == .poweredOn { publish() }
    }

    func peripheralManager(_ peripheral: CBPeripheralManager, didAdd service: CBService, error: Error?) {
        guard error == nil, shouldAdvertise else { return }
        peripheral.startAdvertising([
            CBAdvertisementDataLocalNameKey: localName,
            CBAdvertisementDataServiceUUIDsKey: [Self.serviceUUID],
        ])
    }

    func peripheralManager(_ peripheral: CBPeripheralManager, central: CBCentral, didSubscribeTo characteristic: CBCharacteristic) {
        guard central == nil || self.central?.identifier == central.identifier else { return }
        self.central = central
        mtu = min(central.maximumUpdateValueLength, ChunkFraming.maxPacketBytes) + 3
        drain()
    }

    func peripheralManager(_ peripheral: CBPeripheralManager, central: CBCentral, didUnsubscribeFrom characteristic: CBCharacteristic) {
        guard self.central?.identifier == central.identifier else { return }
        self.central = nil
        pending.removeAll()
        onDisconnect?()
    }

    func peripheralManager(_ peripheral: CBPeripheralManager, didReceiveWrite requests: [CBATTRequest]) {
        for request in requests {
            guard request.characteristic.uuid == Self.receiveUUID, let value = request.value else {
                peripheral.respond(to: request, withResult: .requestNotSupported)
                continue
            }
            if central == nil { central = request.central }
            onWrite?(value)
            peripheral.respond(to: request, withResult: .success)
        }
    }

    func peripheralManager(_ peripheral: CBPeripheralManager, didReceiveRead request: CBATTRequest) {
        guard request.characteristic.uuid == Self.transmitUUID else {
            peripheral.respond(to: request, withResult: .requestNotSupported)
            return
        }
        guard request.offset == 0 else {
            peripheral.respond(to: request, withResult: .invalidOffset)
            return
        }
        request.value = statusValue?() ?? Data("idle".utf8)
        peripheral.respond(to: request, withResult: .success)
    }

    func peripheralManagerIsReady(toUpdateSubscribers peripheral: CBPeripheralManager) {
        drain()
    }
}
