import NucodeBleCore
import XCTest
@testable import NucodeBlePeripheral

final class PeripheralRuntimeTests: XCTestCase {
    private let request = AdvertiseRequest(serviceUUIDs: [BLEUUID(string: "180F")!], localName: "LAB")

    private func states(_ peripheral: DefaultBLEPeripheral) -> [String] {
        runOnCore { [runtime = peripheral.runtime] in
            switch runtime.advertising.states.value {
            case .idle: ["idle"]
            case .advertising: ["advertising"]
            case .failed(let f): ["failed:\(f.code.value)"]
            }
        }
    }

    private func adapter(_ peripheral: DefaultBLEPeripheral) -> AdapterState {
        runOnCore { [runtime = peripheral.runtime] in runtime.adapter.current }
    }

    private func expectFailure(_ code: String, _ body: () async throws -> Void, file: StaticString = #filePath, line: UInt = #line) async {
        do {
            try await body()
            XCTFail("\(code) 를 던져야 한다", file: file, line: line)
        } catch {
            XCTAssertEqual(failureCode(error), code, "\(error)", file: file, line: line)
        }
    }

    func testCloseWhileWaitingForAdapterThrowsPeripheralClosed() async throws {
        let h = await PeripheralHarness(state: .unknown)
        h.peripheral.start()
        let task = Task { [peripheral = h.peripheral, request] in try await peripheral.startAdvertising(request) }
        try await Task.sleep(for: .milliseconds(5))
        h.peripheral.close()
        await expectFailure("PERIPHERAL_CLOSED") { try await task.value }
    }

    func testStartAdvertisingSucceedsAndPublishesAdvertising() async throws {
        let h = await PeripheralHarness()
        h.peripheral.start()
        try await h.peripheral.startAdvertising(request)
        XCTAssertEqual(states(h.peripheral), ["advertising"])
        let calls = await h.manager.startCalls
        XCTAssertEqual(calls.count, 1)
        XCTAssertEqual(calls.first?.localName, "LAB")
        try await h.peripheral.startAdvertising(request)
        let again = await h.manager.startCalls.count
        XCTAssertEqual(again, 1, "같은 요청은 플랫폼을 다시 부르지 않는다")
        await expectFailure("ADVERTISING_ALREADY_RUNNING") { try await h.peripheral.startAdvertising(AdvertiseRequest(localName: "X")) }
    }

    func testTooLargeFailsBeforePlatformCall() async {
        let h = await PeripheralHarness()
        h.peripheral.start()
        await expectFailure("ADVERTISING_DATA_TOO_LARGE") {
            try await h.peripheral.startAdvertising(AdvertiseRequest(localName: String(repeating: "N", count: 27)))
        }
        let calls = await h.manager.startCalls.count
        XCTAssertEqual(calls, 0)
        XCTAssertEqual(states(h.peripheral), ["idle"])
    }

    func testStopWhileStartingThrowsStartFailedAndStaysIdle() async throws {
        let h = await PeripheralHarness()
        await setHold(h)
        h.peripheral.start()
        let task = Task { [peripheral = h.peripheral, request] in try await peripheral.startAdvertising(request) }
        try await waitUntil { await h.manager.startCalls.count == 1 }
        await h.peripheral.stopAdvertising()
        await expectFailure("ADVERTISING_START_FAILED") { try await task.value }
        XCTAssertEqual(states(h.peripheral), ["idle"])
        let stops = await h.manager.stopCalls
        XCTAssertEqual(stops, 1)
    }

    func testStopWhileWaitingForAdapterFailsStartAndNeverAdvertises() async throws {
        let h = await PeripheralHarness(state: .unknown)
        h.peripheral.start()
        let task = Task { [peripheral = h.peripheral, request] in try await peripheral.startAdvertising(request) }
        try await Task.sleep(for: .milliseconds(5))
        await h.peripheral.stopAdvertising()
        runOnCore { h.manager.setState(.poweredOn) }
        await expectFailure("ADVERTISING_START_FAILED") { try await task.value }
        XCTAssertEqual(states(h.peripheral), ["idle"])
        let calls = await h.manager.startCalls.count
        XCTAssertEqual(calls, 0)
    }

    func testStartTimeoutTaskEndsWhenStartFailsOrAdapterIsLost() async throws {
        let h = await PeripheralHarness()
        await setHold(h)
        h.peripheral.start()
        let failing = Task { [peripheral = h.peripheral, request] in try await peripheral.startAdvertising(request) }
        try await waitUntil { await h.manager.startCalls.count == 1 }
        runOnCore { h.manager.deliverStart(error: PortError(domain: "CBErrorDomain", code: 0, message: "x")) }
        await expectFailure("ADVERTISING_START_FAILED") { try await failing.value }
        XCTAssertFalse(runOnCore { h.runtime.advertising.hasPendingTimeout })

        let lost = Task { [peripheral = h.peripheral, request] in try await peripheral.startAdvertising(request) }
        try await waitUntil { await h.manager.startCalls.count == 2 }
        runOnCore { h.manager.setState(.poweredOff) }
        await expectFailure("ADVERTISING_STOPPED_BY_ADAPTER") { try await lost.value }
        XCTAssertFalse(runOnCore { h.runtime.advertising.hasPendingTimeout })
    }

    func testStartCallbackTimeoutThrowsOperationTimeout() async throws {
        let h = await PeripheralHarness()
        await setHold(h)
        h.peripheral.start()
        await expectFailure("OPERATION_TIMEOUT") { try await h.peripheral.startAdvertising(request) }
        XCTAssertEqual(states(h.peripheral), ["failed:OPERATION_TIMEOUT"])
    }

    func testPlatformAlreadyAdvertisingMapsToAlreadyRunning() async throws {
        let h = await PeripheralHarness()
        h.peripheral.start()
        runOnCore { h.manager.markAdvertisingWithoutCallback() }
        await expectFailure("ADVERTISING_ALREADY_RUNNING") { try await h.peripheral.startAdvertising(request) }
    }

    func testPowerOffWhileAdvertisingPublishesStoppedByAdapter() async throws {
        let h = await PeripheralHarness()
        h.peripheral.start()
        try await h.peripheral.startAdvertising(request)
        runOnCore { h.manager.setState(.poweredOff) }
        XCTAssertEqual(states(h.peripheral), ["failed:ADVERTISING_STOPPED_BY_ADAPTER"])
        XCTAssertEqual(adapter(h.peripheral), .poweredOff)
        await expectFailure("ADAPTER_UNAVAILABLE") { try await h.peripheral.startAdvertising(request) }
        runOnCore { h.manager.setState(.poweredOn) }
        XCTAssertEqual(states(h.peripheral), ["failed:ADVERTISING_STOPPED_BY_ADAPTER"], "다시 켜져도 광고를 다시 시작하지 않는다")
    }

    func testCloseStopsAdvertisingAndLaterCommandsAreClosed() async throws {
        let h = await PeripheralHarness()
        h.peripheral.start()
        try await h.peripheral.startAdvertising(request)
        h.peripheral.close()
        h.peripheral.close()
        XCTAssertEqual(states(h.peripheral), ["idle"])
        let stops = await h.manager.stopCalls
        XCTAssertEqual(stops, 1)
        await expectFailure("PERIPHERAL_CLOSED") { try await h.peripheral.startAdvertising(request) }
        await h.peripheral.stopAdvertising()
        var ended = 0
        for await _ in h.peripheral.advertisingStates { ended += 1 }
        XCTAssertEqual(ended, 1, "닫힌 흐름은 마지막 값 하나를 주고 끝난다")
    }

    func testMissingUsageDescriptionDoesNotCreateManager() async {
        let h = await PeripheralHarness(usageDescription: false)
        h.peripheral.start()
        XCTAssertEqual(adapter(h.peripheral), .unauthorized(canRequest: false))
        await expectFailure("PERMISSION_DENIED") { try await h.peripheral.startAdvertising(request) }
        let delegateSet = runOnCore { h.manager.delegate != nil }
        XCTAssertFalse(delegateSet)
    }

    func testBeforeStartAdapterComesFromAuthorization() async {
        let denied = await PeripheralHarness(authorization: .denied)
        XCTAssertEqual(adapter(denied.peripheral), .unauthorized(canRequest: false))
        let allowed = await PeripheralHarness(authorization: .allowedAlways)
        XCTAssertEqual(adapter(allowed.peripheral), .unknown)
        // start() 전 명령은 unknown 을 2000ms(배율 0.01) 기다린 뒤 실패한다
        await expectFailure("ADAPTER_UNAVAILABLE") { try await allowed.peripheral.startAdvertising(request) }
    }

    func testCallerCancellationStopsPendingStart() async throws {
        let h = await PeripheralHarness()
        await setHold(h)
        h.peripheral.start()
        let task = Task { [peripheral = h.peripheral, request] in try await peripheral.startAdvertising(request) }
        try await waitUntil { await h.manager.startCalls.count == 1 }
        task.cancel()
        do {
            try await task.value
            XCTFail("취소돼야 한다")
        } catch {
            XCTAssertTrue(error is CancellationError, "\(error)")
        }
        try await waitUntil { await h.manager.stopCalls == 1 }
        XCTAssertEqual(states(h.peripheral), ["idle"])
    }

    // MARK: 도움

    private func setHold(_ h: PeripheralHarness) async {
        runOnCore { h.manager.holdStart = true }
    }

    private func waitUntil(_ condition: () async -> Bool) async throws {
        for _ in 0..<200 {
            if await condition() { return }
            try await Task.sleep(for: .milliseconds(2))
        }
        XCTFail("조건이 400ms 안에 참이 되지 않았다")
    }
}
