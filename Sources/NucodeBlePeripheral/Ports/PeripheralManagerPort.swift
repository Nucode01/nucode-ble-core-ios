import Foundation
import NucodeBleCore

// MARK: 플랫폼 포트: peripheral manager
// CBPeripheralManager 모양이다. 콜백은 모두 core 큐(@BLECoreActor 실행기)에서 온다.
// 근거: 기기 경계이고 구현이 둘이다(CoreBluetooth, 시험 가짜).

/// `CBCentral`. 플랫폼 객체는 포트 구현이 `id` 로 찾는다
package struct PortCentral: Hashable, Sendable {
    package let id: String
    package let maximumUpdateValueLength: Int
    package init(id: String, maximumUpdateValueLength: Int) {
        self.id = id
        self.maximumUpdateValueLength = maximumUpdateValueLength
    }
}

/// `CBATTRequest`. 답은 `token` 으로 한다
package struct PortRequest: Sendable {
    package let token: Int
    package let central: PortCentral
    package let characteristic: LocalCharacteristicRef
    package let offset: Int
    package let value: Data?
    package init(token: Int, central: PortCentral, characteristic: LocalCharacteristicRef, offset: Int, value: Data?) {
        self.token = token
        self.central = central
        self.characteristic = characteristic
        self.offset = offset
        self.value = value
    }
}

@BLECoreActor
package protocol PeripheralManagerPortDelegate: AnyObject {
    func peripheralManagerDidUpdateState(_ manager: any PeripheralManagerPort)
    func peripheralManagerDidStartAdvertising(_ manager: any PeripheralManagerPort, error: PortError?)
    func peripheralManager(_ manager: any PeripheralManagerPort, didAdd serviceUUID: BLEUUID, error: PortError?)
    func peripheralManager(_ manager: any PeripheralManagerPort, didReceiveRead request: PortRequest)
    /// 긴 쓰기는 OS 가 합쳐 offset 0 요청 하나로 준다(기기 확인 2). 배열이면 첫 요청으로 한 번 답한다
    func peripheralManager(_ manager: any PeripheralManagerPort, didReceiveWrite requests: [PortRequest])
    func peripheralManager(_ manager: any PeripheralManagerPort, central: PortCentral, didSubscribeTo characteristic: LocalCharacteristicRef)
    func peripheralManager(_ manager: any PeripheralManagerPort, central: PortCentral, didUnsubscribeFrom characteristic: LocalCharacteristicRef)
    func peripheralManagerIsReady(toUpdateSubscribers manager: any PeripheralManagerPort)
}

@BLECoreActor
package protocol PeripheralManagerPort: ManagerStatePort {
    var delegate: (any PeripheralManagerPortDelegate)? { get set }

    /// 광고는 앱마다 하나다. 광고 중에 다시 부르면 OS 가 `CBError` 9 로 실패를 알린다
    func startAdvertising(localName: String?, serviceUUIDs: [BLEUUID])
    func stopAdvertising()

    /// characteristic 은 값 없이(dynamic) 만든다. 등록 뒤 바꿀 수 없다
    func add(_ service: LocalService)
    func remove(serviceUUID: BLEUUID)
    func removeAllServices()
    /// `status` 는 `CBATTError.Code` 값. 0 이면 성공
    func respond(to token: Int, status: Int, value: Data?)
    /// false 면 OS 대기열이 찼다. `peripheralManagerIsReady` 뒤 다시 보낸다. nil 이면 characteristic 이나 central 객체가 없다
    func updateValue(_ value: Data, for characteristic: LocalCharacteristicRef, onlyTo central: CentralID) -> Bool?
    /// 모듈이 잊은 central 의 플랫폼 객체를 놓는다
    func forget(_ centrals: [CentralID])
}
