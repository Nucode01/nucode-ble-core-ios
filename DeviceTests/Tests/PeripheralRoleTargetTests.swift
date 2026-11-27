import BleContract
import BlePeripheralContractBackend
import NucodeBlePeripheral
import XCTest

/// peripheral 역할 device 실행의 시험 대상(`lab/peripheral-role.md`). `runsOn: device` + `platforms: ios` 시나리오를 실제 peripheral 로 돌리고
/// `CONTRACT|ios|…` 줄을 print 한다(ios/lab/run-peripheral-role.sh 가 모은다). 상대 central 은 중계 너머 반대편 폰이다.
/// 계약 폴더는 시험 번들 리소스 `RoleContract/`, 중계 주소는 BLE_RELAY(xcodebuild 에는 TEST_RUNNER_ 접두), 고르기는 BLE_DEVICE_ONLY
final class PeripheralRoleTargetTests: XCTestCase {
    func testDeviceScenarios() async throws {
        let env = ProcessInfo.processInfo.environment
        let url = try XCTUnwrap(
            Bundle(for: Self.self).url(forResource: "RoleContract", withExtension: nil),
            "시험 번들에 RoleContract 리소스가 없다(run-peripheral-role.sh 로 복사한 뒤 생성)"
        )
        let directory = ContractDirectory(url: url)
        let address = try XCTUnwrap(env["BLE_RELAY"], "BLE_RELAY 없음")
        let only = env["BLE_DEVICE_ONLY"].map { $0.split(separator: ",").map(String.init) }

        let central = RemoteRoleCentral(link: try RelayLink(address: address), platform: "ios")
        try await central.connect()
        defer { central.close() }
        var ran = 0
        for id in try directory.roleScenarioIds() {
            if let only, !only.contains(id) { continue }
            let scenario = try directory.loadRoleScenario(id: id)
            guard scenario.runsOn.contains("device"), scenario.platforms.contains("ios") else { continue }
            // 중계가 끊긴 뒤에는 실행을 멈춘다(정본 §중계 메시지)
            guard !central.isClosed else {
                XCTFail("relay closed: \(id) 부터 돌리지 않았다")
                break
            }
            ran += 1
            let target = PeripheralRoleBackend { BLEPeripheralFactory.make() }
            let report = await RoleEngine().run(scenario, target: target, central: central)
            print(report.lines(platform: "ios").joined(separator: "\n"))
            XCTAssertEqual(report.verdict, .pass, "\(id): \(report.verdict)")
        }
        XCTAssertGreaterThan(ran, 0, "돌릴 device·ios 시나리오가 없다")
    }
}
