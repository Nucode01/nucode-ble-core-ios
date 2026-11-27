import Foundation
import NucodeBleCore
import NucodeBlePeripheral
import XCTest

/// 측정 프로브(peripheral.adapter-toggle, iOS): lab 서비스를 올리고 광고한 뒤 사람이 블루투스를 끄고 켜는 동안 공개 관찰을 시각과 함께 남긴다.
/// 앱은 블루투스를 끌 수 없으므로 화면 안내 줄 `PROBE|ios|adapterToggle|prompt|…` 을 낸다. 자기 scheme AdapterToggleProbe 로만 돈다.
/// 기다림은 끄기 · 켜기 각각 BLE_PROBE_WAIT_SECONDS(기본 120). 켠 뒤 15초 더 기록한다.
/// 이어서 확인 단계(BLE_PROBE_VERIFY_SECONDS, 기본 60, 0 이면 건너뜀): 광고를 다시 시작하고 lab.tx 값을 A5 로 바꾼 뒤
/// `…|verify|ready|…` 줄을 내고, 상대 central 이 lab.tx 를 읽을 때까지 기다린다. 읽히면 다시 켠 뒤 서비스가 플랫폼에 실제로 올라가 있다는 뜻이다.
/// 기록 줄 `PROBE|ios|adapterToggle|<ms>|adapter|…` · `…|advertising|…` · `…|services|{…}` · `…|event|<사건>`, 끝에 `…|summary|…`
final class AdapterToggleProbe: XCTestCase {
    static let service = BLEUUID(string: "c3a70000-5b1e-4f7a-9c2d-37a1b2c3d400")!
    static let tx = BLEUUID(string: "c3a70001-5b1e-4f7a-9c2d-37a1b2c3d400")!

    func testAdapterToggle() async throws {
        let env = ProcessInfo.processInfo.environment
        let waitSeconds = env["BLE_PROBE_WAIT_SECONDS"].flatMap(Int.init) ?? 120
        let verifySeconds = env["BLE_PROBE_VERIFY_SECONDS"].flatMap(Int.init) ?? 60
        let started = ContinuousClock.now
        let log = Timeline(started: started)
        let peripheral = BLEPeripheralFactory.make()
        defer { peripheral.close() }
        // 스트림은 start() 전에 받아 시작 값부터 남긴다
        let adapter = peripheral.adapterStates
        let advertising = peripheral.advertisingStates
        let services = peripheral.services
        let events = peripheral.events
        let watchers = [
            Task { for await s in advertising { log.add("advertising", AdapterToggleProbe.render(s)) } },
            Task { for await list in services { log.add("services", "{" + list.map { "\($0.uuid)" }.sorted().joined(separator: ",") + "}") } },
            Task { for await event in events { if let line = AdapterToggleProbe.eventLine(event) { log.add("event", line) } } },
            Task { for await s in adapter { log.add("adapter", "\(s)") } },
        ]
        defer { watchers.forEach { $0.cancel() } }

        peripheral.start()
        guard try await log.waitFor("adapter", "ready", seconds: 10) else { return XCTFail("adapter not ready") }
        let service = LocalService(uuid: Self.service, characteristics: [
            LocalCharacteristic(uuid: Self.tx, properties: [.read, .notify], value: Data([0x00])),
        ])
        try await peripheral.addService(service)
        try await peripheral.startAdvertising(AdvertiseRequest(serviceUUIDs: [Self.service]))
        guard try await log.waitFor("advertising", "Advertising", seconds: 10) else { return XCTFail("not advertising") }

        print("PROBE|ios|adapterToggle|prompt|설정 > Bluetooth 를 끄십시오(제어 센터 끄기는 연결만 끊고 꺼지지 않을 수 있음). \(waitSeconds)초 기다립니다")
        var finished = false
        if try await log.waitFor("adapter", "poweredOff", seconds: waitSeconds) {
            print("PROBE|ios|adapterToggle|prompt|꺼짐을 확인했습니다. 이제 Bluetooth 를 다시 켜십시오. \(waitSeconds)초 기다립니다")
            if try await log.waitFor("adapter", "ready", seconds: waitSeconds, after: "poweredOff") {
                print("PROBE|ios|adapterToggle|prompt|켜짐을 확인했습니다. 15초 더 기록합니다. 조작은 끝입니다")
                try await Task.sleep(for: .seconds(15))
                finished = true
            }
        }
        if !finished { print("PROBE|ios|adapterToggle|prompt|\(waitSeconds)초 안에 조작을 보지 못했습니다. 지금까지 기록만 남깁니다") }

        var restart = "-", setValue = "-"
        if finished, verifySeconds > 0 {
            restart = await Self.outcome { try await peripheral.startAdvertising(AdvertiseRequest(serviceUUIDs: [Self.service])) }
            let ref = LocalCharacteristicRef(serviceUUID: Self.service, characteristicUUID: Self.tx)
            setValue = await Self.outcome { try await peripheral.setValue(Data([0xA5]), for: ref, central: nil) }
            print("PROBE|ios|adapterToggle|verify|ready|startAdvertising=\(restart)|setValue lab.tx A5=\(setValue)|\(verifySeconds)초 동안 상대 central 의 lab.tx read 를 기다립니다")
            if try await log.waitFor("event", "Read lab.tx", seconds: verifySeconds, after: nil, since: "poweredOff") {
                try await Task.sleep(for: .seconds(3))
            }
        }

        let entries = log.entries
        for entry in entries { print("PROBE|ios|adapterToggle|\(entry.ms)|\(entry.lane)|\(entry.value)") }
        let afterOff = entries.drop { !($0.lane == "adapter" && $0.value == "poweredOff") }
        let stopped = afterOff.contains { $0.lane == "advertising" && $0.value == "Idle(Failed:ADVERTISING_STOPPED_BY_ADAPTER)" }
        let restored = afterOff.last { $0.lane == "services" }?.value
        let restoreFailed = afterOff.filter { $0.lane == "event" && $0.value.hasPrefix("ServiceRestoreFailed") }.count
        let readAfterOn = afterOff.filter { $0.lane == "event" && $0.value == "Read lab.tx" }.count
        print("PROBE|ios|adapterToggle|summary|advertisingStoppedByAdapter=\(stopped)|servicesAfterOn=\(restored ?? "-")|serviceRestoreFailed=\(restoreFailed)|finalAdvertising=\(entries.last { $0.lane == "advertising" }?.value ?? "-")|toggled=\(finished)|restartAdvertising=\(restart)|setValue=\(setValue)|readAfterOn=\(readAfterOn)")
        XCTAssertTrue(finished, "블루투스 끄기 · 켜기를 기한 안에 보지 못했다")
    }

    /// 계약 events 레인과 같은 모양. lab.tx 만 기호로 쓴다
    static func eventLine(_ event: PeripheralEvent) -> String? {
        func name(_ ref: LocalCharacteristicRef?) -> String {
            ref?.characteristicUUID == tx ? "lab.tx" : ref.map { "\($0.characteristicUUID)" } ?? "?"
        }
        switch event {
        case .serviceRestoreFailed(let uuid, let failure): return "ServiceRestoreFailed \(uuid) \(failure.code.value)"
        case .read(_, let ref): return "Read \(name(ref))"
        case .write(_, let ref, let value): return "Write \(name(ref)) \(value.count)"
        case .subscribed(_, let ref): return "Subscribed \(name(ref))"
        case .unsubscribed(_, let ref): return "Unsubscribed \(name(ref))"
        case .errorResponded(_, let ref, _, let status): return "ErrorResponded \(name(ref)) \(String(format: "%02X", status))"
        }
    }

    static func outcome(_ body: () async throws -> Void) async -> String {
        do {
            try await body()
            return "ok"
        } catch let error as BLEError {
            return "fail \(error.failure.code.value)"
        } catch {
            return "fail \(type(of: error))"
        }
    }

    static func render(_ state: AdvertisingState) -> String {
        switch state {
        case .idle: "Idle"
        case .advertising: "Advertising"
        case .failed(let failure): "Idle(Failed:\(failure.code.value))"
        }
    }

    /// 관찰 기록. 여러 Task 가 더하므로 잠근다
    final class Timeline: @unchecked Sendable {
        struct Entry: Sendable {
            let ms: Int
            let lane: String
            let value: String
        }

        private let started: ContinuousClock.Instant
        private let lock = NSLock()
        private var list: [Entry] = []

        init(started: ContinuousClock.Instant) { self.started = started }

        var entries: [Entry] { lock.withLock { list } }

        func add(_ lane: String, _ value: String) {
            let d = (ContinuousClock.now - started).components
            let entry = Entry(ms: Int(d.seconds * 1000 + d.attoseconds / 1_000_000_000_000_000), lane: lane, value: value)
            lock.withLock { list.append(entry) }
            print("PROBE|ios|adapterToggle|live|\(entry.ms)|\(lane)|\(value)")
        }

        /// `after` 가 있으면 그 값이 이 레인에 나온 뒤의 기록만 본다. `since` 가 있으면 adapter 레인에 그 값이 나온 뒤의 기록만 본다
        func waitFor(_ lane: String, _ value: String, seconds: Int, after: String? = nil, since: String? = nil) async throws -> Bool {
            let deadline = ContinuousClock.now + .seconds(seconds)
            while ContinuousClock.now < deadline {
                let all = since.map { mark in Array(entries.drop { !($0.lane == "adapter" && $0.value == mark) }) } ?? entries
                let items = all.filter { $0.lane == lane }
                let window = after.map { mark in items.drop { $0.value != mark } } ?? items[...]
                if window.contains(where: { $0.value == value }) { return true }
                try await Task.sleep(for: .milliseconds(100))
            }
            return false
        }
    }
}
