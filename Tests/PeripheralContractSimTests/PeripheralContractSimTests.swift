import BleContract
import BlePeripheralContractBackend
import Foundation
import NucodeBleCore
import NucodeBlePeripheral
import Testing

/// `contract/peripheral-role/` 의 `runsOn: sim` + ios 대상 시나리오를 가짜 플랫폼 서버 위의 실제 `NucodeBlePeripheral` 로 돌린다.
/// 상대 central 은 가짜 central 이다. 엔진 시계 · 모듈 시계는 같은 배율(`BLE_SIM_SCALE`, 기본 0.1)을 쓴다.
/// `BLE_SIM_ONLY`(쉼표 목록)가 있으면 그 시나리오만 돌린다. 목록에 대상이 아닌 id 가 있으면 실패한다.
enum RoleSim {
    static let packageRoot = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()

    static let dir = ContractDirectory.locate(packageRoot: packageRoot)
    static let isAbsent = ContractDirectory.isAbsent(packageRoot: packageRoot)

    static var scale: Double {
        ProcessInfo.processInfo.environment["BLE_SIM_SCALE"].flatMap(Double.init).flatMap { $0 > 0 ? $0 : nil } ?? 0.1
    }

    static let targetIds: [String] = {
        guard let ids = try? dir.roleScenarioIds() else { return [] }
        return ids.filter { id in
            guard let scenario = try? dir.loadRoleScenario(id: id) else { return true } // 읽기 실패도 대상으로 두어 시험이 드러낸다
            return scenario.runsOn.contains("sim") && scenario.platforms.contains("ios")
        }
    }()

    static var onlyList: [String]? {
        guard let raw = ProcessInfo.processInfo.environment["BLE_SIM_ONLY"], !raw.isEmpty else { return nil }
        return raw.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }

    static let selectedIds: [String] = onlyList.map { $0.filter(targetIds.contains) } ?? targetIds

    static func run(id: String) async throws -> RoleReport {
        let manager = await SimPeripheralManager()
        return try await run(id: id, manager: manager, central: SimCentral(manager: manager, clock: .scaled(scale)))
    }

    static func run(id: String, manager: SimPeripheralManager, central: some RoleCentral) async throws -> RoleReport {
        let scenario = try dir.loadRoleScenario(id: id)
        let contractClock = ContractClock.scaled(scale)
        let moduleClock = ScaledClock(scale: scale)
        let target = PeripheralRoleBackend(clock: contractClock) {
            DefaultBLEPeripheral(
                environment: BLEEnvironment(hasBluetoothUsageDescription: true),
                clock: moduleClock,
                authorization: .allowedAlways
            ) { manager }
        }
        return await RoleEngine(clock: contractClock).run(scenario, target: target, central: central)
    }
}

@Suite(.enabled(if: !RoleSim.isAbsent, "계약 폴더 없음"))
struct PeripheralContractSimTests {
    @Test func onlyListNamesTargets() {
        guard let only = RoleSim.onlyList else { return }
        let unknown = only.filter { !RoleSim.targetIds.contains($0) }
        #expect(unknown.isEmpty, "sim · ios 대상이 아닌 id: \(unknown)")
    }

    @Test(arguments: RoleSim.selectedIds)
    func scenario(_ id: String) async throws {
        let report = try await RoleSim.run(id: id)
        let lines = report.lines(platform: "ios")
        print(lines.joined(separator: "\n"))
        #expect(report.verdict == .pass, "\(lines.joined(separator: "\n"))")
    }
}

/// device 실행의 중계 경로를 sim 으로 끝까지 잇는다: 엔진 → 원격 central → 로컬 중계 → 상대 agent 줄 루프 → 가짜 central.
/// 실제 실행처럼 접속 하나로 모든 대상 시나리오를 차례로 돈다(`seq` 는 실행 전체에서 이어진다).
/// `BLE_RELAY_PORT` 가 있으면 내장 중계 대신 그 포트(127.0.0.1)의 바깥 중계(`lab/peripheral_relay.py serve`)를 쓴다
@Suite(.enabled(if: !RoleSim.isAbsent, "계약 폴더 없음"))
struct PeripheralContractRelayTests {
    final class ManagerBox: @unchecked Sendable {
        private let lock = NSLock()
        private var value: SimPeripheralManager?
        var manager: SimPeripheralManager? {
            get { lock.withLock { value } }
            set { lock.withLock { value = newValue } }
        }
    }

    @Test func scenariosOverOneRelayLink() async throws {
        let external = ProcessInfo.processInfo.environment["BLE_RELAY_PORT"].flatMap(UInt16.init)
        let relay = try LoopbackRelay()
        let port: UInt16
        if let external { port = external } else { port = try await relay.start() }
        defer { relay.stop() }
        let clock = ContractClock.scaled(RoleSim.scale)
        let box = ManagerBox()
        let agent = RoleCounterpart(link: RelayLink(host: "127.0.0.1", port: port), platform: "android") {
            SimCentral(manager: box.manager!, clock: clock)
        }
        let agentRun = Task { try await agent.run() }
        // 바깥 중계는 짝이 생기기 전 줄을 쌓지 않으므로 상대 hello 가 먼저 닿게 한다
        if external != nil { try await Task.sleep(for: .milliseconds(500)) }
        let remote = RemoteRoleCentral(link: RelayLink(host: "127.0.0.1", port: port), clock: clock)
        try await remote.connect()

        for id in RoleSim.selectedIds {
            let manager = await SimPeripheralManager()
            box.manager = manager
            let report = try await RoleSim.run(id: id, manager: manager, central: remote)
            let lines = report.lines(platform: "ios")
            #expect(report.verdict == .pass, "\(lines.joined(separator: "\n"))")
        }
        remote.close()
        try await agentRun.value
        guard external == nil else { return }
        let relayed = relay.lines
        #expect(!relayed.contains { $0.hasPrefix("stop bad") }, "\(relayed.filter { $0.hasPrefix("stop") })")
        #expect(relayed.filter { $0.hasPrefix("target {\"op\":\"prepare\"") }.count == RoleSim.selectedIds.count)
        #expect(relayed.contains { $0 == #"counterpart {"ev":"notify","char":"lab.tx","hex":"02"}"# }, "알림 값이 hex 로 실려야 한다")
    }
}
