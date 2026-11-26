import BleContract
import Foundation
import NucodeBleCore
import NucodeBlePeripheral

/// peripheral 역할 계약의 시험 대상: 공개 `BLEPeripheral` 로 폰 호출을 실행하고 공개 관찰을 레인으로 옮긴다.
/// sim · device 러너가 같은 소스를 쓴다. 플랫폼(가짜 · CoreBluetooth)은 `make` 가 정한다
public final class PeripheralRoleBackend: RoleTarget, @unchecked Sendable {
    private let make: @Sendable () -> any BLEPeripheral
    private let clock: ContractClock
    private let readyTimeoutMs: Int

    private let lock = NSLock()
    private var peripheral: (any BLEPeripheral)?
    private var gatt: RoleGatt?
    private var tasks: [Task<Void, Never>] = []

    /// - Parameters:
    ///   - readyTimeoutMs: `start()` 뒤 어댑터가 Ready 가 될 때까지 기다리는 시간(시나리오 ms)
    ///   - make: 시나리오마다 새 peripheral 을 만든다
    public init(clock: ContractClock = .continuous, readyTimeoutMs: Int = 10_000, make: @escaping @Sendable () -> any BLEPeripheral) {
        self.make = make
        self.clock = clock
        self.readyTimeoutMs = readyTimeoutMs
    }

    public func prepare(gatt: RoleGatt, observer: RoleObserver) async throws {
        let peripheral = make()
        // 스트림은 구독하면 현재 값을 먼저 준다. 단계 전에 시작 값이 레인에 들어가도록 먼저 구독한다
        let adapter = peripheral.adapterStates
        let advertising = peripheral.advertisingStates
        let services = peripheral.services
        let centrals = peripheral.centrals
        let events = peripheral.events
        let map = SymbolMap(gatt)
        let started = [
            Task { for await state in advertising { observer.record(Self.render(state), lane: .advertising) } },
            Task { for await list in services { observer.record(RoleObserver.renderSet(list.map { map.service($0.uuid) }), lane: .services) } },
            Task { for await list in centrals { observer.record("\(list.count)", lane: .centrals) } },
            Task { for await event in events { if let line = map.render(event) { observer.record(line, lane: .events) } } },
        ]
        lock.withLock {
            self.peripheral = peripheral
            self.gatt = gatt
            tasks = started
        }
        peripheral.start()
        guard await isReady(adapter) else { throw ContractError("adapter not Ready within \(readyTimeoutMs)ms") }
        for lane in [RoleLane.advertising, .services, .centrals] {
            guard await waitFor(observer, lane) else { throw ContractError("no first \(lane.rawValue) value") }
        }
    }

    public func call(_ call: RoleCall) async -> RoleCallOutcome {
        let (peripheral, gatt) = lock.withLock { (self.peripheral, self.gatt) }
        guard let peripheral, let gatt else { return .exception(typeName: "NotPrepared") }
        let map = SymbolMap(gatt)
        do {
            switch call {
            case .startAdvertising(let symbols):
                try await peripheral.startAdvertising(AdvertiseRequest(serviceUUIDs: symbols.compactMap(map.serviceUUID)))
            case .stopAdvertising:
                await peripheral.stopAdvertising()
            case .addService(let symbol):
                try await peripheral.addService(map.localService(symbol))
            case .removeService(let symbol):
                if let uuid = map.serviceUUID(symbol) { await peripheral.removeService(uuid) }
            case .removeAllServices:
                await peripheral.removeAllServices()
            case .setValue(let char, let value):
                guard let ref = map.ref(char) else { return .exception(typeName: "UnknownSymbol") }
                try await peripheral.setValue(Data(value), for: ref, central: nil)
            case .notify(let char, let value):
                guard let ref = map.ref(char) else { return .exception(typeName: "UnknownSymbol") }
                let result = try await peripheral.notify(Data(value), for: ref, central: nil)
                return .notified(sentTo: result.sentTo.count, failedCodes: result.failed.values.map(\.code.value))
            case .close:
                peripheral.close()
            }
            return .ok
        } catch let error as BLEError {
            return .failed(code: error.failure.code.value)
        } catch {
            return .exception(typeName: String(describing: type(of: error)))
        }
    }

    public func finish() async {
        let (peripheral, tasks) = lock.withLock { (self.peripheral, self.tasks) }
        peripheral?.close()
        tasks.forEach { $0.cancel() }
    }

    static func render(_ state: AdvertisingState) -> String {
        switch state {
        case .idle: "Idle"
        case .advertising: "Advertising"
        case .failed(let failure): "Idle(Failed:\(failure.code.value))"
        }
    }

    private func isReady(_ states: AsyncStream<AdapterState>) async -> Bool {
        let clock = clock
        let timeout = readyTimeoutMs
        return await withTaskGroup(of: Bool.self) { group in
            group.addTask {
                for await state in states { if case .ready = state { return true } }
                return false
            }
            group.addTask {
                try? await clock.sleep(timeout)
                return false
            }
            let first = await group.next() ?? false
            group.cancelAll()
            return first
        }
    }

    private func waitFor(_ observer: RoleObserver, _ lane: RoleLane) async -> Bool {
        var waited = 0
        while observer[lane].isEmpty {
            guard waited < readyTimeoutMs else { return false }
            try? await clock.sleep(10)
            waited += 10
        }
        return true
    }
}

/// gatt 파일의 기호와 공개 API 값 사이 변환
struct SymbolMap {
    let gatt: RoleGatt

    init(_ gatt: RoleGatt) { self.gatt = gatt }

    func serviceUUID(_ symbol: String) -> BLEUUID? {
        gatt.service(symbol).flatMap { BLEUUID(string: $0.uuid) }
    }

    func ref(_ symbol: String) -> LocalCharacteristicRef? {
        guard let c = gatt.characteristic(symbol), let service = serviceUUID(c.service), let uuid = BLEUUID(string: c.uuid) else { return nil }
        return LocalCharacteristicRef(serviceUUID: service, characteristicUUID: uuid)
    }

    /// gatt 에 없는 UUID 는 UUID 문자열 그대로 남겨 판정에서 드러나게 한다
    func service(_ uuid: BLEUUID) -> String {
        gatt.services.first { BLEUUID(string: $0.uuid) == uuid }?.symbol ?? "\(uuid)"
    }

    func characteristic(_ ref: LocalCharacteristicRef?) -> String {
        guard let ref else { return "?" }
        return gatt.characteristics.first { self.ref($0.symbol) == ref }?.symbol ?? "\(ref.characteristicUUID)"
    }

    func localService(_ symbol: String) throws -> LocalService {
        guard let uuid = serviceUUID(symbol) else { throw ContractError("no service \(symbol)") }
        let characteristics = try gatt.characteristics.filter { $0.service == symbol }.map { c in
            guard let cu = BLEUUID(string: c.uuid) else { throw ContractError("bad uuid \(c.uuid)") }
            return LocalCharacteristic(uuid: cu, properties: Set(c.properties.compactMap(Self.property)), value: Data(c.value))
        }
        return LocalService(uuid: uuid, characteristics: characteristics)
    }

    /// 계약 어휘 `write` 는 공개 API `writeWithResponse`
    static func property(_ word: String) -> CharacteristicProperty? {
        switch word {
        case "read": .read
        case "write": .writeWithResponse
        case "writeWithoutResponse": .writeWithoutResponse
        case "notify": .notify
        case "indicate": .indicate
        default: nil
        }
    }

    /// central 은 남기지 않는다. 다시 등록 실패는 `events` 레인에 넣지 않는다(README §기록)
    func render(_ event: PeripheralEvent) -> String? {
        switch event {
        case .read(_, let ref): "Read \(characteristic(ref))"
        case .write(_, let ref, let value): "Write \(characteristic(ref)) \(value.count)"
        case .subscribed(_, let ref): "Subscribed \(characteristic(ref))"
        case .unsubscribed(_, let ref): "Unsubscribed \(characteristic(ref))"
        case .errorResponded(_, let ref, _, let status): "ErrorResponded \(characteristic(ref)) \(String(format: "%02X", status))"
        case .serviceRestoreFailed: nil
        }
    }
}
