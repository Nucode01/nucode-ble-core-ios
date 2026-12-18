# 레시피: 폰을 peripheral 로 쓰기

이 페이지는 폰이 광고를 내보내고 GATT 서버가 되는 add-on product `NucodeBlePeripheral` 을 다룹니다.
다른 기기(central)가 이 폰을 스캔해 연결하고, 폰의 서비스를 읽고 쓰고 구독합니다.
`NucodeBleCore`(central)와 따로 쓸 수도, 함께 쓸 수도 있습니다. 두 product 는 같은 core 큐에서 돕니다.

## 설치

1. Swift Package 의존성은 [설치](../install.md)와 같습니다. product `NucodeBlePeripheral` 을 target 에 더합니다.

   ```swift
   .target(name: "MyFeature", dependencies: [
       .product(name: "NucodeBleCore", package: "nucode-ble-core-ios"),
       .product(name: "NucodeBlePeripheral", package: "nucode-ble-core-ios"),
   ]),
   ```

2. Info.plist 에 `NSBluetoothAlwaysUsageDescription` 을 넣습니다. 없으면 `start()` 가 `CBPeripheralManager` 를 만들지 않고
   `adapterStates` 를 `.unauthorized(canRequest: false)` 로 알립니다. 크래시하지 않습니다.
3. 백그라운드에서도 서비스를 살려 두려면 `UIBackgroundModes` 에 `bluetooth-peripheral` 을 넣습니다.
   Xcode 에서는 Background Modes › "Acts as a Bluetooth LE accessory" 입니다.

`NucodeBleCore` 의 타입(`BLEUUID`, `CharacteristicProperty`, `AdapterState`, `BLEError`)을 같이 쓰므로 두 모듈을 모두 import 합니다.

## 서비스 정의

<!-- snippet: peripheral-gatt -->
```swift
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
```

- 같은 UUID 서비스를 두 번 등록하지 못하고, 한 서비스 안에서 같은 UUID characteristic 을 두 번 쓰지 못합니다(`DUPLICATE_LOCAL_ATTRIBUTE`).
- 권한은 `properties` 로 정합니다. `.read` 가 있으면 읽기, `.writeWithResponse` · `.writeWithoutResponse` 중 하나가 있으면 쓰기를 받습니다.
- 암호화된 링크에서만 받으려면 `readSecurity: .encrypted` · `writeSecurity: .encrypted` · `subscribeSecurity: .encrypted`(Notify · Indicate 켜기)를 줍니다(기본 `.open`). 해당 속성이 없으면 그 값은 무시합니다.
  읽기만 잠그면 페어링하지 않은 central 도 구독해 알림으로 값을 받습니다. 민감한 값이면 세 값을 모두 `.encrypted` 로 둡니다.
  페어링하지 않은 central 이 접근하면 OS 가 페어링을 요청하고, 모듈은 그 요청을 받지 않습니다(`events` 에 남지 않습니다). 페어링 · 본딩은 OS 가 합니다.
  descriptor 에는 보안을 줄 수 없고, 인증(MITM) 수준은 없습니다.
- descriptor 는 사용자 설명(0x2901)과 형식(0x2904)만 됩니다. 그 밖은 `UNSUPPORTED_DESCRIPTOR` 입니다. 구독용 CCCD(0x2902)는 시스템이 만듭니다.
- `value` 는 처음 값이고 512바이트까지입니다. 넘으면 trap 합니다.
- `valueScope` 기본값 `.shared` 는 모든 central 이 값 하나를 같이 씁니다. `.perCentral` 은 central 마다 자기 사본을 둡니다.
- `onRead` 를 주면 읽기 요청마다 그 함수의 값으로 답합니다. 함수는 core 큐에서 동기로 불리므로 빨리 돌아와야 하고, MainActor 상태에 접근하지 못합니다.

## 시작 · 등록 · 광고

<!-- snippet: peripheral-start -->
```swift
// 1. 앱당 하나 만들고 앱 수명 동안 둔다
let peripheral = BLEPeripheralFactory.make()
peripheral.start() // 이때 CBPeripheralManager 가 만들어지고 권한 팝업이 뜬다

// 2. 서비스 등록: OS 등록이 끝나면 돌아온다
try await peripheral.addService(Lab.definition)

// 3. 광고: OS 가 시작을 알리면 돌아온다. localName 은 포그라운드에서만 실린다
try await peripheral.startAdvertising(AdvertiseRequest(serviceUUIDs: [Lab.service], localName: "LAB"))
```

- 권한 팝업은 `start()` 에서 뜹니다. 시점을 고르는 법은 [설치](../install.md#23-권한-팝업-시점)와 같습니다.
- `start()` 전이나 블루투스가 켜지기 전의 `addService` · `startAdvertising` 은 어댑터 판정을 최대 2초 기다린 뒤 `ADAPTER_UNAVAILABLE` 로 실패합니다.
- `addService` 를 여러 번 불러도 하나씩 차례로 등록합니다. 등록한 서비스를 바꾸려면 지우고 다시 등록합니다.
- 광고는 한 번에 하나입니다. 같은 요청으로 다시 부르면 아무 일 없이 성공하고, 다른 요청이면 `ADVERTISING_ALREADY_RUNNING` 입니다. 먼저 `stopAdvertising()` 을 부릅니다.
- 블루투스가 꺼지면 광고는 `advertisingStates` 에서 `.failed(ADVERTISING_STOPPED_BY_ADAPTER)` 가 되고 다시 시작하지 않습니다. 켜진 뒤 앱이 다시 부릅니다.

## 요청과 사건 기록

<!-- snippet: peripheral-events -->
```swift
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
```

- 읽기와 쓰기 요청은 모듈이 자동으로 답합니다. 쓴 값은 저장되어 다음 읽기에 나옵니다.
- `.write` 사건에는 응답 있는 쓰기인지 없는 쓰기인지가 없습니다. iOS 요청 객체에 쓰기 종류가 없기 때문입니다.
- 긴 쓰기는 iOS 가 조각을 합쳐 요청 하나로 줍니다. 사건도 하나입니다.
- 속성에 없는 동작, 범위 밖 offset, 512바이트 초과, 고정 descriptor 쓰기는 모듈이 오류로 답하고 `.errorResponded` 를 남깁니다.
- `events` 는 기록용입니다. 구독한 뒤의 사건만 받고, 버퍼(`BLEPeripheralOptions.eventBufferCapacity`, 기본 256)가 차면 오래된 것부터 버립니다. 상태는 `services` · `centrals` · `advertisingStates` 로 봅니다.

## 값 바꾸기와 알림

<!-- snippet: peripheral-notify -->
```swift
// 값을 바꾸고 구독한 central 에 보낸다. 구독자가 없으면 빈 결과로 성공한다
let result = try await peripheral.notify(Data("tick".utf8), for: Lab.txRef, central: nil)
print("sent to", result.sentTo.count, "failed", result.failed.count)

// 값만 바꾼다(다음 read 에 나온다). 알림은 보내지 않는다
try await peripheral.setValue(Data("idle".utf8), for: Lab.txRef, central: nil)
```

- `central` 을 nil 로 주면 기본값과 모든 사본을 바꿉니다. central 을 주면 그 central 의 사본만 바꿉니다(`.shared` 값에 주면 `INVALID_VALUE_SCOPE`).
- "보냄"(`sentTo`)은 OS 가 보낼 대기열에 받아들였다는 뜻입니다. 상대가 받았다는 뜻이 아닙니다.
- 일부 central 만 실패하면 던지지 않고 `failed` 에 싣습니다. 지정한 central 이 구독하지 않았으면 `NOT_SUBSCRIBED` 입니다.
- 알림은 모듈 안에서 한 번에 하나씩 보냅니다. 호출자가 취소돼도 대기열에 들어간 알림은 끝까지 갑니다.

길이는 모듈이 미리 검사합니다. 넘는 값을 나눠 보내지 않습니다.

<!-- snippet: peripheral-length -->
```swift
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
```

## 끝내기

<!-- snippet: peripheral-stop -->
```swift
await peripheral.stopAdvertising()   // 멱등
await peripheral.removeService(Lab.service)
peripheral.close()                   // 광고를 멈추고 서비스를 지우고 스트림을 끝낸다. 뒤의 명령은 PERIPHERAL_CLOSED
```

`stopAdvertising()` · `removeService(_:)` · `removeAllServices()` 는 `close()` 뒤에도 아무 일 없이 돌아옵니다.

## 제약

| 항목 | 내용 |
|---|---|
| 광고 내용 | iOS 광고 키는 이름(`localName`)과 service UUID 둘뿐입니다. manufacturer data, service data, TX power 는 실을 수 없습니다. |
| 광고 크기 | 첫 광고 28바이트에 service UUID, 남은 칸이나 scan response 10바이트에 이름이 들어갑니다. 필드마다 헤더 2바이트입니다. 넘으면 OS 는 오류 없이 이름을 자르고 UUID 를 줄이므로, 모듈이 시작 전에 `ADVERTISING_DATA_TOO_LARGE` 로 막습니다. |
| 백그라운드 광고 | `localName` 이 빠지고, service UUID 는 Apple 전용 overflow 영역으로 갑니다. 그 UUID 로 스캔하는 iOS central 만 봅니다. Android 의 UUID 스캔 필터에는 걸리지 않습니다. 광고 상태는 그대로 광고 중입니다. |
| 상태 복원 | 지원하지 않습니다. 앱이 끝나면 광고와 서비스가 이어지지 않습니다. |
| central 목록 | `centrals` 는 이 서버에 읽기 · 쓰기 요청이나 구독을 보낸 central 만 담습니다. iOS 에는 central 접속 · 끊김 알림이 없어, 연결만 한 central 은 보이지 않고 끊긴 central 은 남습니다. 블루투스 꺼짐, `removeAllServices()`, `close()` 에서 비웁니다. |
| central ID | `CentralID` 는 앱을 다시 실행하면 같은 central 이라도 바뀝니다. 실행 사이에 저장해 쓰지 않습니다. |
| 무활동 끊김 | iPhone central 은 ATT 활동이 약 30초 없으면 구독 중에도 연결을 끊었습니다. 끊겨도 `centrals` 에 남습니다. |
| 값 길이 | 속성 값은 512바이트까지입니다. `setValue` · `notify` 는 넘으면 `PAYLOAD_TOO_LARGE` 입니다. `notify` 는 대상 중 한 central 의 `maxNotifyLength` 라도 넘으면 아무에게도 보내지 않고 값도 바꾸지 않습니다. |
| 블루투스 다시 켜짐 | 꺼질 때 OS 가 서비스를 지웁니다. 다시 켜지면 모듈이 `services` 의 서비스를 다시 등록합니다. 실패한 서비스는 목록에서 빠지고 `.serviceRestoreFailed` 를 남깁니다. 광고는 다시 시작하지 않습니다. |
| 인스턴스 수 | 한 프로세스에 `BLEPeripheral` 하나만 만듭니다. factory 가 막지는 않습니다. |

## 실패 코드

core 와 같은 뜻의 `ADAPTER_UNAVAILABLE` · `BLE_UNSUPPORTED` · `PERMISSION_DENIED` · `PAYLOAD_TOO_LARGE` · `OPERATION_TIMEOUT` 은 core 코드를 그대로 씁니다.

| 코드 | 뜻 |
|---|---|
| `ADVERTISING_ALREADY_RUNNING` | 다른 요청으로 이미 광고 중 |
| `ADVERTISING_DATA_TOO_LARGE` | 광고 데이터가 크기 한도를 넘음 |
| `ADVERTISING_START_FAILED` | 그 밖의 광고 시작 실패 |
| `ADVERTISING_STOPPED_BY_ADAPTER` | 블루투스가 꺼져 광고가 멈춤 |
| `SERVICE_ADD_FAILED` | OS 가 서비스 등록을 거절 |
| `DUPLICATE_LOCAL_ATTRIBUTE` | 같은 UUID 의 서비스, 또는 한 서비스 안 같은 UUID 의 characteristic |
| `UNSUPPORTED_DESCRIPTOR` | 0x2901 · 0x2904 밖의 descriptor |
| `LOCAL_ATTRIBUTE_NOT_FOUND` | 등록되지 않은 서비스나 characteristic 참조 |
| `INVALID_VALUE_SCOPE` | `.shared` 값에 central 을 지정함 |
| `CENTRAL_NOT_CONNECTED` | 지정한 central 이 `centrals` 에 없음 |
| `NOT_SUBSCRIBED` | 지정한 central 이 구독하지 않음 |
| `PERIPHERAL_CLOSED` | `close()` 뒤의 명령 |
