import BleContract
import Foundation
import Testing

/// 엔진이 기대값과 다른 기록, 기다림 시간 초과를 PASS 로 넘기지 않는다
@Suite(.needsContract)
struct PeripheralRoleEngineTests {
    /// 모든 호출이 정해진 결과를 돌려주고 관찰은 시작 값만 남기는 대상
    final class StubTarget: RoleTarget, @unchecked Sendable {
        let outcome: RoleCallOutcome
        init(_ outcome: RoleCallOutcome) { self.outcome = outcome }
        func prepare(gatt: RoleGatt, observer: RoleObserver) async throws {
            observer.record("Idle", lane: .advertising)
            observer.record("{}", lane: .services)
        }
        func call(_ call: RoleCall) async -> RoleCallOutcome { outcome }
        func finish() async {}
    }

    final class StubCentral: RoleCentral, @unchecked Sendable {
        func prepare(scenario: String, gatt: RoleGatt, observer: RoleObserver) async throws {}
        func perform(_ step: RoleCentralStep) async throws -> RoleCentralOutcome { .none }
        func finish() async {}
    }

    static let fast = ContractClock.scaled(0.001)

    @Test func matchingRecordPasses() async throws {
        let scenario = try Contract.dir.loadRoleScenario(id: "adv-data-too-large")
        let report = await RoleEngine(clock: Self.fast).run(scenario, target: StubTarget(.failed(code: "ADVERTISING_DATA_TOO_LARGE")), central: StubCentral())
        #expect(report.verdict == .pass)
        #expect(report.lines(platform: "ios").first == "CONTRACT|ios|adv-data-too-large|result|startAdvertising fail ADVERTISING_DATA_TOO_LARGE")
    }

    @Test func differentResultFails() async throws {
        let scenario = try Contract.dir.loadRoleScenario(id: "adv-data-too-large")
        let report = await RoleEngine(clock: Self.fast).run(scenario, target: StubTarget(.ok), central: StubCentral())
        #expect(report.verdict == .fail(reason: "mismatch: result"))
    }

    @Test func awaitTimeoutFailsTheScenario() async throws {
        let scenario = try Contract.dir.loadRoleScenario(id: "adv-found-and-stop")
        let report = await RoleEngine(clock: Self.fast).run(scenario, target: StubTarget(.ok), central: StubCentral())
        #expect(report.verdict == .fail(reason: "steps[1]: await advertising timed out"))
    }
}
