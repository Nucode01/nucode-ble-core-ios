import BleContract
import Foundation
import NucodeBleCore
import NucodeBlePeripheral

/// 가짜 플랫폼 서버(`CBPeripheralManager` 자리). 실기기 동작 중 계약이 보는 것을 따른다:
/// - `poweredOn` 이 아니면 명령을 무시한다.
/// - 광고 중 두 번째 `startAdvertising` 은 `CBErrorDomain` 9 로 실패를 알린다.
/// - 시작 알림 · 등록 완료는 호출 뒤 다른 차례에 온다.
/// - 상대 central 의 읽기 · 쓰기는 delegate 요청으로 넣고, 모듈의 `respond` 로 답을 받는다.
/// - `updateValue` 는 구독한 central 에만 닿는다. 서비스가 없으면 nil.
@BLECoreActor
final class SimPeripheralManager: PeripheralManagerPort {
    weak var delegate: (any PeripheralManagerPortDelegate)?
    var state: CentralPortState = .poweredOn
    var authorization: PortAuthorization = .allowedAlways

    private(set) var advertised: [BLEUUID]?
    private var added: [LocalService] = []
    private var subscriptions: Set<LocalCharacteristicRef> = []
    private var pending: [Int: CheckedContinuation<(status: Int, value: Data?), Never>] = [:]
    private var nextToken = 0
    /// 상대 central 이 받은 알림
    var onNotify: (@Sendable (LocalCharacteristicRef, Data) -> Void)?

    /// 상대 central. iPhone central 의 MTU 23 기준 최소 길이로 둔다
    static let central = PortCentral(id: "sim-central", maximumUpdateValueLength: 20)
    /// `CBATTError.attributeNotFound`
    static let attributeNotFound = 0x0A

    func startAdvertising(localName: String?, serviceUUIDs: [BLEUUID]) {
        guard state == .poweredOn else { return }
        if advertised != nil {
            later { $0.delegate?.peripheralManagerDidStartAdvertising($0, error: PortError(domain: "CBErrorDomain", code: 9, message: "Advertising has already started.")) }
            return
        }
        later {
            $0.advertised = serviceUUIDs
            $0.delegate?.peripheralManagerDidStartAdvertising($0, error: nil)
        }
    }

    func stopAdvertising() {
        guard state == .poweredOn else { return }
        advertised = nil
    }

    func add(_ service: LocalService) {
        guard state == .poweredOn else { return }
        later {
            $0.added.append(service)
            $0.delegate?.peripheralManager($0, didAdd: service.uuid, error: nil)
        }
    }

    func remove(serviceUUID: BLEUUID) {
        added.removeAll { $0.uuid == serviceUUID }
        subscriptions = subscriptions.filter { $0.serviceUUID != serviceUUID }
    }

    func removeAllServices() {
        added.removeAll()
        subscriptions.removeAll()
    }

    func respond(to token: Int, status: Int, value: Data?) {
        pending.removeValue(forKey: token)?.resume(returning: (status, value))
    }

    func updateValue(_ value: Data, for characteristic: LocalCharacteristicRef, onlyTo central: CentralID) -> Bool? {
        guard hasCharacteristic(characteristic), central.rawValue == Self.central.id else { return nil }
        if subscriptions.contains(characteristic) { onNotify?(characteristic, value) }
        return true
    }

    func forget(_ centrals: [CentralID]) {}

    // MARK: 상대 central 이 쓰는 입구

    func isAdvertising(_ uuid: BLEUUID) -> Bool {
        advertised?.contains(uuid) == true
    }

    func read(_ ref: LocalCharacteristicRef) async -> (status: Int, value: Data?) {
        guard hasCharacteristic(ref) else { return (Self.attributeNotFound, nil) }
        return await request { token in
            self.delegate?.peripheralManager(self, didReceiveRead: PortRequest(token: token, central: Self.central, characteristic: ref, offset: 0, value: nil))
        }
    }

    func write(_ ref: LocalCharacteristicRef, _ value: Data) async -> Int {
        guard hasCharacteristic(ref) else { return Self.attributeNotFound }
        return await request { token in
            self.delegate?.peripheralManager(self, didReceiveWrite: [PortRequest(token: token, central: Self.central, characteristic: ref, offset: 0, value: value)])
        }.status
    }

    func subscribe(_ ref: LocalCharacteristicRef, _ on: Bool) -> Bool {
        guard hasCharacteristic(ref) else { return false }
        if on {
            subscriptions.insert(ref)
            delegate?.peripheralManager(self, central: Self.central, didSubscribeTo: ref)
        } else if subscriptions.remove(ref) != nil {
            delegate?.peripheralManager(self, central: Self.central, didUnsubscribeFrom: ref)
        }
        return true
    }

    /// 연결이 끊기면 iOS 는 남은 구독마다 해제 콜백을 보낸다
    func centralDisconnected() {
        for ref in subscriptions.sorted(by: { "\($0.characteristicUUID)" < "\($1.characteristicUUID)" }) {
            _ = subscribe(ref, false)
        }
    }

    private func hasCharacteristic(_ ref: LocalCharacteristicRef) -> Bool {
        added.contains { $0.uuid == ref.serviceUUID && $0.characteristics.contains { $0.uuid == ref.characteristicUUID } }
    }

    private func request(_ send: (Int) -> Void) async -> (status: Int, value: Data?) {
        nextToken += 1
        let token = nextToken
        return await withCheckedContinuation { continuation in
            pending[token] = continuation
            send(token)
        }
    }

    private func later(_ body: @escaping @BLECoreActor (SimPeripheralManager) -> Void) {
        Task { @BLECoreActor [weak self] in
            guard let self else { return }
            body(self)
        }
    }
}

/// 가짜 상대 central. 실패 코드는 상대가 ble-core central 일 때 보일 core 코드로 낸다
final class SimCentral: RoleCentral, @unchecked Sendable {
    private let manager: SimPeripheralManager
    private let clock: ContractClock
    private let lock = NSLock()
    private var gatt: RoleGatt?
    private var found = false
    private var connected = false

    init(manager: SimPeripheralManager, clock: ContractClock) {
        self.manager = manager
        self.clock = clock
    }

    func prepare(scenario: String, gatt: RoleGatt, observer: RoleObserver) async throws {
        lock.withLock { self.gatt = gatt }
        let symbols = Dictionary(uniqueKeysWithValues: gatt.characteristics.compactMap { c in
            Self.ref(gatt, c.symbol).map { ($0, c.symbol) }
        })
        await manager.setNotifySink { ref, value in
            observer.notify(symbols[ref] ?? "\(ref.characteristicUUID)", value: Array(value))
        }
    }

    func perform(_ step: RoleCentralStep) async throws -> RoleCentralOutcome {
        let action = step.action
        guard let gatt = lock.withLock({ self.gatt }) else { return .failed(code: "NOT_PREPARED") }
        switch action {
        case .scan(let symbol, let timeoutMs):
            guard let uuid = gatt.service(symbol).flatMap({ BLEUUID(string: $0.uuid) }) else { return .none }
            var waited = 0
            while true {
                if await manager.isAdvertising(uuid) {
                    lock.withLock { found = true }
                    return .ok
                }
                guard waited < timeoutMs else { return .none }
                try? await clock.sleep(10)
                waited += 10
            }
        case .connect:
            return lock.withLock {
                guard found else { return .failed(code: "PERIPHERAL_NOT_FOUND") }
                connected = true
                return .ok
            }
        case .disconnect:
            let was = lock.withLock { () -> Bool in
                defer { connected = false }
                return connected
            }
            if was { await manager.centralDisconnected() }
            return .ok
        case .read(let symbol):
            guard let ref = readyRef(gatt, symbol) else { return .failed(code: "NOT_READY") }
            let (status, value) = await manager.read(ref)
            return status == 0 ? .read(Array(value ?? Data())) : .failed(code: "GATT_STATUS_FAILED")
        case .write(let symbol, let value, let withResponse):
            guard let ref = readyRef(gatt, symbol) else { return .failed(code: "NOT_READY") }
            let status = await manager.write(ref, Data(value))
            return status == 0 || !withResponse ? .ok : .failed(code: "GATT_STATUS_FAILED")
        case .subscribe(let symbol), .unsubscribe(let symbol):
            guard let ref = readyRef(gatt, symbol) else { return .failed(code: "NOT_READY") }
            let on: Bool = if case .subscribe = action { true } else { false }
            return await manager.subscribe(ref, on) ? .ok : .failed(code: "CHARACTERISTIC_NOT_FOUND")
        }
    }

    func finish() async {
        let was = lock.withLock { () -> Bool in
            defer { connected = false }
            return connected
        }
        if was { await manager.centralDisconnected() }
    }

    private func readyRef(_ gatt: RoleGatt, _ symbol: String) -> LocalCharacteristicRef? {
        lock.withLock { connected } ? Self.ref(gatt, symbol) : nil
    }

    static func ref(_ gatt: RoleGatt, _ symbol: String) -> LocalCharacteristicRef? {
        guard let c = gatt.characteristic(symbol),
              let service = gatt.service(c.service).flatMap({ BLEUUID(string: $0.uuid) }),
              let uuid = BLEUUID(string: c.uuid) else { return nil }
        return LocalCharacteristicRef(serviceUUID: service, characteristicUUID: uuid)
    }
}

extension SimPeripheralManager {
    func setNotifySink(_ sink: @escaping @Sendable (LocalCharacteristicRef, Data) -> Void) {
        onNotify = sink
    }
}
