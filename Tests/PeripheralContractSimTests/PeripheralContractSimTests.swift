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
        let scenario = try dir.loadRoleScenario(id: id)
        let contractClock = ContractClock.scaled(scale)
        let moduleClock = ScaledClock(scale: scale)
        let manager = await SimPeripheralManager()
        let target = PeripheralRoleBackend(clock: contractClock) {
            DefaultBLEPeripheral(
                environment: BLEEnvironment(hasBluetoothUsageDescription: true),
                clock: moduleClock,
                authorization: .allowedAlways
            ) { manager }
        }
        let central = SimCentral(manager: manager, clock: contractClock)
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
