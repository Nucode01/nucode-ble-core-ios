import Foundation
import NucodeBleCore
import NucodeBlePeripheral

// region guide:peripheral-gatt
/// 이 폰이 내놓는 서비스. 예시 UUID 다. 앱의 UUID 로 바꿔 쓴다
enum Lab {
    static let service = BLEUUID(string: "c3a70000-5b1e-4f7a-9c2d-37a1b2c3d400")!
    /// 폰 → central (read · notify)
    static let tx = BLEUUID(string: "c3a70001-5b1e-4f7a-9c2d-37a1b2c3d400")!
    /// central → 폰 (write)
    static let rx = BLEUUID(string: "c3a70002-5b1e-4f7a-9c2d-37a1b2c3d400")!

    static let txRef = LocalCharacteristicRef(serviceUUID: service, characteristicUUID: tx)
    static let rxRef = LocalCharacteristicRef(serviceUUID: service, characteristicUUID: rx)

    static let definition = LocalService(uuid: service, characteristics: [
        LocalCharacteristic(
            uuid: tx,
            properties: [.read, .notify],
            value: Data("hello".utf8),
            descriptors: [.userDescription("TX")]
        ),
        LocalCharacteristic(uuid: rx, properties: [.writeWithResponse, .writeWithoutResponse]),
    ])
}
// endregion

func peripheralQuickStart() async throws {
    // region guide:peripheral-start
    // 1. 앱당 하나 만들고 앱 수명 동안 둔다
    let peripheral = BLEPeripheralFactory.make()
    peripheral.start() // 이때 CBPeripheralManager 가 만들어지고 권한 팝업이 뜬다

    // 2. 서비스 등록: OS 등록이 끝나면 돌아온다
    try await peripheral.addService(Lab.definition)

    // 3. 광고: OS 가 시작을 알리면 돌아온다. localName 은 포그라운드에서만 실린다
    try await peripheral.startAdvertising(AdvertiseRequest(serviceUUIDs: [Lab.service], localName: "LAB"))
    // endregion

    // region guide:peripheral-stop
    await peripheral.stopAdvertising()   // 멱등
    await peripheral.removeService(Lab.service)
    peripheral.close()                   // 광고를 멈추고 서비스를 지우고 스트림을 끝낸다. 뒤의 명령은 PERIPHERAL_CLOSED
    // endregion
}

func peripheralEvents(_ peripheral: any BLEPeripheral) {
    // region guide:peripheral-events
    // 받은 요청은 모듈이 자동으로 답한다. 앱은 기록을 받아 쓴 값을 처리한다
    let events = Task {
        for await event in peripheral.events {
            switch event {
            case .write(let central, let characteristic, let value) where characteristic == Lab.rxRef:
                // iOS 요청에는 쓰기 종류가 없어 응답 있는 쓰기인지 알 수 없다
                print("\(central) wrote", String(decoding: value, as: UTF8.self))
            case .read(let central, _):
                print("\(central) read")
            case .subscribed(let central, let characteristic):
                print("\(central) subscribed", characteristic.characteristicUUID)
            case .serviceRestoreFailed(let service, let failure):
                print("re-add failed", service, failure.code.value)
            default:
                break
            }
        }
    }
    // endregion
    _ = events
}

func peripheralNotify(_ peripheral: any BLEPeripheral) async throws {
    // region guide:peripheral-notify
    // 값을 바꾸고 구독한 central 에 보낸다. 구독자가 없으면 빈 결과로 성공한다
    let result = try await peripheral.notify(Data("tick".utf8), for: Lab.txRef, central: nil)
    print("sent to", result.sentTo.count, "failed", result.failed.count)

    // 값만 바꾼다(다음 read 에 나온다). 알림은 보내지 않는다
    try await peripheral.setValue(Data("idle".utf8), for: Lab.txRef, central: nil)
    // endregion
}

func peripheralLengthCheck(_ peripheral: any BLEPeripheral) async throws {
    // region guide:peripheral-length
    // 대상 central 중 하나라도 maxNotifyLength 를 넘으면 아무에게도 보내지 않고 PAYLOAD_TOO_LARGE 다.
    // 보내기 전에 가장 작은 길이를 본다
    var known: [KnownCentral] = []
    for await centrals in peripheral.centrals {
        known = centrals
        break
    }
    let limit = known.filter { $0.subscriptions.contains(Lab.txRef) }.map(\.maxNotifyLength).min() ?? 20
    let payload = Data(repeating: 0x01, count: 100)
    _ = try await peripheral.notify(payload.prefix(limit), for: Lab.txRef, central: nil)
    // endregion
}
