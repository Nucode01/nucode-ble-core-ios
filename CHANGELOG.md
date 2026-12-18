# Changelog

## 0.10.0 (2026-12-18)

`BLEOptions` 에 작업 기한 인자가 생겨 minor 를 올렸다. 기존 `BLEOptions(restoreIdentifier:)` 호출은 그대로 컴파일된다. `NucodeBlePeripheral` 은 바뀌지 않았다.

### Added

- `BLEOptions.operationTimeoutMilliseconds`(CANDIDATE-39): 작업 기한(밀리초, 기본 5000). Android `BleConfig.operationTimeoutMillis` 와 같은 뜻이다.
  - GATT 작업 하나(write 는 조각마다)의 `OPERATION_TIMEOUT` 과 `readRSSI()` 의 `RSSI_READ_TIMEOUT` 기한이 이 값을 쓴다. 플랫폼에 보낸 때부터 센다.
  - 0 이하는 `init` 에서 trap 한다(프로그래머 오류). Android `BleConfig` 의 `require` 와 같다.
  - RSSI 요청 차례는 프로세스 공용이다. 기한은 그 요청을 보낸 client 의 값이다.
  - 링크 · 탐색 · 설정 · 해제 정리 기한은 바꿀 수 없다. 작업별 기한은 없다(CANDIDATE-1).

## 0.9.0 (2026-12-18)

`LocalCharacteristic` 에 속성 보안 인자가 생겨 minor 를 올렸다. `NucodeBleCore` 의 공개 API 는 바뀌지 않았다.

### Added

- `NucodeBlePeripheral` 속성 보안: `LocalCharacteristic` 의 `readSecurity` · `writeSecurity` · `subscribeSecurity`(`AttributeSecurity`, `.open` 기본 · `.encrypted`). 생성자 끝의 기본값 인자라 기존 호출은 그대로 컴파일된다.
  - `.encrypted` 는 CoreBluetooth `.readEncryptionRequired` · `.writeEncryptionRequired` 로 올린다. 해당 속성(Read, Write 둘 중 하나)이 없으면 그 값은 무시한다.
  - `subscribeSecurity: .encrypted` 는 `.notify` · `.indicate` 옆에 `.notifyEncryptionRequired` · `.indicateEncryptionRequired` 를 더한다. 둘 다 없으면 무시한다.
  - 읽기만 잠그면 페어링하지 않은 central 도 구독해 알림으로 값을 받는다(iPhone 대상 기기 확인). 민감한 값이면 세 값을 모두 `.encrypted` 로 둔다.
  - 페어링하지 않은 central 의 접근에는 OS 가 페어링을 요청하고, 모듈은 그 요청을 받지 않는다. 페어링 · 본딩은 OS 가 한다.
  - descriptor 보안과 인증(MITM) 수준은 없다. `CBMutableDescriptor` 에 권한이 없다.
- 측정 프로브: `PeripheralProbes` 의 `testSecurityTarget`. 암호화 characteristic 에 페어링하지 않은 central 이 접근할 때 모듈이 받은 사건을 남긴다.
- 기기 확인 범위: 페어링하지 않은 Android central 의 거절은 iPhone 대상에서 확인했다(A 읽기 · 쓰기와 B 구독은 모듈에 오지 않고, 대조군 C 구독은 왔다). 페어링 팝업 승인 뒤의 성공은 확인하지 않았다.

## 0.8.0 (2026-12-15)

add-on product `NucodeBlePeripheral` 이 생겨 minor 를 올렸다. `NucodeBleCore` 의 공개 API 는 바뀌지 않았다.

### Added

- add-on product `NucodeBlePeripheral`: 폰의 광고와 GATT 서버(peripheral 역할). `NucodeBleCore` 에 의존하고, `NucodeBleCore` 만 쓰는 앱에는 영향이 없다. 사용법과 제약은 [폰을 peripheral 로 쓰기](guide/recipes/peripheral.md)에 있다.
  - 진입점 `BLEPeripheralFactory.make(options:)` → `BLEPeripheral`. `start()` 에서 `CBPeripheralManager` 를 만들어 권한 팝업 시점을 앱이 정한다.
  - 광고: `startAdvertising(_:)` · `stopAdvertising()`, 상태 `advertisingStates`. 광고 키는 service UUID 와 `localName`(포그라운드 한정)뿐이다. 크기를 시작 전에 계산해 넘으면 `ADVERTISING_DATA_TOO_LARGE` 로 막는다.
  - GATT 서버: `addService(_:)` · `removeService(_:)` · `removeAllServices()`, `LocalService` · `LocalCharacteristic`(`valueScope`, `onRead`, 0x2901 · 0x2904 descriptor). 읽기 · 쓰기 요청에 모듈이 자동으로 답한다.
  - 값과 알림: `setValue(_:for:central:)` · `notify(_:for:central:)` → `NotifyResult`. 알림은 모듈 안 대기열로 하나씩 보내고, `maxNotifyLength` 를 넘으면 보내지 않는다.
  - 관찰: `adapterStates`(peripheral manager 기준) · `services` · `centrals`(요청이나 구독을 보낸 central) · `events`(요청 · 구독 · 오류 응답 · 다시 등록 실패 기록).
  - 블루투스가 다시 켜지면 등록한 서비스를 다시 올린다. 광고는 다시 시작하지 않는다. 상태 복원은 지원하지 않는다.
  - 실패 코드 12개: `ADVERTISING_ALREADY_RUNNING` · `ADVERTISING_DATA_TOO_LARGE` · `ADVERTISING_START_FAILED` · `ADVERTISING_STOPPED_BY_ADAPTER` · `SERVICE_ADD_FAILED` · `DUPLICATE_LOCAL_ATTRIBUTE` · `UNSUPPORTED_DESCRIPTOR` · `LOCAL_ATTRIBUTE_NOT_FOUND` · `INVALID_VALUE_SCOPE` · `CENTRAL_NOT_CONNECTED` · `NOT_SUBSCRIBED` · `PERIPHERAL_CLOSED`. Android 판과 같은 코드다.

## 0.7.0 (2026-11-11)

`ScanResult` 공개 생성자에 필수 인자가 생겨 minor 를 올렸다(Breaking).

### Breaking changes

- `ScanResult.timestampNanos: Int64` 가 생겼다(CANDIDATE-36c). 생성자 마지막 인자이고 기본값이 없다.
  - **가짜 작성자 영향**: `ScanResult(peripheralID:rssi:advertisement:)` 를 직접 만드는 앱 시험·가짜는 컴파일이 깨진다. 시각을 넘긴다.

```swift
ScanResult(peripheralID: id, rssi: -50, advertisement: ad, timestampNanos: 0)
```

### Added

- `ScanResult.timestampNanos`: 결과를 받은 시각(나노초). 결과 사이의 시간 차이에만 쓴다.
  - CoreBluetooth 는 시각을 주지 않는다. 코어가 `didDiscover` 콜백 때 단조 시계(`ContinuousClock`, 잠든 시간 포함)를 읽는다.
  - 컨트롤러 수신 시각이 아니라 콜백 시각이라 큐 지연만큼 늦다. 기준점은 프로세스마다 다르다.
  - Android 값(`elapsedRealtimeNanos` 기준)과 기준이 달라 서로 비교하지 않는다.
- 계약 러너: 값 레인 `scanTime`(`none`·`ok`·`flat`·`back`)과 draft 시나리오 `scan-time-increases`. sim 과 iPhone XR 에서 PASS 했다(nRF52840 peripheral_uart 펌웨어 abab6e4, `scanTime` none → ok).
- 측정 프로브: `DeviceTests` 의 scheme `ScanIntervalProbe`. lowLatency 10초 동안 받은 결과 수와 간격을 `PROBE|ios|scanInterval` 줄로 낸다. 계약 실행에는 들어가지 않는다.

## 0.6.0 (2026-11-03)

### Breaking changes

- `BLESession.readRSSI()` 가 생겼다(CANDIDATE-34). Android `BleSession.readRssi` 와 같은 뜻이다.
  - **fake session 작성자 영향**: `BLESession` 을 직접 구현한 가짜는 컴파일이 깨진다. 함수를 더한다.
  - 저장소 안 예: `Samples/Demo/Tests` 의 `FakeSession`. Demo 가 0.2.2 고정을 풀 때 깨진다.

```swift
func readRSSI() async throws -> Int { -50 }
```

### Added

- `readRSSI() async throws -> Int`: Ready 세션의 RSSI(dBm)를 한 번 읽는다. 주기 읽기는 앱이 한다.
  - GATT 큐 밖이다. 진행 중인 write 를 기다리지 않고 늦추지도 않는다.
  - 플랫폼 RSSI 요청은 프로세스 전체에서 한 번에 하나다. 같은 기기의 겹친 호출은 요청 하나의 결과를 나눠 받고, 다른 기기의 호출은 차례를 기다린다.
  - 진입 검사는 닫힘 `CLIENT_CLOSED` → 어댑터 → Ready 아님 `NOT_READY` 다(contract/states.md §5 의 1~3).
  - 대기 · 진행 중 해제 · 링크 유실은 `OPERATION_INVALIDATED`, close 는 `CLIENT_CLOSED`, CoreBluetooth 오류는 `GATT_STATUS_FAILED` 다. 호출자 취소는 그 호출만 끝낸다.
  - 값은 CoreBluetooth 가 준 그대로다. 127(측정 못함)도 버리지 않는다.
- 실패 코드 `RSSI_READ_TIMEOUT`(`operation`, `transientMayHelp`): 플랫폼에 보낸 때부터 5초 안에 답이 없다. 세션을 끊지 않는다(`OPERATION_TIMEOUT` 과 다르다).
- 계약 시나리오: sim 49개 PASS. RSSI 3개(`read-rssi-when-ready` · `read-rssi-during-write` · `read-rssi-cancel-then-read`)를 포함한다.
  실기기 실행은 아직 하지 않았다. CoreBluetooth 가 RSSI 요청을 ATT 작업 뒤에 줄 세우는지는 기기에서 본다.

## 0.5.0 (2026-10-26)

### Breaking changes

- `BLESession.readDescriptor(_:)`·`BLESession.writeDescriptor(_:_:)` 가 생겼다(CANDIDATE-32). Android `BleSession.readDescriptor`·`writeDescriptor` 와 같은 뜻이다.
  - **fake session 작성자 영향**: `BLESession` 을 직접 구현한 가짜는 컴파일이 깨진다. 두 함수를 더한다.
  - 저장소 안 예: `Samples/Demo/Tests` 의 `FakeSession`. Demo 가 0.2.2 고정을 풀 때 깨진다.

```swift
func readDescriptor(_ descriptor: DescriptorRef) async throws -> Data { Data() }
func writeDescriptor(_ descriptor: DescriptorRef, _ value: Data) async throws {}
```

### Added

- `DescriptorRef(characteristic:uuid:instanceIndex:)`(기본 0)와 `GATTCharacteristic.descriptors`(탐색 순서). Ready 시점의 `services` 에는 descriptor 가 채워져 있다.
  - `GATTCharacteristic(ref:properties:)` 는 그대로 컴파일된다(`descriptors` 기본값 `[]`).
  - iOS 는 characteristic 마다 `discoverDescriptors(for:)` 를 불러 Ready 가 그만큼 늦어진다. descriptor 탐색이 실패하면 `SERVICE_DISCOVERY_FAILED` 다.
- descriptor read · write 는 characteristic read · write 와 같은 큐 · 기한 · 끊김 규칙과 진입 검사 순서를 따른다(contract/states.md §5).
  - 탐색 결과에 없는 참조는 `CHARACTERISTIC_NOT_FOUND` 다.
  - write 는 응답 있는 쓰기 한 번이고 나누지 않는다. 512바이트를 넘으면 `PAYLOAD_TOO_LARGE` 다.
- 실패 코드 `DESCRIPTOR_WRITE_NOT_ALLOWED`(`attribute`, `never`, iOS 전용): CCCD(0x2902)에 `writeDescriptor` 하면 플랫폼 호출 전에 던진다.
  구독 상태는 바뀌지 않는다. iOS 는 CCCD 를 `subscribe`·`unsubscribe` 로만 바꾼다(Android 는 CCCD 쓰기를 받는다).
- 값은 원본 bytes 다. `CBDescriptor.value` 의 숫자(0x2900·0x2902·0x2903)는 2바이트 little-endian, 문자열(0x2901)은 UTF-8 로 다시 인코딩한다.
  기기가 0x2901 에 UTF-8 이 아닌 bytes 를 넣었으면 원본을 잃는다(iOS 한계).
- 계약 시나리오: sim 46개 PASS. descriptor 4개(`descriptors-discovered`·`descriptor-read-write`·`descriptor-read-during-link-loss`·`descriptor-cccd-write-rejected`)를 포함한다.
  실기기 실행은 아직 하지 않았다.

## 0.4.0 (2026-10-22)

### Breaking changes

- `BLESession` 에 `writeLimits: AsyncStream<WriteLimits?>` 가 생겼다(CANDIDATE-5). Android `BleSession.writeLimits` 와 같은 뜻이다.
  - 값은 방식별로 코어가 write 를 나눌 때 쓰는 최대 바이트다(`WriteLimits.withResponse` · `withoutResponse`). 자동 나누기의 조각 크기와 `.disabled` · `.fixed` 의 한도가 이 값이다.
  - Ready 게시 직전에 정해 연결 동안 바꾸지 않는다. Ready 를 떠나면(Disconnecting · Recovering · Disconnected) `nil` 이다. client 를 닫아도 `nil` 로 끝난다.
  - **fake session 작성자 영향**: `BLESession` 을 직접 구현한 가짜는 컴파일이 깨진다(저장소 안 예: `Samples/Demo/Tests` 의 `FakeSession`, Demo 가 0.2.2 고정을 풀 때). 프로퍼티를 더한다.

```swift
var writeLimits: AsyncStream<WriteLimits?> {
    AsyncStream { $0.yield(WriteLimits(withResponse: 182, withoutResponse: 182)) }
}
```

## 0.3.0 (2026-10-12)

### Breaking changes

- `BLEClient` 가 클래스에서 protocol(`public protocol BLEClient: AnyObject, Sendable`)로 바뀌었다. 계약 문서 api-contract §BLEClient 와 Android `BleClient` 와 같은 모양이다.
  - 생성은 `BLEClientFactory.make(options:)` 로 하고, 보관 타입은 `any BLEClient` 다. 구현 클래스(`DefaultBLEClient`)는 공개하지 않는다.
  - 같은 복원 identifier 로 프로세스 안에서 두 번 만들면 trap 하는 것은 이전과 같다(이제 factory 가 점유한다).
  - 동작은 같다(`swift test`, 계약 시나리오 sim 39개 PASS). d4aaf8e 뒤 iPhone XR 실기기 계약 실행에서 시나리오 24개가 모두 PASS 했다.

```swift
// 이전
let client = BLEClient()
let restoring = BLEClient(options: options)
// 이후
let client: any BLEClient = BLEClientFactory.make()
let restoring: any BLEClient = BLEClientFactory.make(options: options)
```

- 앱 시험에서 client 를 가짜로 바꿔 끼울 수 있다. `guide/recipes/app-integration.md` 레시피 "시험에서 client 바꿔 끼우기" 참고.

- `GATTCharacteristic` 에 `properties: Set<CharacteristicProperty>` 가 생겼다(CANDIDATE-30). Android `GattCharacteristic.properties` 와 같은 5종(`read`·`writeWithResponse`·`writeWithoutResponse`·`notify`·`indicate`)이다.
  - `init(ref:)` 를 없앴다. `init(ref:properties:)` 만 있다. 빈 집합 기본값은 "모름"과 "없음"을 가리지 못해서 두지 않는다.
  - **fake client 작성자 영향**: 앱 시험의 가짜 client 가 `GATTCharacteristic(ref:)` 로 만들었다면 컴파일이 깨진다. `properties:` 를 넘긴다.
  - `properties` 도 `Hashable` 비교 대상이다. ref 가 같아도 properties 가 다르면 다른 값이다.
  - 정보 제공용이다. 코어는 이 값으로 read·write·subscribe 를 거르지 않는다(잘못 광고하는 기기가 있다). 거르기는 앱이 한다.
  - iOS GATT 캐시가 옛 properties 를 돌려줄 수 있다(알려진 한계).

```swift
// 이전
GATTCharacteristic(ref: ref)
// 이후
GATTCharacteristic(ref: ref, properties: [.read, .notify])
```

## 0.2.2 (2026-10-01)

공개 API 는 0.2.0 과 같다(`swift package diagnose-api-breaking-changes 0.2.0`). 실패 코드 값의 뜻이 바뀐다.

### Breaking changes (코드 뜻)

- read·write·subscribe 의 진입 검사를 Android 와 같은 순서로 맞췄다(contract/states.md §5 명령 진입 검사 순서):
  닫힘 `CLIENT_CLOSED` → 어댑터(`ADAPTER_UNAVAILABLE`·`PERMISSION_DENIED`·`BLE_UNSUPPORTED`, `.unknown` 이면 connect 와 같이 최대 2000ms 판정 대기)
  → 세션이 Ready 아님 `NOT_READY` → 참조 없음 `CHARACTERISTIC_NOT_FOUND`.
  - 연결 전·`Disconnected`·`Disconnecting`·`Recovering`, 링크 유실 뒤 원인 확정 창(1000ms, 공개 상태는 아직 `Ready`)에서 이전에는
    `NOT_CONNECTED` 였고 이제 `NOT_READY` 다.
  - 블루투스가 꺼진 뒤의 명령은 이전에는 `NOT_CONNECTED` 였고 이제 `ADAPTER_UNAVAILABLE` 이다.
  - `NOT_CONNECTED` 로 분기하던 앱은 `NOT_READY`(연결 문제)와 `ADAPTER_UNAVAILABLE`(환경)로 옮긴다. `NOT_CONNECTED` 는 진입 검사에서 더 나지 않는다.
  - unsubscribe 는 그대로다(닫힘만 거절하고 의도를 먼저 지우는 best-effort).
- `Samples/ManualTest` 점검 2 는 꺼진 채 read 도 `ADAPTER_UNAVAILABLE` 만 통과로 본다.

### Documentation

- `guide/`: 개발자 가이드(설치·개념·레시피·문제 해결). 예시는 `guide/Snippets` 패키지로 컴파일을 확인하고 `guide/check_snippets.py` 로 문서와 대조한다.

## 0.2.1 (2026-09-30)

공개 API 는 0.2.0 과 같다(`swift package diagnose-api-breaking-changes 0.2.0`, `package` 선언 1건은 `api-breakage-allowlist.txt`).
계약 시나리오 36개(sim), 실기기 두 대 기록 비교 23개 일치, iPhone XR 수동 시험 체크리스트 9개(블루투스 끄고 켜기·비행기 모드·재부팅·상태 복원 포함)를
`Samples/ManualTest/auto/run-checklist.sh` 로 확인했다.

### Fixes

- Ready 이후 링크가 끊긴 직후 블루투스를 끄면 재연결 대기가 실패로 끝나 `Disconnected(Failed:LINK_FAILED)` 가 되고, 블루투스를 다시 켜도
  autoReconnect 세션이 다시 연결하지 않던 문제를 고쳤다. 링크 유실이나 재연결 대기 실패 뒤 1000ms 안에 어댑터가 꺼지면 `ADAPTER_UNAVAILABLE` 로 끝나고
  어댑터가 돌아올 때 한 번 다시 연결한다. 진짜 링크 실패는 최대 1000ms 늦게 알려진다.
- 블루투스가 꺼진 동안 `connect()` 를 부르면 어댑터 복귀 때의 재연결 예약이 지워지던 문제를 고쳤다.
- 상태 복원으로 돌려받은 미등록 기기의 연결을 poweredOn 전에 끊으려다 무시되어, 세션 없는 연결이 기기를 붙잡고 스캔에 보이지 않던 문제를 고쳤다.
  이제 첫 poweredOn 에서 끊는다.

### Internal

- 연결 상태 전이, GATT 큐 규칙, 스캔 수명, 어댑터 판정을 순수 Core 로 옮기고, Ports 와 Driver 를 나누고, 구체 드라이버 생성은 Factory(공개 init)에서만 한다.
  시간은 `BLEClock` 포트로만 쓴다. 이 구조는 `ArchitectureRulesTests` 가 지킨다.
- `Samples/ManualTest`: DDD 구조의 수동 시험 앱과 체크리스트 자동 판정·실기기 자동 실행.

## 0.2.0 (2026-09-30)

첫 릴리스. Android 0.2.0 과 같은 계약(nucode-ble-core `contract/`)을 따르는 CoreBluetooth 구현.
iOS 17, `@BLECoreActor` 격리, 상태 복원(`BLEOptions.restoreIdentifier`, `register`) 지원. 블루투스 켜고 끄기·재부팅 수동 시험은 하지 않고 태그했다.
