import Foundation
import NucodeBleCore

/// 폰의 광고와 GATT 서버(peripheral 역할). 만들 때는 `BLEPeripheralFactory.make(options:)` 를 쓴다.
///
/// 한 프로세스에 하나만 만든다. 명령은 central 과 같은 core 큐에서 돈다. 실패는 `BLEError` 로 던진다.
/// 앱이 끝나면 광고는 이어지지 않는다(상태 복원 없음).
public protocol BLEPeripheral: AnyObject, Sendable {
    /// peripheral manager 기준 어댑터 상태. central 값과 다를 수 있다.
    /// `start()` 전에는 권한 값으로 낸다: 거부·제한이면 `unauthorized(canRequest: false)`, 아니면 `unknown`
    var adapterStates: AsyncStream<AdapterState> { get }

    /// `idle` · `advertising` · `failed`. 구독하면 현재 값을 먼저 준다
    var advertisingStates: AsyncStream<AdvertisingState> { get }

    /// throw 하지 않는다. 이때 `CBPeripheralManager` 를 만들어 권한 팝업 시점을 앱이 정한다.
    /// 사용 설명 키가 없으면 manager 를 만들지 않고 `unauthorized(canRequest: false)` 를 게시한다
    func start()

    /// 광고를 시작하고 OS 가 시작을 알리면 돌아온다. 같은 요청으로 이미 광고 중이면 아무 일 없이 성공하고,
    /// 다른 요청이면 `ADVERTISING_ALREADY_RUNNING` 을 던진다. 크기를 넘으면 OS 에 넘기기 전에 `ADVERTISING_DATA_TOO_LARGE`.
    /// 블루투스가 꺼지면 광고는 `failed(ADVERTISING_STOPPED_BY_ADAPTER)` 가 되고 다시 시작하지 않는다
    func startAdvertising(_ request: AdvertiseRequest) async throws

    /// 멱등. 상태가 `idle` 이 된다. 시작을 기다리던 호출은 `ADVERTISING_START_FAILED` 를 던진다
    func stopAdvertising() async

    // MARK: GATT 서버

    /// 앱이 등록한 서비스(등록 의도). 블루투스가 꺼져도 남고, 다시 켜지면 모듈이 다시 올린다(실패한 것은 빠지고 `serviceRestoreFailed`)
    var services: AsyncStream<[LocalService]> { get }

    /// 이 서버에 요청이나 구독을 보낸 central. iOS 는 끊김을 몰라 끊긴 central 이 남을 수 있다(`KnownCentral`)
    var centrals: AsyncStream<[KnownCentral]> { get }

    /// 받은 요청·구독·오류 응답·다시 올리기 실패의 기록. 구독한 뒤의 것만 받고, 버퍼가 차면 오래된 것부터 버린다
    var events: AsyncStream<PeripheralEvent> { get }

    /// OS 등록이 끝나면 돌아온다. 여러 번 불러도 하나씩 차례로 등록한다. 블루투스가 켜지기 전이면 켜질 때까지(최대 2초) 기다린다.
    /// 실패: `DUPLICATE_LOCAL_ATTRIBUTE`, `UNSUPPORTED_DESCRIPTOR`, `SERVICE_ADD_FAILED`, `OPERATION_TIMEOUT`, `ADAPTER_UNAVAILABLE`
    func addService(_ service: LocalService) async throws

    /// 멱등. 그 서비스의 사본과 구독도 지운다
    func removeService(_ uuid: BLEUUID) async

    /// 멱등. central 목록도 비운다
    func removeAllServices() async

    /// 값만 바꾸고 알림은 보내지 않는다. `central` 이 nil 이면 기본값과 모든 사본, 지정하면 그 central 의 사본만.
    /// 실패: `LOCAL_ATTRIBUTE_NOT_FOUND`, `PAYLOAD_TOO_LARGE`(512 초과), `INVALID_VALUE_SCOPE`, `CENTRAL_NOT_CONNECTED`
    func setValue(_ value: Data, for characteristic: LocalCharacteristicRef, central: CentralID?) async throws

    /// `setValue` 와 같은 대상의 값을 바꾼 뒤 대상 중 구독한 central 에 하나씩 보낸다.
    /// 값이 대상 중 한 central 의 `maxNotifyLength` 라도 넘으면 아무에게도 보내지 않고 값도 바꾸지 않고 `PAYLOAD_TOO_LARGE`.
    /// 지정한 central 이 구독하지 않았으면 `NOT_SUBSCRIBED`. 일부만 실패하면 던지지 않고 `NotifyResult.failed` 에 싣는다
    func notify(_ value: Data, for characteristic: LocalCharacteristicRef, central: CentralID?) async throws -> NotifyResult

    /// 멱등. 광고를 멈추고 서비스를 지우고 모든 스트림을 끝낸다. 뒤의 명령은 `PERIPHERAL_CLOSED`
    func close()
}
