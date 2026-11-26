import NucodeBleCore
import XCTest
@testable import NucodeBlePeripheral

final class AdvertisingCoreTests: XCTestCase {
    private typealias Core = AdvertisingCore
    private let a = AdvertiseRequest(serviceUUIDs: [BLEUUID(string: "180F")!], localName: "A")
    private let b = AdvertiseRequest(localName: "B")

    private func run(_ events: [Core.Event], from state: Core.State = Core.State()) -> (Core.State, [Core.Effect]) {
        var state = state
        var last: [Core.Effect] = []
        for event in events { (state, last) = Core.step(state, event) }
        return (state, last)
    }

    private func names(_ effects: [Core.Effect]) -> [String] {
        effects.map { effect in
            switch effect {
            case .platformStart: "platformStart"
            case .platformStop: "platformStop"
            case .armTimeout(let id): "armTimeout(\(id))"
            case .publish(.idle): "publish(idle)"
            case .publish(.advertising): "publish(advertising)"
            case .publish(.failed(let f)): "publish(failed:\(f.code.value))"
            case .finish(let id, .success): "finish(\(id),ok)"
            case .finish(let id, .failed(let f)): "finish(\(id),\(f.code.value))"
            case .finish(let id, .cancelled): "finish(\(id),cancelled)"
            case .closeStates: "closeStates"
            }
        }
    }

    func testStartThenPlatformSuccessPublishesAdvertisingAndFinishesCaller() {
        let (s1, e1) = Core.step(Core.State(), .startRequested(a, stopEpoch: 0))
        XCTAssertEqual(names(e1), ["platformStart", "armTimeout(1)"])
        let (_, e2) = Core.step(s1, .platformStarted(failure: nil))
        XCTAssertEqual(names(e2), ["publish(advertising)", "finish(1,ok)"])
    }

    func testSameRequestWhileAdvertisingIsNoOpAndDifferentIsRejected() {
        let (s, _) = run([.startRequested(a, stopEpoch: 0), .platformStarted(failure: nil)])
        guard case .alreadyAdvertising = Core.admission(s, a) else { return XCTFail("같은 요청은 무동작") }
        guard case .rejected(let f) = Core.admission(s, b) else { return XCTFail("다른 요청은 거절") }
        XCTAssertEqual(f.code, .advertisingAlreadyRunning)
        XCTAssertEqual(names(Core.step(s, .startRequested(a, stopEpoch: 0)).1), ["finish(2,ok)"])
        XCTAssertEqual(names(Core.step(s, .startRequested(b, stopEpoch: 0)).1), ["finish(2,ADVERTISING_ALREADY_RUNNING)"])
    }

    func testSameRequestWhileStartingJoinsAndDifferentIsRejected() {
        let (s, _) = run([.startRequested(a, stopEpoch: 0)])
        let (joined, e) = Core.step(s, .startRequested(a, stopEpoch: 0))
        XCTAssertEqual(names(e), [], "두 번째 같은 요청은 플랫폼을 다시 부르지 않는다")
        XCTAssertEqual(names(Core.step(joined, .platformStarted(failure: nil)).1), ["publish(advertising)", "finish(1,ok)", "finish(2,ok)"])
        XCTAssertEqual(names(Core.step(s, .startRequested(b, stopEpoch: 0)).1), ["finish(2,ADVERTISING_ALREADY_RUNNING)"])
    }

    func testStopWhileStartingFailsCallerWithStartFailedAndStaysIdle() {
        let (s, e) = run([.startRequested(a, stopEpoch: 0), .stopRequested])
        XCTAssertEqual(names(e), ["platformStop", "finish(1,ADVERTISING_START_FAILED)"])
        guard case .idle = s.published else { return XCTFail("상태는 idle") }
    }

    func testPlatformFailurePublishesFailed() {
        let failure = BLEFailure(code: .advertisingStartFailed, message: "x")
        let (_, e) = run([.startRequested(a, stopEpoch: 0), .platformStarted(failure: failure)])
        XCTAssertEqual(names(e), ["publish(failed:ADVERTISING_START_FAILED)", "finish(1,ADVERTISING_START_FAILED)"])
    }

    func testTimeoutFailsAndLateSuccessStopsPlatform() {
        let (s, e) = run([.startRequested(a, stopEpoch: 0), .timeoutFired(1)])
        XCTAssertEqual(names(e), ["platformStop", "publish(failed:OPERATION_TIMEOUT)", "finish(1,OPERATION_TIMEOUT)"])
        XCTAssertEqual(names(Core.step(s, .platformStarted(failure: nil)).1), ["platformStop"])
        XCTAssertEqual(names(Core.step(s, .platformStarted(failure: BLEFailure(code: .advertisingStartFailed, message: ""))).1), [])
    }

    func testStopWhileWaitingForAdapterFailsLaterStartWithoutPlatformCall() {
        let (s, _) = run([.stopRequested])
        XCTAssertEqual(names(Core.step(s, .startRequested(a, stopEpoch: 0)).1), ["finish(1,ADVERTISING_START_FAILED)"])
        XCTAssertEqual(names(Core.step(s, .startRequested(a, stopEpoch: 1)).1), ["platformStart", "armTimeout(1)"])
    }

    func testStaleTimeoutIsIgnored() {
        let (s, _) = run([.startRequested(a, stopEpoch: 0), .stopRequested, .startRequested(a, stopEpoch: 1)])
        XCTAssertEqual(names(Core.step(s, .timeoutFired(1)).1), [])
    }

    func testAdapterLostWhileAdvertisingPublishesStoppedByAdapterWithoutPlatformCall() {
        let (_, e) = run([.startRequested(a, stopEpoch: 0), .platformStarted(failure: nil), .adapterLost])
        XCTAssertEqual(names(e), ["publish(failed:ADVERTISING_STOPPED_BY_ADAPTER)"])
        let (_, e2) = run([.startRequested(a, stopEpoch: 0), .adapterLost])
        XCTAssertEqual(names(e2), ["publish(failed:ADVERTISING_STOPPED_BY_ADAPTER)", "finish(1,ADVERTISING_STOPPED_BY_ADAPTER)"])
    }

    func testStopAfterFailureReturnsToIdle() {
        let (_, e) = run([.startRequested(a, stopEpoch: 0), .platformStarted(failure: nil), .adapterLost, .stopRequested])
        XCTAssertEqual(names(e), ["publish(idle)"])
    }

    func testCloseEndsStartingCallerAndLaterStartIsClosed() {
        let (s, e) = run([.startRequested(a, stopEpoch: 0), .close])
        XCTAssertEqual(names(e), ["platformStop", "finish(1,PERIPHERAL_CLOSED)", "closeStates"])
        XCTAssertEqual(names(Core.step(s, .startRequested(a, stopEpoch: 0)).1), ["finish(2,PERIPHERAL_CLOSED)"])
        XCTAssertEqual(names(Core.step(s, .close).1), [], "close 는 멱등")
    }

    func testCloseWhileAdvertisingPublishesIdle() {
        let (_, e) = run([.startRequested(a, stopEpoch: 0), .platformStarted(failure: nil), .close])
        XCTAssertEqual(names(e), ["platformStop", "publish(idle)", "closeStates"])
    }

    func testLastCallerCancelledStopsPlatform() {
        let (s, e) = run([.startRequested(a, stopEpoch: 0), .startRequested(a, stopEpoch: 0), .callerCancelled(1)])
        XCTAssertEqual(names(e), ["finish(1,cancelled)"])
        XCTAssertEqual(names(Core.step(s, .callerCancelled(2)).1), ["finish(2,cancelled)", "platformStop"])
    }
}
