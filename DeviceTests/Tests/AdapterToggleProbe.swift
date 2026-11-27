import Foundation
import NucodeBleCore
import NucodeBlePeripheral
import XCTest

/// 측정 프로브(peripheral.adapter-toggle, iOS): lab 서비스를 올리고 광고한 뒤 사람이 블루투스를 끄고 켜는 동안 공개 관찰을 시각과 함께 남긴다.
/// 앱은 블루투스를 끌 수 없으므로 화면 안내 줄 `PROBE|ios|adapterToggle|prompt|…` 을 낸다. 자기 scheme AdapterToggleProbe 로만 돈다.
/// 기다림은 끄기 · 켜기 각각 BLE_PROBE_WAIT_SECONDS(기본 120). 켠 뒤 15초 더 기록한다.
/// 기록 줄 `PROBE|ios|adapterToggle|<ms>|adapter|…` · `…|advertising|…` · `…|services|{…}` · `…|event|ServiceRestoreFailed …`, 끝에 `…|summary|…`
final class AdapterToggleProbe: XCTestCase {
    static let service = BLEUUID(string: "c3a70000-5b1e-4f7a-9c2d-37a1b2c3d400")!
    static let tx = BLEUUID(string: "c3a70001-5b1e-4f7a-9c2d-37a1b2c3d400")!

    func testAdapterToggle() async throws {
        let waitSeconds = ProcessInfo.processInfo.environment["BLE_PROBE_WAIT_SECONDS"].flatMap(Int.init) ?? 120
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
            Task { for await event in events { if let line = AdapterToggleProbe.restoreFailure(event) { log.add("event", line) } } },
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

        let entries = log.entries
        for entry in entries { print("PROBE|ios|adapterToggle|\(entry.ms)|\(entry.lane)|\(entry.value)") }
        let afterOff = entries.drop { !($0.lane == "adapter" && $0.value == "poweredOff") }
        let stopped = afterOff.contains { $0.lane == "advertising" && $0.value == "Idle(Failed:ADVERTISING_STOPPED_BY_ADAPTER)" }
        let restored = afterOff.last { $0.lane == "services" }?.value
        let restoreFailed = afterOff.filter { $0.lane == "event" }.count
        print("PROBE|ios|adapterToggle|summary|advertisingStoppedByAdapter=\(stopped)|servicesAfterOn=\(restored ?? "-")|serviceRestoreFailed=\(restoreFailed)|finalAdvertising=\(entries.last { $0.lane == "advertising" }?.value ?? "-")|toggled=\(finished)")
        XCTAssertTrue(finished, "블루투스 끄기 · 켜기를 기한 안에 보지 못했다")
    }

    static func restoreFailure(_ event: PeripheralEvent) -> String? {
        switch event {
        case .serviceRestoreFailed(let uuid, let failure): "ServiceRestoreFailed \(uuid) \(failure.code.value)"
        default: nil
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

        /// `after` 가 있으면 그 값이 이 레인에 나온 뒤의 기록만 본다
        func waitFor(_ lane: String, _ value: String, seconds: Int, after: String? = nil) async throws -> Bool {
            let deadline = ContinuousClock.now + .seconds(seconds)
            while ContinuousClock.now < deadline {
                let items = entries.filter { $0.lane == lane }
                let window = after.map { mark in items.drop { $0.value != mark } } ?? items[...]
                if window.contains(where: { $0.value == value }) { return true }
                try await Task.sleep(for: .milliseconds(100))
            }
            return false
        }
    }
}
