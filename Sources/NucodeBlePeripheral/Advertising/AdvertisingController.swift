import Foundation
import NucodeBleCore

/// 광고 상태와 플랫폼 광고 하나의 소유자. `startAdvertising`·`stopAdvertising` 을 부르는 곳은 여기뿐이다.
/// 판정은 `AdvertisingCore.step` 이 하고, 여기는 사건을 넘기고 할 일(플랫폼 호출·기한·게시·Waiter)을 실행한다.
/// 근거: 광고는 시작한 호출보다 오래 살고, 시작·멈춤·어댑터·close 네 경로가 같은 광고를 바꾼다.
@BLECoreActor
package final class AdvertisingController {
    package let states = StateBroadcaster<AdvertisingState>(.idle)
    private let clock: any BLEClock
    private let timeoutMilliseconds: Int
    private var manager: (any PeripheralManagerPort)?
    /// 광고 상태의 유일한 주인. 대입은 `dispatch` 안에서만 한다
    private var core = AdvertisingCore.State()
    private var waiters: [AdvertisingCore.CallerID: Waiter<Void>] = [:]
    private var timer: Task<Void, Never>?

    package init(clock: any BLEClock, timeoutMilliseconds: Int) {
        self.clock = clock
        self.timeoutMilliseconds = timeoutMilliseconds
    }

    package var isClosed: Bool { core.isClosed }

    package func attach(_ manager: any PeripheralManagerPort) {
        self.manager = manager
    }

    // MARK: 명령

    /// 어댑터 판정 대기 전에 읽어 `start` 에 돌려준다
    package var stopEpoch: UInt64 { core.stopEpoch }

    /// 시작 기한 Task 가 살아 있는가(시험용)
    package var hasPendingTimeout: Bool { timer != nil }

    package func admission(_ request: AdvertiseRequest) -> AdvertisingCore.Admission {
        AdvertisingCore.admission(core, request)
    }

    /// 어댑터 판정 뒤 동기로 부른다. 돌려준 호출자 번호로 기다리고, 취소되면 `cancel` 에 돌려준다
    package func start(_ request: AdvertiseRequest, stopEpoch: UInt64) -> (AdvertisingCore.CallerID, Waiter<Void>) {
        let caller = AdvertisingCore.nextCallerID(core)
        let waiter = Waiter<Void>()
        waiters[caller] = waiter
        dispatch(.startRequested(request, stopEpoch: stopEpoch))
        return (caller, waiter)
    }

    package func cancel(_ caller: AdvertisingCore.CallerID) {
        dispatch(.callerCancelled(caller))
    }

    package func stop() {
        dispatch(.stopRequested)
    }

    // MARK: 플랫폼 사건

    package func adapterChanged(_ value: AdapterState) {
        if value != .ready { dispatch(.adapterLost) }
    }

    package func didStartAdvertising(error: PortError?) {
        dispatch(.platformStarted(failure: error.map(Self.startFailure)))
    }

    package func close() {
        dispatch(.close)
        manager = nil
    }

    // MARK: 사건과 할 일

    private func dispatch(_ event: AdvertisingCore.Event) {
        let (next, effects) = AdvertisingCore.step(core, event)
        core = next
        for effect in effects { perform(effect) }
    }

    private func perform(_ effect: AdvertisingCore.Effect) {
        switch effect {
        case .platformStart(let request):
            manager?.startAdvertising(localName: request.localName, serviceUUIDs: request.serviceUUIDs)
        case .platformStop:
            timer?.cancel()
            timer = nil
            manager?.stopAdvertising()
        case .armTimeout(let attempt):
            timer?.cancel()
            let milliseconds = timeoutMilliseconds
            timer = Task { @BLECoreActor [weak self, clock] in
                do { try await clock.sleep(milliseconds: milliseconds) } catch { return }
                self?.dispatch(.timeoutFired(attempt))
            }
        case .publish(let value):
            // 게시는 시작 시도가 끝났다는 뜻이다(성공·실패·멈춤·어댑터 상실). 기한 Task 를 남기지 않는다
            timer?.cancel()
            timer = nil
            states.send(value)
        case .finish(let caller, let outcome):
            guard let waiter = waiters.removeValue(forKey: caller) else { return }
            switch outcome {
            case .success: waiter.resolve(.success(()))
            case .failed(let failure): waiter.resolve(.failure(BLEError(failure: failure)))
            case .cancelled: waiter.resolve(.failure(CancellationError()))
            }
        case .closeStates:
            timer?.cancel()
            timer = nil
            states.close()
        }
    }

    // MARK: 플랫폼 오류 옮김

    /// `CBError.alreadyAdvertising`(9). 모듈이 같은·다른 요청을 먼저 가르므로 보통 나지 않는다
    private static let alreadyAdvertising = 9

    private static func startFailure(_ error: PortError) -> BLEFailure {
        let detail = PlatformDetail(ios: .init(domain: error.domain, code: error.code))
        if error.domain == "CBErrorDomain", error.code == alreadyAdvertising {
            return BLEFailure(code: .advertisingAlreadyRunning, message: error.message, platformDetail: detail)
        }
        return BLEFailure(code: .advertisingStartFailed, message: error.message, platformDetail: detail)
    }
}
