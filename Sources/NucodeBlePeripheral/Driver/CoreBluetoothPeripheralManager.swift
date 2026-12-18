import CoreBluetooth
import Foundation
import NucodeBleCore

/// `CBPeripheralManager` 를 `PeripheralManagerPort` 로 잇는다. delegate 큐는 central 과 같은 core 큐다(peripheral-api.md §2).
/// delegate 콜백은 `nonisolated` 로 받아 `BLECoreActor.assumeIsolated` 로 동기 처리한다(`Task` 를 쓰면 콜백 순서가 깨진다).
@BLECoreActor
final class CoreBluetoothPeripheralManager: NSObject, PeripheralManagerPort, CBPeripheralManagerDelegate {
    weak var delegate: (any PeripheralManagerPortDelegate)?

    private var manager: CBPeripheralManager!
    /// 답을 기다리는 요청. 모듈은 `token` 으로 답한다
    private var requests: [Int: CBATTRequest] = [:]
    private var nextToken = 0
    /// `updateValue` 에 플랫폼 central 객체가 필요하다. 모듈이 `forget` 으로 놓을 때까지 든다
    private var centrals: [CentralID: CBCentral] = [:]

    override init() {
        super.init()
        manager = CBPeripheralManager(delegate: self, queue: bleCoreQueue, options: nil)
    }

    var state: CentralPortState {
        switch manager.state {
        case .unknown: .unknown
        case .resetting: .resetting
        case .unsupported: .unsupported
        case .unauthorized: .unauthorized
        case .poweredOff: .poweredOff
        case .poweredOn: .poweredOn
        @unknown default: .unknown
        }
    }

    var authorization: PortAuthorization { Self.authorization }

    /// manager 를 만들지 않고 읽는다(`start()` 전 어댑터 값)
    nonisolated static var authorization: PortAuthorization {
        switch CBPeripheralManager.authorization {
        case .notDetermined: .notDetermined
        case .restricted: .restricted
        case .denied: .denied
        case .allowedAlways: .allowedAlways
        @unknown default: .notDetermined
        }
    }

    // MARK: PeripheralManagerPort

    func startAdvertising(localName: String?, serviceUUIDs: [BLEUUID]) {
        var data: [String: Any] = [:]
        if let localName { data[CBAdvertisementDataLocalNameKey] = localName }
        if !serviceUUIDs.isEmpty { data[CBAdvertisementDataServiceUUIDsKey] = serviceUUIDs.map(Self.cbUUID) }
        manager.startAdvertising(data.isEmpty ? nil : data)
    }

    func stopAdvertising() {
        manager.stopAdvertising()
    }

    func add(_ service: LocalService) {
        let cbService = CBMutableService(type: Self.cbUUID(service.uuid), primary: true)
        cbService.characteristics = service.characteristics.map { characteristic in
            let cbCharacteristic = CBMutableCharacteristic(
                type: Self.cbUUID(characteristic.uuid),
                properties: Self.properties(characteristic),
                value: nil,
                permissions: Self.permissions(characteristic)
            )
            cbCharacteristic.descriptors = characteristic.descriptors.map { descriptor in
                if descriptor.uuid == LocalDescriptor.userDescriptionUUID {
                    // 0x2901 은 NSString 값만 받는다
                    return CBMutableDescriptor(type: CBUUID(string: CBUUIDCharacteristicUserDescriptionString),
                                               value: String(decoding: descriptor.value, as: UTF8.self))
                }
                return CBMutableDescriptor(type: CBUUID(string: CBUUIDCharacteristicFormatString), value: descriptor.value)
            }
            return cbCharacteristic
        }
        adding.append(cbService)
        manager.add(cbService)
    }

    func remove(serviceUUID: BLEUUID) {
        let target = Self.cbUUID(serviceUUID)
        // 등록된 객체가 필요해 CBMutableService 를 다시 만들지 않고 같은 UUID 로 찾는다.
        // 완료를 기다리는 것(등록 기한이 지난 경우)도 지운다. 늦게 온 완료는 didAdd 가 모듈에 넘기지 않는다
        for service in registered + adding where service.uuid == target {
            manager.remove(service)
        }
        registered.removeAll { $0.uuid == target }
        adding.removeAll { $0.uuid == target }
    }

    func removeAllServices() {
        manager.removeAllServices()
        registered.removeAll()
        adding.removeAll()
    }

    func respond(to token: Int, status: Int, value: Data?) {
        guard let request = requests.removeValue(forKey: token) else { return }
        if let value { request.value = value }
        manager.respond(to: request, withResult: CBATTError.Code(rawValue: status) ?? .unlikelyError)
    }

    func updateValue(_ value: Data, for characteristic: LocalCharacteristicRef, onlyTo central: CentralID) -> Bool? {
        guard let cbCentral = centrals[central], let cbCharacteristic = find(characteristic) else { return nil }
        return manager.updateValue(value, for: cbCharacteristic, onSubscribedCentrals: [cbCentral])
    }

    func forget(_ ids: [CentralID]) {
        for id in ids { centrals[id] = nil }
    }

    /// `add` 가 성공한 서비스(삭제에 같은 객체가 필요하다)
    private var registered: [CBMutableService] = []
    private var adding: [CBMutableService] = []

    private func find(_ ref: LocalCharacteristicRef) -> CBMutableCharacteristic? {
        let service = Self.cbUUID(ref.serviceUUID)
        let characteristic = Self.cbUUID(ref.characteristicUUID)
        return registered.first { $0.uuid == service }?
            .characteristics?.first { $0.uuid == characteristic } as? CBMutableCharacteristic
    }

    private func port(_ central: CBCentral) -> PortCentral {
        let id = CentralID(rawValue: central.identifier.uuidString.lowercased())
        centrals[id] = central
        return PortCentral(id: id.rawValue, maximumUpdateValueLength: central.maximumUpdateValueLength)
    }

    private func port(_ request: CBATTRequest) -> PortRequest? {
        guard let service = request.characteristic.service,
              let serviceUUID = BLEUUID(string: service.uuid.uuidString),
              let characteristicUUID = BLEUUID(string: request.characteristic.uuid.uuidString) else { return nil }
        nextToken += 1
        requests[nextToken] = request
        return PortRequest(
            token: nextToken,
            central: port(request.central),
            characteristic: LocalCharacteristicRef(serviceUUID: serviceUUID, characteristicUUID: characteristicUUID),
            offset: request.offset,
            value: request.value
        )
    }

    /// 암호화 구독 비트(0x100 · 0x200)는 8비트 ATT 속성 바이트 밖이라 `.notify` · `.indicate` 를 대신하지 못한다. 둘을 같이 둔다
    nonisolated static func properties(_ characteristic: LocalCharacteristic) -> CBCharacteristicProperties {
        let properties = characteristic.properties
        var result: CBCharacteristicProperties = []
        if properties.contains(.read) { result.insert(.read) }
        if properties.contains(.writeWithResponse) { result.insert(.write) }
        if properties.contains(.writeWithoutResponse) { result.insert(.writeWithoutResponse) }
        if properties.contains(.notify) { result.insert(.notify) }
        if properties.contains(.indicate) { result.insert(.indicate) }
        if characteristic.subscribeSecurity == .encrypted {
            if properties.contains(.notify) { result.insert(.notifyEncryptionRequired) }
            if properties.contains(.indicate) { result.insert(.indicateEncryptionRequired) }
        }
        return result
    }

    /// Encrypted 는 `.readable` · `.writeable` 대신 암호화 권한만 둔다. 둘을 같이 두면 어느 쪽이 이기는지 문서에 없다
    nonisolated static func permissions(_ characteristic: LocalCharacteristic) -> CBAttributePermissions {
        let properties = characteristic.properties
        var result: CBAttributePermissions = []
        if properties.contains(.read) {
            result.insert(characteristic.readSecurity == .encrypted ? .readEncryptionRequired : .readable)
        }
        if !properties.isDisjoint(with: [.writeWithResponse, .writeWithoutResponse]) {
            result.insert(characteristic.writeSecurity == .encrypted ? .writeEncryptionRequired : .writeable)
        }
        return result
    }

    /// 16비트 값은 짧은 형식으로 넘겨 광고에 2바이트로 실리게 한다(기기 확인: 0x03 필드에 0x180F)
    private static func cbUUID(_ uuid: BLEUUID) -> CBUUID {
        if let short = uuid.sixteenBitString { return CBUUID(string: short) }
        return CBUUID(nsuuid: uuid.rawValue)
    }

    // MARK: CBPeripheralManagerDelegate

    nonisolated func peripheralManagerDidUpdateState(_ peripheral: CBPeripheralManager) {
        BLECoreActor.assumeIsolated {
            // 꺼지면 OS 가 서비스를 지운다. 옛 객체를 들고 있으면 다시 올린 뒤 remove·updateValue 가 옛 객체를 쓴다
            if manager.state != .poweredOn {
                registered.removeAll()
                adding.removeAll()
                requests.removeAll()
            }
            delegate?.peripheralManagerDidUpdateState(self)
        }
    }

    nonisolated func peripheralManager(_ peripheral: CBPeripheralManager, didAdd service: CBService, error: (any Error)?) {
        let portError = error.map(PortErrorConversion.portError)
        nonisolated(unsafe) let service = service
        BLECoreActor.assumeIsolated {
            guard let uuid = BLEUUID(string: service.uuid.uuidString) else { return }
            guard let index = adding.firstIndex(where: { $0 === service }) else {
                // 모듈이 이미 포기한(기한·삭제) 등록이 늦게 끝났다. OS 에 남지 않게 지우고 알리지 않는다
                if portError == nil, let mutable = service as? CBMutableService { manager.remove(mutable) }
                return
            }
            let added = adding.remove(at: index)
            if portError == nil { registered.append(added) }
            delegate?.peripheralManager(self, didAdd: uuid, error: portError)
        }
    }

    nonisolated func peripheralManager(_ peripheral: CBPeripheralManager, didReceiveRead request: CBATTRequest) {
        nonisolated(unsafe) let request = request
        BLECoreActor.assumeIsolated {
            guard let portRequest = port(request) else {
                manager.respond(to: request, withResult: .attributeNotFound)
                return
            }
            delegate?.peripheralManager(self, didReceiveRead: portRequest)
        }
    }

    nonisolated func peripheralManager(_ peripheral: CBPeripheralManager, didReceiveWrite requests: [CBATTRequest]) {
        nonisolated(unsafe) let requests = requests
        BLECoreActor.assumeIsolated {
            let portRequests = requests.compactMap { port($0) }
            guard portRequests.count == requests.count, !portRequests.isEmpty else {
                for token in portRequests.map(\.token) { self.requests[token] = nil }
                if let first = requests.first { manager.respond(to: first, withResult: .attributeNotFound) }
                return
            }
            // 배열이면 첫 요청으로 한 번 답한다. 나머지 요청은 답하지 않는다
            for token in portRequests.dropFirst().map(\.token) { self.requests[token] = nil }
            delegate?.peripheralManager(self, didReceiveWrite: portRequests)
        }
    }

    nonisolated func peripheralManager(_ peripheral: CBPeripheralManager, central: CBCentral, didSubscribeTo characteristic: CBCharacteristic) {
        nonisolated(unsafe) let central = central
        nonisolated(unsafe) let characteristic = characteristic
        BLECoreActor.assumeIsolated {
            guard let ref = Self.ref(characteristic) else { return }
            delegate?.peripheralManager(self, central: port(central), didSubscribeTo: ref)
        }
    }

    nonisolated func peripheralManager(_ peripheral: CBPeripheralManager, central: CBCentral, didUnsubscribeFrom characteristic: CBCharacteristic) {
        nonisolated(unsafe) let central = central
        nonisolated(unsafe) let characteristic = characteristic
        BLECoreActor.assumeIsolated {
            guard let ref = Self.ref(characteristic) else { return }
            delegate?.peripheralManager(self, central: port(central), didUnsubscribeFrom: ref)
        }
    }

    nonisolated func peripheralManagerIsReady(toUpdateSubscribers peripheral: CBPeripheralManager) {
        BLECoreActor.assumeIsolated {
            delegate?.peripheralManagerIsReady(toUpdateSubscribers: self)
        }
    }

    private nonisolated static func ref(_ characteristic: CBCharacteristic) -> LocalCharacteristicRef? {
        guard let service = characteristic.service,
              let serviceUUID = BLEUUID(string: service.uuid.uuidString),
              let characteristicUUID = BLEUUID(string: characteristic.uuid.uuidString) else { return nil }
        return LocalCharacteristicRef(serviceUUID: serviceUUID, characteristicUUID: characteristicUUID)
    }

    nonisolated func peripheralManagerDidStartAdvertising(_ peripheral: CBPeripheralManager, error: (any Error)?) {
        let portError = error.map(PortErrorConversion.portError)
        BLECoreActor.assumeIsolated {
            delegate?.peripheralManagerDidStartAdvertising(self, error: portError)
        }
    }
}
