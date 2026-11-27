import CoreBluetooth
import XCTest

/// 측정 프로브(peripheral.request-errors): CoreBluetooth central 을 직접 써서(ble-core 를 거치지 않음) 시험 대상 peripheral 에
/// 규칙에 어긋난 요청을 보내고 CoreBluetooth 가 돌려준 error 를 남긴다. 대상은 lab 서비스(contract/peripheral-role/gatt/lab.json)를 광고하는 반대편 폰이다.
/// 자기 scheme RequestErrorsProbe 로만 돈다. 사례:
/// - a: lab.rx 에 600바이트 write(withResponse). 기대 ATT 0x0D
/// - b: lab.tx(write 속성 없음)에 write(withResponse). 기대 ATT 0x03
/// - c: BLE_PROBE_NOREAD_CHAR(UUID, read 속성 없음)에 read. 기대 ATT 0x02. 없으면 건너뛴다
/// 기록 줄 `PROBE|ios|requestErrors|case=…|char=…|props=…|bytes=…|callback=yes|no|error=<domain> <code>|ms=…`.
/// callback=no 는 기한(10초) 안에 delegate 응답이 없었다는 뜻이다(CoreBluetooth 가 보내지 않고 막았을 수 있다. xcodebuild 원본 log 의 `[CoreBluetooth]` 줄과 대상 쪽 events 로 가린다)
final class RequestErrorsProbe: XCTestCase {
    nonisolated(unsafe) static let service = CBUUID(string: "c3a70000-5b1e-4f7a-9c2d-37a1b2c3d400")
    nonisolated(unsafe) static let tx = CBUUID(string: "c3a70001-5b1e-4f7a-9c2d-37a1b2c3d400")
    nonisolated(unsafe) static let rx = CBUUID(string: "c3a70002-5b1e-4f7a-9c2d-37a1b2c3d400")

    func testRequestErrors() async throws {
        let noRead = ProcessInfo.processInfo.environment["BLE_PROBE_NOREAD_CHAR"].map(CBUUID.init(string:))
        let central = RawCentral()
        try await central.poweredOn(timeout: 10)
        let peripheral = try await central.scan(Self.service, timeout: 30)
        try await central.connect(peripheral, timeout: 20)
        defer { central.cancel(peripheral) }
        let chars = try await central.discover(peripheral, service: Self.service, timeout: 15)
        print("PROBE|ios|requestErrors|connected|mtuWithResponse=\(peripheral.maximumWriteValueLength(for: .withResponse))|chars=\(chars.map(\.uuid.uuidString).sorted().joined(separator: ","))")

        let rx = try XCTUnwrap(chars.first { $0.uuid == Self.rx }, "lab.rx 없음")
        let tx = try XCTUnwrap(chars.first { $0.uuid == Self.tx }, "lab.tx 없음")
        let payload = Data((0..<600).map { UInt8($0 % 256) })
        await record("a", rx) { await central.write(peripheral, rx, payload, timeout: 10) }
        await record("b", tx) { await central.write(peripheral, tx, Data([0x01]), timeout: 10) }
        if let noRead {
            if let target = chars.first(where: { $0.uuid == noRead }) {
                await record("c", target) { await central.read(peripheral, target, timeout: 10) }
            } else {
                print("PROBE|ios|requestErrors|case=c|skipped=char \(noRead.uuidString) not found")
            }
        } else {
            print("PROBE|ios|requestErrors|case=c|skipped=BLE_PROBE_NOREAD_CHAR not set")
        }
    }

    private func record(_ name: String, _ char: CBCharacteristic, _ body: () async -> RawCentral.Outcome) async {
        let started = ContinuousClock.now
        let outcome = await body()
        let ms = (ContinuousClock.now - started).components
        let error = outcome.error.map { e in "\((e as NSError).domain) \((e as NSError).code)" } ?? "none"
        print("PROBE|ios|requestErrors|case=\(name)|char=\(char.uuid.uuidString)|props=\(char.properties.rawValue)|bytes=\(outcome.bytes)|callback=\(outcome.called ? "yes" : "no")|error=\(error)|ms=\(ms.seconds * 1000 + ms.attoseconds / 1_000_000_000_000_000)")
    }
}

/// CoreBluetooth central 을 async 로 감싼 최소 도구(이 프로브 전용). delegate 응답 하나를 continuation 하나로 기다린다
final class RawCentral: NSObject, CBCentralManagerDelegate, CBPeripheralDelegate, @unchecked Sendable {
    struct Outcome: Sendable {
        let called: Bool
        let error: Error?
        let bytes: Int
    }

    private let queue = DispatchQueue(label: "raw-central")
    private var manager: CBCentralManager!
    // queue 에서만 바꾼다
    private var waiting: [String: (Error?) -> Void] = [:]
    private var discovered: CBPeripheral?

    override init() {
        super.init()
        manager = CBCentralManager(delegate: self, queue: queue)
    }

    func poweredOn(timeout: Double) async throws {
        try await wait("state", timeout) { [self] in
            if manager.state == .poweredOn { resolve("state") }
        }
    }

    func scan(_ service: CBUUID, timeout: Double) async throws -> CBPeripheral {
        defer { queue.async { self.manager.stopScan() } }
        try await wait("scan", timeout) { [self] in manager.scanForPeripherals(withServices: [service]) }
        guard let found = queue.sync(execute: { discovered }) else { throw RawProbeError("no peripheral") }
        return found
    }

    func connect(_ peripheral: CBPeripheral, timeout: Double) async throws {
        peripheral.delegate = self
        try await wait("connect", timeout) { [self] in manager.connect(peripheral) }
    }

    func cancel(_ peripheral: CBPeripheral) {
        queue.async { self.manager.cancelPeripheralConnection(peripheral) }
    }

    func discover(_ peripheral: CBPeripheral, service: CBUUID, timeout: Double) async throws -> [CBCharacteristic] {
        try await wait("services", timeout) { peripheral.discoverServices([service]) }
        guard let found = peripheral.services?.first(where: { $0.uuid == service }) else { throw RawProbeError("service not found") }
        try await wait("chars", timeout) { peripheral.discoverCharacteristics(nil, for: found) }
        return found.characteristics ?? []
    }

    func write(_ peripheral: CBPeripheral, _ char: CBCharacteristic, _ value: Data, timeout: Double) async -> Outcome {
        await outcome("write", timeout, bytes: value.count) { peripheral.writeValue(value, for: char, type: .withResponse) }
    }

    func read(_ peripheral: CBPeripheral, _ char: CBCharacteristic, timeout: Double) async -> Outcome {
        await outcome("read", timeout, bytes: 0) { peripheral.readValue(for: char) }
    }

    private func outcome(_ key: String, _ timeout: Double, bytes: Int, _ start: @escaping () -> Void) async -> Outcome {
        do {
            try await wait(key, timeout, start)
            return Outcome(called: true, error: nil, bytes: bytes)
        } catch let error as RawProbeError where error.description == "timeout \(key)" {
            return Outcome(called: false, error: nil, bytes: bytes)
        } catch {
            return Outcome(called: true, error: error, bytes: bytes)
        }
    }

    private func wait(_ key: String, _ timeout: Double, _ start: @escaping () -> Void) async throws {
        try await withCheckedThrowingContinuation { (done: CheckedContinuation<Void, Error>) in
            queue.async { [self] in
                waiting[key] = { error in
                    if let error { done.resume(throwing: error) } else { done.resume() }
                }
                start()
                queue.asyncAfter(deadline: .now() + timeout) { [self] in
                    waiting.removeValue(forKey: key)?(RawProbeError("timeout \(key)"))
                }
            }
        }
    }

    /// 한 번만 부른다: 꺼낸 뒤에 온 응답은 버린다
    private func resolve(_ key: String, _ error: Error? = nil) {
        waiting.removeValue(forKey: key)?(error)
    }

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        if central.state == .poweredOn { resolve("state") }
    }

    func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral, advertisementData: [String: Any], rssi RSSI: NSNumber) {
        guard waiting["scan"] != nil else { return }
        discovered = peripheral
        resolve("scan")
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        resolve("connect")
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        resolve("connect", error ?? RawProbeError("failed to connect"))
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        resolve("services", error)
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        resolve("chars", error)
    }

    func peripheral(_ peripheral: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic, error: Error?) {
        resolve("write", error)
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        resolve("read", error)
    }
}

struct RawProbeError: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}
