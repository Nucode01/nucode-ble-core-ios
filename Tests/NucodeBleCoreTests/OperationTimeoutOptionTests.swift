import BleCoreFakes
import Foundation
import XCTest
@testable import NucodeBleCore

/// `BLEOptions.operationTimeoutMilliseconds`(CANDIDATE-39): 세션 GATT 큐와 RSSI 차례의 기한이 옵션 값을 쓰는지
@BLECoreActor
final class OperationTimeoutOptionTests: XCTestCase {
    private let id = FakeDeviceSpec.defaultID
    private let port = CharacteristicRef(
        service: ServiceRef(uuid: BLEUUID(string: "1234")!, instanceIndex: 0), uuid: BLEUUID(string: "abcd")!, instanceIndex: 0
    )

    private final class Owner {}

    private func failure(_ body: () async throws -> Void) async -> BLEFailure? {
        do {
            try await body()
            return nil
        } catch let error as BLEError {
            return error.failure
        } catch {
            return nil
        }
    }

    // MARK: 공개 값

    nonisolated func testDefaultIsFiveSecondsAndOldInitCompiles() {
        XCTAssertEqual(BLEOptions().operationTimeoutMilliseconds, 5000)
        XCTAssertEqual(BLEOptions().operationTimeoutMilliseconds, Deadlines.operation)
        let old = BLEOptions(restoreIdentifier: "x")
        XCTAssertEqual(old.restoreIdentifier, "x")
        XCTAssertEqual(old.operationTimeoutMilliseconds, 5000)
        XCTAssertNotEqual(BLEOptions(operationTimeoutMilliseconds: 800), BLEOptions())
    }

    // MARK: GATT 큐 (OPERATION_TIMEOUT)

    /// client 가 만든 세션의 큐가 옵션 기한에서 끝난다. 기본 5000 보다 짧은 값이라 799ms 에 끝나지 않고 800ms 에 끝난다
    func testSessionQueueUsesOptionDeadline() async {
        let clock = VirtualClock()
        let client = ClientTestSupport.makeClient(options: BLEOptions(operationTimeoutMilliseconds: 800), clock: clock) {
            ClientTestSupport.makeCentral()
        }
        defer { client.close() }
        let session = client.runtime.registry.session(for: id)
        let waiter = session.operations.submit(.read, characteristic: port, start: {})
        var result: BLEFailure?
        let task = Task { @BLECoreActor in result = await self.failure { _ = try await waiter.value() } }
        let armed = await clock.waitForSleepers(1)
        XCTAssertTrue(armed)
        clock.advance(by: 799)
        await ClientTestSupport.settle()
        XCTAssertNil(result, "799ms 에는 끝나지 않는다")
        clock.advance(by: 1)
        let done = await ClientTestSupport.waitUntil { result != nil }
        XCTAssertTrue(done, "800ms 에 끝나야 한다")
        task.cancel()
        XCTAssertEqual(result?.code.value, "OPERATION_TIMEOUT")
        XCTAssertTrue(result?.message.contains("800ms") == true, result?.message ?? "")
    }

    /// 기한을 옵션보다 길게 줘도 그 값을 쓴다(상수 5000 으로 돌아가지 않는다)
    func testSessionQueueUsesLongerOptionDeadline() async {
        let clock = VirtualClock()
        let client = ClientTestSupport.makeClient(options: BLEOptions(operationTimeoutMilliseconds: 9000), clock: clock) {
            ClientTestSupport.makeCentral()
        }
        defer { client.close() }
        let session = client.runtime.registry.session(for: id)
        let waiter = session.operations.submit(.read, characteristic: port, start: {})
        var result: BLEFailure?
        let task = Task { @BLECoreActor in result = await self.failure { _ = try await waiter.value() } }
        _ = await clock.waitForSleepers(1)
        clock.advance(by: 5000)
        await ClientTestSupport.settle()
        XCTAssertNil(result, "5000ms 에는 끝나지 않는다")
        clock.advance(by: 4000)
        let done = await ClientTestSupport.waitUntil { result != nil }
        XCTAssertTrue(done, "9000ms 에 끝나야 한다")
        task.cancel()
        XCTAssertEqual(result?.code.value, "OPERATION_TIMEOUT")
    }

    // MARK: RSSI 차례 (RSSI_READ_TIMEOUT)

    func testRSSITurnUsesCallerDeadline() async {
        let clock = VirtualClock()
        let turn = RSSITurn()
        let waiter = turn.request(PeripheralID(rawValue: "A"), owner: Owner(), clock: clock, timeoutMilliseconds: 800, start: {})
        var result: BLEFailure?
        let task = Task { @BLECoreActor in result = await self.failure { _ = try await waiter.value() } }
        let armed = await clock.waitForSleepers(1)
        XCTAssertTrue(armed)
        clock.advance(by: 799)
        await ClientTestSupport.settle()
        XCTAssertNil(result)
        clock.advance(by: 1)
        let done = await ClientTestSupport.waitUntil { result != nil }
        XCTAssertTrue(done)
        task.cancel()
        XCTAssertEqual(result?.code.value, "RSSI_READ_TIMEOUT")
        XCTAssertEqual(result?.message, "RSSI 요청이 800ms 안에 답하지 않았다")
    }

    /// 차례는 client 사이에 공용이다. 기한은 보낸 참가자의 값이다
    func testSharedTurnUsesEachSendersDeadline() async {
        let clock = VirtualClock()
        let turn = RSSITurn()
        let a = turn.request(PeripheralID(rawValue: "A"), owner: Owner(), clock: clock, timeoutMilliseconds: 300, start: {})
        let b = turn.request(PeripheralID(rawValue: "B"), owner: Owner(), clock: clock, timeoutMilliseconds: 2000, start: {})
        var results: [String: BLEFailure] = [:]
        let ta = Task { @BLECoreActor in results["A"] = await self.failure { _ = try await a.value() } }
        let tb = Task { @BLECoreActor in results["B"] = await self.failure { _ = try await b.value() } }
        _ = await clock.waitForSleepers(1)
        clock.advance(by: 300)
        _ = await ClientTestSupport.waitUntil { results["A"] != nil }
        ta.cancel()
        XCTAssertEqual(results["A"]?.message, "RSSI 요청이 300ms 안에 답하지 않았다")
        _ = await clock.waitForSleepers(1)
        clock.advance(by: 1999)
        await ClientTestSupport.settle()
        XCTAssertNil(results["B"])
        clock.advance(by: 1)
        _ = await ClientTestSupport.waitUntil { results["B"] != nil }
        tb.cancel()
        XCTAssertEqual(results["B"]?.message, "RSSI 요청이 2000ms 안에 답하지 않았다")
    }
}
