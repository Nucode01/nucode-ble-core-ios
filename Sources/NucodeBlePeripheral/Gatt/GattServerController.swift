import Foundation
import NucodeBleCore

/// GATT 서버의 서비스·값·등록 차례의 유일한 주인(peripheral-api.md §5.1~§5.3).
/// `add`·`remove`·`respond` 를 부르는 곳은 여기뿐이다(알림은 `NotifySender`).
/// 근거: 앱 명령, OS 등록 완료, 요청 콜백, 어댑터 꺼짐·켜짐(다시 올리기, A1), close 가 같은 서비스 목록과 값을 바꾼다.
@BLECoreActor
package final class GattServerController {
    package let services = StateBroadcaster<[LocalService]>([])
    package let events = EventHub<PeripheralEvent>()
    package let registry: CentralRegistry

    private let clock: any BLEClock
    private let timeoutMilliseconds: Int
    private var manager: (any PeripheralManagerPort)?
    private var table = LocalAttributeTable()
    /// `shared` 값과 `perCentral` 의 기본값
    private var values: [LocalCharacteristicRef: Data] = [:]

    /// 등록 하나. `waiter` 가 nil 이면 블루투스가 다시 켜져 모듈이 다시 올리는 것이다
    private struct Registration {
        let service: LocalService
        let waiter: Waiter<Void>?
        /// close 가 끝낸 등록
        var closed: BLEFailure?
    }

    private var queue: [Registration] = []
    private var inFlight: Registration?
    private var timer: Task<Void, Never>?
    private var isReady = false
    private var isClosed = false

    package init(clock: any BLEClock, timeoutMilliseconds: Int, registry: CentralRegistry) {
        self.clock = clock
        self.timeoutMilliseconds = timeoutMilliseconds
        self.registry = registry
    }

    package func attach(_ manager: any PeripheralManagerPort) {
        self.manager = manager
    }

    // MARK: 서비스 명령

    /// 등록 전 검사. 등록됐거나 등록을 기다리는 서비스와 UUID 가 겹치면 거절한다
    package func validate(_ service: LocalService) -> BLEFailure? {
        var taken = Set(table.services.map(\.uuid))
        for registration in queue + (inFlight.map { [$0] } ?? []) where registration.waiter != nil {
            taken.insert(registration.service.uuid)
        }
        return LocalAttributeTable.validate(service, taken: taken)
    }

    /// 어댑터 판정 뒤 동기로 부른다. 한 번에 하나씩 OS 에 올린다
    package func add(_ service: LocalService) -> Waiter<Void> {
        let waiter = Waiter<Void>()
        if isClosed {
            waiter.resolve(.failure(BLEError(failure: AdvertisingCore.closedFailure)))
            return waiter
        }
        if let failure = validate(service) {
            waiter.resolve(.failure(BLEError(failure: failure)))
            return waiter
        }
        queue.append(Registration(service: service, waiter: waiter))
        pump()
        return waiter
    }

    /// 멱등. 그 서비스의 사본과 구독도 지운다
    package func remove(serviceUUID: BLEUUID) {
        // 아직 OS 에 넘기지 않은 등록은 올렸다 바로 지운 것과 같게 성공으로 끝낸다
        for registration in queue where registration.service.uuid == serviceUUID {
            registration.waiter?.resolve(.success(()))
        }
        queue.removeAll { $0.service.uuid == serviceUUID }
        if inFlight?.service.uuid == serviceUUID {
            // 드라이버는 지운 등록의 완료를 넘기지 않는다(늦게 온 완료는 OS 에서 지운다). 기다리지 않고 여기서 끝낸다
            manager?.remove(serviceUUID: serviceUUID)
            abandonInFlight()
        }
        guard let service = table.remove(serviceUUID: serviceUUID) else { return }
        manager?.remove(serviceUUID: serviceUUID)
        let refs = Self.refs(of: service)
        for ref in refs { values[ref] = nil }
        registry.forget(refs: refs)
        services.send(table.services)
    }

    /// 멱등. 등록을 기다리던 것도 끝내고 central 목록을 비운다. `closing` 이면 기다리던 등록은 `PERIPHERAL_CLOSED`
    package func removeAll(closing: Bool = false) {
        let outcome: Result<Void, any Error> = closing ? .failure(BLEError(failure: AdvertisingCore.closedFailure)) : .success(())
        for registration in queue { registration.waiter?.resolve(outcome) }
        queue.removeAll()
        if closing { inFlight?.closed = AdvertisingCore.closedFailure }
        let hadServices = !table.services.isEmpty
        table.removeAll()
        values.removeAll()
        manager?.removeAllServices()
        // 드라이버는 지운 등록의 완료를 넘기지 않는다. 기다리지 않고 여기서 끝낸다(close 는 기다리던 등록을 직접 끝낸다)
        if !closing { abandonInFlight() }
        manager?.forget(registry.removeAll())
        if hadServices { services.send([]) }
    }

    // MARK: 값

    package func characteristic(_ ref: LocalCharacteristicRef) -> LocalCharacteristic? { table.characteristic(ref) }

    /// `setValue`·`notify` 공통 검사(Android `ValueCommands.resolve` 와 같은 순서): 참조 → 범위 → 512 → central.
    package func checkTarget(_ ref: LocalCharacteristicRef, value: Data, central: CentralID?) -> BLEFailure? {
        guard let characteristic = table.characteristic(ref) else {
            return BLEFailure(code: .localAttributeNotFound, message: "등록되지 않은 characteristic: \(ref.serviceUUID)/\(ref.characteristicUUID)")
        }
        if central != nil, characteristic.valueScope == .shared {
            return BLEFailure(code: .invalidValueScope, message: "shared 값에는 central 을 지정하지 않는다")
        }
        if value.count > LocalCharacteristic.maxAttributeBytes {
            return BLEFailure(code: .payloadTooLarge, message: "값 \(value.count)바이트 > \(LocalCharacteristic.maxAttributeBytes)")
        }
        if let central, !registry.contains(central) {
            return BLEFailure(code: .centralNotConnected, message: "요청이나 구독을 보낸 적 없는 central: \(central)")
        }
        return nil
    }

    /// `notify` 의 대상 판단(Android `ValueCommands` 와 같은 순서): `checkTarget` → 지정 central 의 구독 → 대상 고르기 → 대상별 `maxNotifyLength`
    package func notifyTargets(_ ref: LocalCharacteristicRef, value: Data, central: CentralID?) -> Result<[CentralID], BLEError> {
        if let failure = checkTarget(ref, value: value, central: central) { return .failure(BLEError(failure: failure)) }
        let targets: [KnownCentral]
        if let central {
            guard registry.isSubscribed(central, to: ref) else {
                return .failure(BLEError(failure: BLEFailure(code: .notSubscribed, message: "구독하지 않은 central: \(central)")))
            }
            targets = registry.known.filter { $0.id == central }
        } else {
            targets = registry.known.filter { $0.subscriptions.contains(ref) }
        }
        if let short = targets.first(where: { value.count > $0.maxNotifyLength }) {
            return .failure(BLEError(failure: BLEFailure(
                code: .payloadTooLarge,
                message: "값 \(value.count)바이트 > \(short.id) 의 maxNotifyLength \(short.maxNotifyLength)"
            )))
        }
        return .success(targets.map(\.id))
    }

    /// 검사를 지난 값을 저장한다. central 이 nil 이면 기본값과 모든 사본
    package func store(_ ref: LocalCharacteristicRef, value: Data, central: CentralID?) {
        if let central {
            registry.setCopy(central, ref, value)
        } else {
            values[ref] = value
            if table.characteristic(ref)?.valueScope == .perCentral { registry.setAllCopies(ref, value) }
        }
    }

    // MARK: 요청 응답 (자동, D3)

    package func didReceiveRead(_ request: PortRequest) {
        let central = registry.touch(request.central)
        let ref = request.characteristic
        guard let characteristic = table.characteristic(ref) else {
            return reject(request.token, central: central, ref: nil, status: ATTStatus.attributeNotFound)
        }
        guard characteristic.properties.contains(.read) else {
            return reject(request.token, central: central, ref: ref, status: ATTStatus.readNotPermitted)
        }
        let value: Data
        if let onRead = characteristic.onRead {
            if request.offset == 0 || registry.cachedRead(central, ref) == nil {
                value = onRead(central)
                registry.cacheRead(central, ref, value)
            } else {
                value = registry.cachedRead(central, ref) ?? Data()
            }
        } else {
            value = stored(ref, characteristic, central)
        }
        guard request.offset <= value.count else {
            return reject(request.token, central: central, ref: ref, status: ATTStatus.invalidOffset)
        }
        manager?.respond(to: request.token, status: ATTStatus.success, value: value.subdata(in: request.offset..<value.count))
        if request.offset == 0 { events.emit(.read(central: central, characteristic: ref)) }
    }

    /// 모두 저장할 수 있을 때만 모두 저장하고 첫 요청으로 한 번 답한다. 하나라도 안 되면 아무것도 저장하지 않는다
    package func didReceiveWrite(_ requests: [PortRequest]) {
        guard let first = requests.first else { return }
        var pending: [(CentralID, LocalCharacteristicRef, Data, ValueScope)] = []
        var staged: [LocalCharacteristicRef: Data] = [:]
        for request in requests {
            let central = registry.touch(request.central)
            let ref = request.characteristic
            guard let characteristic = table.characteristic(ref) else {
                return reject(first.token, central: central, ref: nil, status: ATTStatus.attributeNotFound)
            }
            guard !characteristic.properties.isDisjoint(with: [.writeWithResponse, .writeWithoutResponse]) else {
                return reject(first.token, central: central, ref: ref, status: ATTStatus.writeNotPermitted)
            }
            let incoming = request.value ?? Data()
            let current = staged[ref] ?? stored(ref, characteristic, central)
            guard request.offset <= current.count || request.offset == 0 else {
                return reject(first.token, central: central, ref: ref, status: ATTStatus.invalidOffset)
            }
            guard request.offset + incoming.count <= LocalCharacteristic.maxAttributeBytes else {
                return reject(first.token, central: central, ref: ref, status: ATTStatus.invalidAttributeValueLength)
            }
            let next = request.offset == 0 ? incoming : current.prefix(request.offset) + incoming
            staged[ref] = next
            pending.append((central, ref, next, characteristic.valueScope))
        }
        for (central, ref, value, scope) in pending {
            if scope == .perCentral { registry.setCopy(central, ref, value) } else { values[ref] = value }
            events.emit(.write(central: central, characteristic: ref, value: value))
        }
        manager?.respond(to: first.token, status: ATTStatus.success, value: nil)
    }

    package func didSubscribe(_ central: PortCentral, _ ref: LocalCharacteristicRef, _ subscribed: Bool) {
        guard table.characteristic(ref) != nil else { return }
        let id = registry.touch(central)
        registry.setSubscribed(id, ref, subscribed)
        events.emit(subscribed ? .subscribed(central: id, characteristic: ref) : .unsubscribed(central: id, characteristic: ref))
    }

    // MARK: 등록 차례

    package func didAdd(serviceUUID: BLEUUID, error: PortError?) {
        guard let registration = inFlight, registration.service.uuid == serviceUUID else { return }
        finishInFlight(error.map { BLEFailure(code: .serviceAddFailed, message: $0.message, platformDetail: PlatformDetail(ios: .init(domain: $0.domain, code: $0.code))) })
    }

    /// 꺼지면 OS 가 서비스를 지운다. 목록(등록 의도)은 남기고 켜질 때 다시 올린다(A1). 광고는 다시 시작하지 않는다
    package func adapterChanged(_ value: AdapterState) {
        let ready = value == .ready
        guard ready != isReady, !isClosed else { return }
        isReady = ready
        if ready {
            queue.insert(contentsOf: table.services.map { Registration(service: $0, waiter: nil) }, at: 0)
            pump()
            return
        }
        let failure = BLEFailure(code: .adapterUnavailable, message: "블루투스가 꺼져 서비스를 올리지 못했다")
        timer?.cancel()
        timer = nil
        if let inFlight { inFlight.waiter?.resolve(.failure(BLEError(failure: failure))) }
        inFlight = nil
        for registration in queue { registration.waiter?.resolve(.failure(BLEError(failure: failure))) }
        queue.removeAll()
        manager?.forget(registry.removeAll())
    }

    package func close() {
        guard !isClosed else { return }
        removeAll(closing: true)
        if let inFlight { inFlight.waiter?.resolve(.failure(BLEError(failure: AdvertisingCore.closedFailure))) }
        inFlight = nil
        timer?.cancel()
        timer = nil
        isClosed = true
        manager = nil
        registry.close()
        services.close()
        events.close()
    }

    // MARK: 내부

    private func pump() {
        guard inFlight == nil, isReady, !isClosed, !queue.isEmpty, let manager else { return }
        let next = queue.removeFirst()
        inFlight = next
        manager.add(next.service)
        let milliseconds = timeoutMilliseconds
        let uuid = next.service.uuid
        timer = Task { @BLECoreActor [weak self, clock] in
            do { try await clock.sleep(milliseconds: milliseconds) } catch { return }
            guard let self, self.inFlight?.service.uuid == uuid else { return }
            self.manager?.remove(serviceUUID: uuid)
            self.finishInFlight(BLEFailure(code: .operationTimeout, message: "서비스 등록 알림이 기한 안에 오지 않았다"))
        }
    }

    private func finishInFlight(_ failure: BLEFailure?) {
        guard let registration = inFlight else { return }
        inFlight = nil
        timer?.cancel()
        timer = nil
        let uuid = registration.service.uuid
        if let closed = registration.closed {
            registration.waiter?.resolve(.failure(BLEError(failure: closed)))
        } else if let waiter = registration.waiter {
            if let failure {
                waiter.resolve(.failure(BLEError(failure: failure)))
            } else {
                table.insert(registration.service)
                for characteristic in registration.service.characteristics {
                    values[LocalCharacteristicRef(serviceUUID: uuid, characteristicUUID: characteristic.uuid)] = characteristic.value
                }
                services.send(table.services)
                waiter.resolve(.success(()))
            }
        } else if let failure {
            // 다시 올리기 실패: 그 서비스만 목록에서 뺀다
            if let removed = table.remove(serviceUUID: uuid) {
                let refs = Self.refs(of: removed)
                for ref in refs { values[ref] = nil }
                registry.forget(refs: refs)
                services.send(table.services)
            }
            events.emit(.serviceRestoreFailed(serviceUUID: uuid, failure: failure))
        }
        pump()
    }

    /// 앱이 지운 등록: 올렸다 바로 지운 것과 같게 성공으로 끝내고 다음 차례로 넘어간다(Android remove 결과와 같다)
    private func abandonInFlight() {
        guard let registration = inFlight else { return }
        inFlight = nil
        timer?.cancel()
        timer = nil
        registration.waiter?.resolve(.success(()))
        pump()
    }

    private func stored(_ ref: LocalCharacteristicRef, _ characteristic: LocalCharacteristic, _ central: CentralID) -> Data {
        let base = values[ref] ?? characteristic.value
        return characteristic.valueScope == .perCentral ? registry.copy(central, ref, fallback: base) : base
    }

    private func reject(_ token: Int, central: CentralID, ref: LocalCharacteristicRef?, status: Int) {
        manager?.respond(to: token, status: status, value: nil)
        events.emit(.errorResponded(central: central, characteristic: ref, descriptor: nil, status: status))
    }

    private static func refs(of service: LocalService) -> Set<LocalCharacteristicRef> {
        Set(service.characteristics.map { LocalCharacteristicRef(serviceUUID: service.uuid, characteristicUUID: $0.uuid) })
    }
}

/// `CBATTError.Code` 값(CoreBluetooth 를 import 하지 않으려고 값을 둔다)
package enum ATTStatus {
    package static let success = 0
    package static let readNotPermitted = 0x02
    package static let writeNotPermitted = 0x03
    package static let invalidOffset = 0x07
    package static let attributeNotFound = 0x0A
    package static let invalidAttributeValueLength = 0x0D
}
