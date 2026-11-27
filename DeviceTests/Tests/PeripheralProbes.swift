import Foundation
import NucodeBleCore
import NucodeBlePeripheral
import XCTest

/// 측정 프로브(peripheral 기기 확인). 자기 scheme PeripheralProbes 로만 돌고, 한 번에 시험 하나를 고른다(`-only-testing:`).
/// 상대 폰 · Mac 은 사람이 아니라 root 실행이 맞춘다. 서비스는 contract/peripheral-role/gatt/lab.json 의 lab 과 같다.
/// - testReqErrTarget: lab 을 올리고 광고한 채 BLE_PROBE_SECONDS(기본 90) 동안 events 를 남긴다(상대의 512 초과 쓰기 응답 확인)
/// - testMultiTarget: 서로 다른 central 2개의 lab.tx 구독을 최대 BLE_PROBE_SECONDS(기본 120) 기다린 뒤 notify 01 을 한 번 보낸다
/// - testMultiCentral: ble-core central 로 lab 을 찾아 구독하고 알림을 최대 BLE_PROBE_SECONDS(기본 120) 기다린다
/// 기록 줄 `PROBE|ios|<시험>|<종류>|<값>`. 시각이 붙는 줄은 `PROBE|ios|<시험>|<ms>|<종류>|<값>`
final class PeripheralProbes: XCTestCase {
    static let service = BLEUUID(string: "c3a70000-5b1e-4f7a-9c2d-37a1b2c3d400")!
    static let tx = BLEUUID(string: "c3a70001-5b1e-4f7a-9c2d-37a1b2c3d400")!
    static let rx = BLEUUID(string: "c3a70002-5b1e-4f7a-9c2d-37a1b2c3d400")!
    static let txRef = LocalCharacteristicRef(serviceUUID: service, characteristicUUID: tx)

    static var lab: LocalService {
        LocalService(uuid: service, characteristics: [
            LocalCharacteristic(uuid: tx, properties: [.read, .notify], value: Data([0x00])),
            LocalCharacteristic(uuid: rx, properties: [.read, .writeWithResponse, .writeWithoutResponse], value: Data()),
        ])
    }

    static func seconds(default value: Int) -> Int {
        ProcessInfo.processInfo.environment["BLE_PROBE_SECONDS"].flatMap(Int.init) ?? value
    }

    // MARK: 1. iOS 대상 512 초과 쓰기

    func testReqErrTarget() async throws {
        let log = ProbeLog("reqErrTarget")
        let peripheral = try await Self.advertiseLab(log)
        defer { peripheral.close() }
        print("PROBE|ios|reqErrTarget|ready")
        try await Task.sleep(for: .seconds(Self.seconds(default: 90)))
        let events = log.values("event")
        print("PROBE|ios|reqErrTarget|summary|writes=\(events.filter { $0.hasPrefix("Write") }.joined(separator: ","))|errors=\(events.filter { $0.hasPrefix("ErrorResponded") }.joined(separator: ","))")
    }

    // MARK: 2. 여러 central 동시 연결: 대상

    func testMultiTarget() async throws {
        let log = ProbeLog("multiTarget")
        let peripheral = try await Self.advertiseLab(log)
        defer { peripheral.close() }
        print("PROBE|ios|multiTarget|ready")
        let deadline = ContinuousClock.now + .seconds(Self.seconds(default: 120))
        while log.subscribers.count < 2, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(100))
        }
        let subscribers = log.subscribers.count
        guard subscribers >= 2 else {
            print("PROBE|ios|multiTarget|notify|skipped subscribers=\(subscribers)")
            return XCTFail("구독한 central 이 2개가 아니다: \(subscribers)")
        }
        do {
            let result = try await peripheral.notify(Data([0x01]), for: Self.txRef, central: nil)
            let codes = result.failed.values.map(\.code.value).sorted().joined(separator: ",")
            print("PROBE|ios|multiTarget|notify|ok \(result.sentTo.count) {\(codes)}")
        } catch let error as BLEError {
            print("PROBE|ios|multiTarget|notify|fail \(error.failure.code.value)")
        }
        try await Task.sleep(for: .seconds(10))
    }

    // MARK: 3. 여러 central 동시 연결: central

    func testMultiCentral() async throws {
        let client = BLEClientFactory.make(options: BLEOptions())
        defer { client.close() }
        let adapter = client.adapterStates
        client.start()
        guard await Self.first(adapter, within: .seconds(10), where: { if case .ready = $0 { true } else { false } }) != nil else {
            print("PROBE|ios|multiCentral|adapter|not ready")
            return XCTFail("adapter not ready")
        }
        let results = client.scanResults
        try await client.startScan(request: ScanRequest(filter: NucodeBleCore.ScanFilter(serviceUUIDs: [Self.service])))
        let found = await Self.first(results, within: .seconds(30)) { _ in true }
        await client.stopScan()
        guard let found else {
            print("PROBE|ios|multiCentral|scan|none")
            return XCTFail("scan none")
        }
        print("PROBE|ios|multiCentral|scan|ok rssi \(found.rssi)")

        let session = try client.session(for: found.peripheralID)
        defer { Task { await session.disconnect() } }
        let states = session.connectionStates
        try await session.connect(options: ConnectOptions())
        let reached = await Self.first(states, within: .seconds(40)) { state in
            switch state {
            case .ready, .disconnected(.failed): true
            default: false
            }
        }
        guard case .ready = reached else {
            print("PROBE|ios|multiCentral|connect|fail \(reached.map { "\($0)" } ?? "timeout")")
            return XCTFail("connect")
        }
        print("PROBE|ios|multiCentral|connect|ok")

        let ref = CharacteristicRef(service: ServiceRef(uuid: Self.service, instanceIndex: 0), uuid: Self.tx, instanceIndex: 0)
        // 스트림을 먼저 받아야 CCCD 확인 직후 온 알림을 잃지 않는다
        let notifications = session.notifications(for: ref)
        do {
            try await session.subscribe(ref)
            print("PROBE|ios|multiCentral|subscribe|ok")
        } catch let error as BLEError {
            print("PROBE|ios|multiCentral|subscribe|fail \(error.failure.code.value)")
            return XCTFail("subscribe")
        }
        if let value = await Self.first(notifications, within: .seconds(Self.seconds(default: 120)), where: { _ in true }) {
            print("PROBE|ios|multiCentral|notify|\(value.map { String(format: "%02X", $0) }.joined())")
        } else {
            print("PROBE|ios|multiCentral|notify|none")
        }
        await session.disconnect()
        print("PROBE|ios|multiCentral|disconnect|ok")
    }

    // MARK: 도우미

    /// start → Ready → lab 추가 → 광고. 관찰은 `log` 에 남긴다
    static func advertiseLab(_ log: ProbeLog) async throws -> any BLEPeripheral {
        let peripheral = BLEPeripheralFactory.make()
        log.watch(peripheral)
        let adapter = peripheral.adapterStates
        peripheral.start()
        guard await first(adapter, within: .seconds(10), where: { if case .ready = $0 { true } else { false } }) != nil else {
            peripheral.close()
            throw XCTSkip("adapter not ready")
        }
        try await peripheral.addService(lab)
        try await peripheral.startAdvertising(AdvertiseRequest(serviceUUIDs: [service]))
        return peripheral
    }

    /// 스트림에서 조건에 맞는 첫 값. 기한 안에 없으면 nil
    static func first<T: Sendable>(
        _ stream: AsyncStream<T>,
        within limit: Duration,
        where match: @escaping @Sendable (T) -> Bool
    ) async -> T? {
        await withTaskGroup(of: T?.self) { group in
            group.addTask {
                for await value in stream where match(value) { return value }
                return nil
            }
            group.addTask {
                try? await Task.sleep(for: limit)
                return nil
            }
            let value = await group.next() ?? nil
            group.cancelAll()
            return value
        }
    }
}

/// 대상 프로브의 관찰 줄. 여러 Task 가 더하므로 잠근다
final class ProbeLog: @unchecked Sendable {
    private let name: String
    private let started = ContinuousClock.now
    private let lock = NSLock()
    private var lines: [(lane: String, value: String)] = []
    private var subscribed: Set<String> = []
    private var tasks: [Task<Void, Never>] = []

    init(_ name: String) { self.name = name }

    deinit { tasks.forEach { $0.cancel() } }

    var subscribers: Set<String> { lock.withLock { subscribed } }

    func values(_ lane: String) -> [String] {
        lock.withLock { lines.filter { $0.lane == lane }.map(\.value) }
    }

    func add(_ lane: String, _ value: String) {
        let d = (ContinuousClock.now - started).components
        lock.withLock { lines.append((lane, value)) }
        print("PROBE|ios|\(name)|\(d.seconds * 1000 + d.attoseconds / 1_000_000_000_000_000)|\(lane)|\(value)")
    }

    /// 스트림은 start() 전에 받아 시작 값부터 남긴다
    func watch(_ peripheral: any BLEPeripheral) {
        let advertising = peripheral.advertisingStates
        let centrals = peripheral.centrals
        let events = peripheral.events
        let started = [
            Task { [self] in for await s in advertising { add("advertising", "\(s)") } },
            Task { [self] in for await list in centrals { add("centrals", "\(list.count)") } },
            Task { [self] in
                for await event in events {
                    if case .subscribed(let central, _) = event { _ = lock.withLock { subscribed.insert(central.rawValue) } }
                    add("event", ProbeLog.line(event))
                }
            },
        ]
        lock.withLock { tasks += started }
    }

    /// 계약 events 레인과 같은 모양. central 은 남기지 않는다
    static func line(_ event: PeripheralEvent) -> String {
        func name(_ ref: LocalCharacteristicRef?) -> String {
            switch ref?.characteristicUUID {
            case PeripheralProbes.tx: "lab.tx"
            case PeripheralProbes.rx: "lab.rx"
            default: ref.map { "\($0.characteristicUUID)" } ?? "?"
            }
        }
        switch event {
        case .read(_, let ref): return "Read \(name(ref))"
        case .write(_, let ref, let value): return "Write \(name(ref)) \(value.count)"
        case .subscribed(_, let ref): return "Subscribed \(name(ref))"
        case .unsubscribed(_, let ref): return "Unsubscribed \(name(ref))"
        case .errorResponded(_, let ref, _, let status): return "ErrorResponded \(name(ref)) \(String(format: "%02X", status))"
        case .serviceRestoreFailed(let uuid, let failure): return "ServiceRestoreFailed \(uuid) \(failure.code.value)"
        }
    }
}
