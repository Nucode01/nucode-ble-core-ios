import Foundation
import NucodeBleCore
@testable import NucodeBlePeripheral

/// `CBPeripheralManager` 를 흉내 내는 가짜. 실기기 동작을 따른다(REVIEW X3):
/// - `poweredOn` 이 아니면 명령을 무시한다(CoreBluetooth 는 API MISUSE 로그만 남긴다).
/// - 광고 중 두 번째 `startAdvertising` 은 `CBErrorDomain` 9 로 실패를 알린다(기기 확인 7).
/// - 시작 알림은 호출 뒤 다른 차례에 온다. `holdStart` 면 시험이 `deliverStart` 로 보낸다.
/// - 블루투스가 꺼지면 광고가 멈추고 OS 가 서비스를 지운다.
/// - `poweredOn` 전 `add` 는 켜진 뒤에도 완료가 오지 않는다(기기 확인 4). 등록 완료는 다른 차례에 온다(`holdAdd` 면 시험이 보낸다).
/// - 완료를 기다리는 중에 `remove`·`removeAllServices`·꺼짐이 오면 그 등록의 완료는 모듈에 오지 않는다(드라이버와 같다).
/// - `updateValue` 는 `queueRoom` 만큼 받고 그 뒤는 false. `drainQueue` 가 비우고 준비 알림을 보낸다.
@BLECoreActor
final class FakePeripheralManager: PeripheralManagerPort {
    weak var delegate: (any PeripheralManagerPortDelegate)?
    var state: CentralPortState
    var authorization: PortAuthorization = .allowedAlways

    var holdStart = false
    private(set) var isAdvertising = false
    private(set) var startCalls: [(localName: String?, serviceUUIDs: [BLEUUID])] = []
    private(set) var stopCalls = 0

    var holdAdd = false
    var addError: PortError?
    private(set) var added: [LocalService] = []
    private(set) var responses: [(token: Int, status: Int, value: Data?)] = []
    private(set) var sent: [(value: Data, central: CentralID)] = []
    private(set) var forgotten: [CentralID] = []
    var queueRoom = Int.max
    private var nextToken = 0
    /// 완료를 기다리는 등록
    private(set) var pending: Set<BLEUUID> = []

    init(state: CentralPortState = .poweredOn) {
        self.state = state
    }

    func startAdvertising(localName: String?, serviceUUIDs: [BLEUUID]) {
        guard state == .poweredOn else { return }
        startCalls.append((localName, serviceUUIDs))
        if isAdvertising {
            later { $0.deliverStart(error: PortError(domain: "CBErrorDomain", code: 9, message: "Advertising has already started.")) }
            return
        }
        if holdStart { return }
        later { $0.deliverStart(error: nil) }
    }

    func stopAdvertising() {
        guard state == .poweredOn else { return }
        stopCalls += 1
        isAdvertising = false
    }

    func add(_ service: LocalService) {
        guard state == .poweredOn else { return }
        pending.insert(service.uuid)
        if holdAdd { return }
        let error = addError
        later { $0.deliverAdd(service, error: error) }
    }

    /// 드라이버처럼 완료를 기다리던 등록도 버린다. 그 등록의 완료는 모듈에 오지 않는다
    func remove(serviceUUID: BLEUUID) {
        added.removeAll { $0.uuid == serviceUUID }
        pending.remove(serviceUUID)
    }

    func removeAllServices() {
        added.removeAll()
        pending.removeAll()
    }

    func respond(to token: Int, status: Int, value: Data?) { responses.append((token, status, value)) }

    func updateValue(_ value: Data, for characteristic: LocalCharacteristicRef, onlyTo central: CentralID) -> Bool? {
        guard added.contains(where: { $0.uuid == characteristic.serviceUUID }) else { return nil }
        guard queueRoom > 0 else { return false }
        queueRoom -= 1
        sent.append((value, central))
        return true
    }

    func forget(_ centrals: [CentralID]) { forgotten += centrals }

    // MARK: 시험 조작

    /// 지운 등록의 완료는 드라이버처럼 넘기지 않는다
    func deliverAdd(_ service: LocalService, error: PortError?) {
        guard pending.remove(service.uuid) != nil else { return }
        if error == nil { added.append(service) }
        delegate?.peripheralManager(self, didAdd: service.uuid, error: error)
    }

    /// 요청을 보내고 token 을 돌려준다
    @discardableResult
    func read(_ ref: LocalCharacteristicRef, from central: PortCentral, offset: Int = 0) -> Int {
        nextToken += 1
        delegate?.peripheralManager(self, didReceiveRead: PortRequest(token: nextToken, central: central, characteristic: ref, offset: offset, value: nil))
        return nextToken
    }

    @discardableResult
    func write(_ writes: [(LocalCharacteristicRef, Data, Int)], from central: PortCentral) -> Int {
        let requests = writes.map { ref, value, offset in
            nextToken += 1
            return PortRequest(token: nextToken, central: central, characteristic: ref, offset: offset, value: value)
        }
        delegate?.peripheralManager(self, didReceiveWrite: requests)
        return requests.first?.token ?? 0
    }

    func subscribe(_ central: PortCentral, _ ref: LocalCharacteristicRef, _ on: Bool = true) {
        if on {
            delegate?.peripheralManager(self, central: central, didSubscribeTo: ref)
        } else {
            delegate?.peripheralManager(self, central: central, didUnsubscribeFrom: ref)
        }
    }

    func drainQueue(room: Int = Int.max) {
        queueRoom = room
        delegate?.peripheralManagerIsReady(toUpdateSubscribers: self)
    }

    func response(_ token: Int) -> (status: Int, value: Data?)? {
        responses.last { $0.token == token }.map { ($0.status, $0.value) }
    }

    func deliverStart(error: PortError?) {
        if error == nil { isAdvertising = true }
        delegate?.peripheralManagerDidStartAdvertising(self, error: error)
    }

    /// 모듈이 모르는 광고가 이미 돈다(OS 상태가 어긋난 경우)
    func markAdvertisingWithoutCallback() {
        isAdvertising = true
    }

    func setState(_ new: CentralPortState) {
        state = new
        if new != .poweredOn {
            isAdvertising = false
            added.removeAll()
            pending.removeAll()
        }
        delegate?.peripheralManagerDidUpdateState(self)
    }

    private func later(_ body: @escaping @BLECoreActor (FakePeripheralManager) -> Void) {
        Task { @BLECoreActor [weak self] in
            guard let self else { return }
            body(self)
        }
    }
}

/// 시험용 peripheral 하나와 그 가짜 manager
@BLECoreActor
final class PeripheralHarness {
    let manager: FakePeripheralManager
    let peripheral: DefaultBLEPeripheral

    /// 시간 배율 0.01: 기한 5000ms 는 50ms, 어댑터 대기 2000ms 는 20ms
    nonisolated static let clock = ScaledClock(scale: 0.01)

    init(
        state: CentralPortState = .poweredOn,
        usageDescription: Bool = true,
        authorization: PortAuthorization = .allowedAlways,
        options: BLEPeripheralOptions = BLEPeripheralOptions(),
        clock: any BLEClock = PeripheralHarness.clock
    ) {
        let manager = FakePeripheralManager(state: state)
        self.manager = manager
        peripheral = DefaultBLEPeripheral(
            options: options,
            environment: BLEEnvironment(hasBluetoothUsageDescription: usageDescription),
            clock: clock,
            authorization: authorization
        ) { manager }
    }

    var runtime: PeripheralRuntime { peripheral.runtime }
}

/// `BLEError` 의 코드. 다른 오류면 nil
func failureCode(_ error: any Error) -> String? {
    (error as? BLEError)?.failure.code.value
}

/// 취소돼도 끝까지 잠자는 시계: 취소 직전에 이미 깨어난 기한 Task 를 재현한다. 배율 0.01
struct UncancellableClock: BLEClock {
    private let base = ScaledClock(scale: 0.01)
    func nowMilliseconds() -> Int { base.nowMilliseconds() }
    func nowNanoseconds() -> Int64 { base.nowNanoseconds() }
    func sleep(milliseconds: Int) async throws {
        let nanoseconds = UInt64(milliseconds) * 10_000
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            DispatchQueue.global().asyncAfter(deadline: .now() + .nanoseconds(Int(nanoseconds))) { done.resume() }
        }
    }
}
