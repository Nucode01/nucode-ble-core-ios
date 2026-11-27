import Foundation
import NucodeBleCore

/// peripheral 의 명령 입구이자 조립 지점. 어댑터 판정(`AdapterMonitor`), 광고(`AdvertisingController`),
/// GATT 서버(`GattServerController`, `CentralRegistry`, `NotifySender`)를 manager 에 잇는다.
/// manager 는 `start()` 에서 만든다(권한 팝업 시점을 앱이 정한다).
@BLECoreActor
package final class PeripheralRuntime: PeripheralManagerPortDelegate {
    package let adapter: AdapterMonitor
    package let advertising: AdvertisingController
    package let gatt: GattServerController
    package let notifier: NotifySender
    package let eventBufferCapacity: Int
    private let environment: BLEEnvironment
    private let managerFactory: @BLECoreActor () -> any PeripheralManagerPort
    private var manager: (any PeripheralManagerPort)?
    private var started = false
    private var isClosed = false

    package init(
        options: BLEPeripheralOptions,
        environment: BLEEnvironment,
        clock: any BLEClock,
        authorization: PortAuthorization,
        managerFactory: @escaping @BLECoreActor () -> any PeripheralManagerPort
    ) {
        self.environment = environment
        self.managerFactory = managerFactory
        adapter = AdapterMonitor(clock: clock, closedFailure: AdvertisingCore.closedFailure)
        advertising = AdvertisingController(clock: clock, timeoutMilliseconds: options.operationTimeoutMilliseconds)
        let registry = CentralRegistry()
        gatt = GattServerController(clock: clock, timeoutMilliseconds: options.operationTimeoutMilliseconds, registry: registry)
        notifier = NotifySender(clock: clock, timeoutMilliseconds: options.operationTimeoutMilliseconds, registry: registry)
        notifier.hasAttribute = { [gatt] ref in gatt.characteristic(ref) != nil }
        eventBufferCapacity = options.eventBufferCapacity
        adapter.publishBeforeStart(authorization: authorization)
    }

    // MARK: 시작

    /// throw 하지 않는다. 두 번째부터는 무동작. manager 생성은 맨 마지막이다
    package func start() {
        guard !started, !isClosed else { return }
        started = true
        guard environment.hasBluetoothUsageDescription else {
            adapter.publishMissingUsageDescription()
            return
        }
        let manager = managerFactory()
        manager.delegate = self
        self.manager = manager
        advertising.attach(manager)
        gatt.attach(manager)
        notifier.attach(manager)
        adapter.attach(manager)
        gatt.adapterChanged(adapter.current)
    }

    // MARK: 명령 입구

    /// 순서는 Android 와 같다: 닫힘 → 이미 광고 중인 요청 → 크기 → 어댑터 판정 → (대기 뒤) 닫힘·어댑터 재확인 → 플랫폼.
    /// 재확인과 플랫폼 호출 사이에는 `await` 가 없다.
    package func startAdvertising(_ request: AdvertiseRequest) async throws {
        guard !isClosed else { throw Self.closedError }
        switch advertising.admission(request) {
        case .alreadyAdvertising: return
        case .rejected(let failure): throw BLEError(failure: failure)
        case .proceed: break
        }
        if let failure = AdvertisingPayload.validate(request) { throw BLEError(failure: failure) }
        let stopEpoch = advertising.stopEpoch
        let gate = adapter.gate()
        try await withTaskCancellationHandler {
            try await gate.value()
        } onCancel: {
            Task { @BLECoreActor in gate.cancel() }
        }
        guard !isClosed else { throw Self.closedError }
        if let failure = AdapterCore.recheck(adapter.current) { throw BLEError(failure: failure) }
        let (caller, waiter) = advertising.start(request, stopEpoch: stopEpoch)
        try await withTaskCancellationHandler {
            try await waiter.value()
        } onCancel: {
            Task { @BLECoreActor [advertising] in advertising.cancel(caller) }
        }
    }

    /// 멱등. 닫힌 뒤에도 성공이다
    package func stopAdvertising() {
        advertising.stop()
    }

    // MARK: GATT 서버 입구

    /// 순서: 닫힘 → 정의 검사 → 어댑터 판정 → (대기 뒤) 닫힘·어댑터 재확인 → 등록 차례
    package func addService(_ service: LocalService) async throws {
        guard !isClosed else { throw Self.closedError }
        if let failure = gatt.validate(service) { throw BLEError(failure: failure) }
        let gate = adapter.gate()
        try await withTaskCancellationHandler {
            try await gate.value()
        } onCancel: {
            Task { @BLECoreActor in gate.cancel() }
        }
        guard !isClosed else { throw Self.closedError }
        if let failure = AdapterCore.recheck(adapter.current) { throw BLEError(failure: failure) }
        try await gatt.add(service).value()
    }

    package func removeService(_ uuid: BLEUUID) {
        guard !isClosed else { return }
        gatt.remove(serviceUUID: uuid)
    }

    package func removeAllServices() {
        guard !isClosed else { return }
        gatt.removeAll()
    }

    package func setValue(_ value: Data, for ref: LocalCharacteristicRef, central: CentralID?) throws {
        guard !isClosed else { throw Self.closedError }
        if let failure = gatt.checkTarget(ref, value: value, central: central) { throw BLEError(failure: failure) }
        gatt.store(ref, value: value, central: central)
    }

    /// 검사(A4 길이 포함)를 모두 지난 뒤에만 값을 바꾸고 대기열에 넣는다. 대기는 마지막 줄 하나다
    package func notify(_ value: Data, for ref: LocalCharacteristicRef, central: CentralID?) async throws -> NotifyResult {
        guard !isClosed else { throw Self.closedError }
        if let failure = gatt.checkTarget(ref, value: value, central: central) { throw BLEError(failure: failure) }
        let targets: [KnownCentral]
        if let central {
            guard gatt.registry.isSubscribed(central, to: ref) else {
                throw BLEError(failure: BLEFailure(code: .notSubscribed, message: "구독하지 않은 central: \(central)"))
            }
            targets = gatt.registry.known.filter { $0.id == central }
        } else {
            targets = gatt.registry.known.filter { $0.subscriptions.contains(ref) }
        }
        if let short = targets.first(where: { value.count > $0.maxNotifyLength }) {
            throw BLEError(failure: BLEFailure(
                code: .payloadTooLarge,
                message: "값 \(value.count)바이트 > \(short.id) 의 maxNotifyLength \(short.maxNotifyLength)"
            ))
        }
        gatt.store(ref, value: value, central: central)
        if targets.isEmpty { return NotifyResult(sentTo: [], failed: [:]) }
        return try await notifier.enqueue(value, for: ref, to: targets.map(\.id)).value()
    }

    /// 멱등. 광고를 멈추고 기다리던 명령을 `PERIPHERAL_CLOSED` 로 끝낸 뒤 서비스를 지우고 모든 흐름을 닫는다
    package func close() {
        guard !isClosed else { return }
        isClosed = true
        notifier.close()
        gatt.close()
        advertising.close()
        adapter.close()
        manager?.delegate = nil
        manager = nil
    }

    private static let closedError = BLEError(failure: AdvertisingCore.closedFailure)

    // MARK: PeripheralManagerPortDelegate

    package func peripheralManagerDidUpdateState(_ manager: any PeripheralManagerPort) {
        adapter.refresh()
        let current = adapter.current
        advertising.adapterChanged(current)
        if current != .ready { notifier.adapterLost() }
        gatt.adapterChanged(current)
    }

    package func peripheralManagerDidStartAdvertising(_ manager: any PeripheralManagerPort, error: PortError?) {
        advertising.didStartAdvertising(error: error)
    }

    package func peripheralManager(_ manager: any PeripheralManagerPort, didAdd serviceUUID: BLEUUID, error: PortError?) {
        gatt.didAdd(serviceUUID: serviceUUID, error: error)
    }

    package func peripheralManager(_ manager: any PeripheralManagerPort, didReceiveRead request: PortRequest) {
        gatt.didReceiveRead(request)
    }

    package func peripheralManager(_ manager: any PeripheralManagerPort, didReceiveWrite requests: [PortRequest]) {
        gatt.didReceiveWrite(requests)
    }

    package func peripheralManager(_ manager: any PeripheralManagerPort, central: PortCentral, didSubscribeTo characteristic: LocalCharacteristicRef) {
        gatt.didSubscribe(central, characteristic, true)
    }

    package func peripheralManager(_ manager: any PeripheralManagerPort, central: PortCentral, didUnsubscribeFrom characteristic: LocalCharacteristicRef) {
        gatt.didSubscribe(central, characteristic, false)
    }

    package func peripheralManagerIsReady(toUpdateSubscribers manager: any PeripheralManagerPort) {
        notifier.isReadyToUpdate()
    }
}
