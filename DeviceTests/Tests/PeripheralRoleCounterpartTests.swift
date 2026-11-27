import BleContract
import BleContractBackend
import XCTest

/// peripheral 역할 device 실행의 상대 agent(`lab/peripheral-role.md`). 중계에 접속해 받은 `central` 단계를 ble-core central 로 실행한다.
/// 실행 내내 한 프로세스로 살아 있고, 중계가 끊기면 BLE 연결을 끊고 끝난다. 중계 주소는 BLE_RELAY(xcodebuild 에는 TEST_RUNNER_ 접두)
final class PeripheralRoleCounterpartTests: XCTestCase {
    func testCounterpart() async throws {
        let address = try XCTUnwrap(ProcessInfo.processInfo.environment["BLE_RELAY"], "BLE_RELAY 없음")
        let central = CoreRoleCentral()
        defer { central.close() }
        try await RoleCounterpart(link: try RelayLink(address: address), platform: "ios") { central }.run()
        print("COUNTERPART|ios|relay closed")
    }
}
