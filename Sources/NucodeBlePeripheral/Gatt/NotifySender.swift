import Foundation
import NucodeBleCore

/// 알림 대기열의 유일한 주인(peripheral-api.md §5.5). `updateValue` 를 부르는 곳은 여기뿐이다.
/// 대기열은 전역 하나이고 한 번에 하나씩 보낸다. `updateValue` 가 false 면 `peripheralManagerIsReady` 를 기다린다.
/// 근거: 여러 `notify` 호출이 OS 대기열 하나를 나눠 쓰고, 준비 알림·기한·어댑터 꺼짐·close 가 같은 차례를 바꾼다.
@BLECoreActor
package final class NotifySender {
    private struct Job {
        let value: Data
        let ref: LocalCharacteristicRef
        let targets: [CentralID]
        var index = 0
        var sentTo: [CentralID] = []
        var failed: [CentralID: BLEFailure] = [:]
        let waiter: Waiter<NotifyResult>
    }

    private let clock: any BLEClock
    private let timeoutMilliseconds: Int
    private let registry: CentralRegistry
    private var manager: (any PeripheralManagerPort)?
    private var jobs: [Job] = []
    /// 맨 앞 작업이 준비 알림을 기다린다
    private var timer: Task<Void, Never>?
    /// 기한 하나마다 는다. 취소 전에 이미 깨어난 기한이 새 기한을 덮지 않게 대조한다(GattServerController.pump 와 같다)
    private var attempt = 0
    private var isClosed = false
    /// 서비스가 아직 등록돼 있는가(GattServerController 가 답한다). 지워졌으면 그 central 은 `LOCAL_ATTRIBUTE_NOT_FOUND`
    package var hasAttribute: (LocalCharacteristicRef) -> Bool = { _ in true }

    package init(clock: any BLEClock, timeoutMilliseconds: Int, registry: CentralRegistry) {
        self.clock = clock
        self.timeoutMilliseconds = timeoutMilliseconds
        self.registry = registry
    }

    package func attach(_ manager: any PeripheralManagerPort) {
        self.manager = manager
    }

    /// 검사와 값 저장 뒤 부른다. 호출자가 떠나도 들어간 알림은 끝까지 간다
    package func enqueue(_ value: Data, for ref: LocalCharacteristicRef, to targets: [CentralID]) -> Waiter<NotifyResult> {
        let waiter = Waiter<NotifyResult>()
        if isClosed {
            waiter.resolve(.failure(BLEError(failure: AdvertisingCore.closedFailure)))
            return waiter
        }
        jobs.append(Job(value: value, ref: ref, targets: targets, waiter: waiter))
        if jobs.count == 1 { pump() }
        return waiter
    }

    package func isReadyToUpdate() {
        guard timer != nil else { return }
        timer?.cancel()
        timer = nil
        pump()
    }

    /// 대기 중 블루투스가 꺼졌다. 남은 central 은 `ADAPTER_UNAVAILABLE` 로 끝낸다
    package func adapterLost() {
        failAll(BLEFailure(code: .adapterUnavailable, message: "알림을 기다리는 중에 블루투스가 꺼졌다"))
    }

    package func close() {
        guard !isClosed else { return }
        isClosed = true
        timer?.cancel()
        timer = nil
        let pending = jobs
        jobs.removeAll()
        for job in pending { job.waiter.resolve(.failure(BLEError(failure: AdvertisingCore.closedFailure))) }
        manager = nil
    }

    // MARK: 내부

    private func pump() {
        while !jobs.isEmpty, timer == nil {
            var job = jobs[0]
            while job.index < job.targets.count {
                let central = job.targets[job.index]
                if !hasAttribute(job.ref) {
                    job.failed[central] = BLEFailure(code: .localAttributeNotFound, message: "알림 차례 전에 서비스가 지워졌다")
                    job.index += 1
                    continue
                }
                // 대상은 차례가 왔을 때 구독 중인 central 이다. 그 사이 해지하거나 끊긴 central 은 sentTo · failed 어디에도 넣지 않는다(peripheral-api §5.5 notify)
                if !registry.isSubscribed(central, to: job.ref) {
                    job.index += 1
                    continue
                }
                switch manager?.updateValue(job.value, for: job.ref, onlyTo: central) {
                case true?:
                    job.sentTo.append(central)
                case false?:
                    jobs[0] = job
                    armTimeout()
                    return
                case nil:
                    job.failed[central] = BLEFailure(code: .localAttributeNotFound, message: "알림 차례 전에 서비스가 지워졌다")
                }
                job.index += 1
            }
            jobs.removeFirst()
            job.waiter.resolve(.success(NotifyResult(sentTo: job.sentTo, failed: job.failed)))
        }
    }

    private func armTimeout() {
        let milliseconds = timeoutMilliseconds
        attempt += 1
        let mine = attempt
        timer = Task { @BLECoreActor [weak self, clock] in
            do { try await clock.sleep(milliseconds: milliseconds) } catch { return }
            guard let self, self.attempt == mine, self.timer != nil, !self.jobs.isEmpty else { return }
            self.timer = nil
            let central = self.jobs[0].targets[self.jobs[0].index]
            self.jobs[0].failed[central] = BLEFailure(code: .operationTimeout, message: "알림 대기열이 기한 안에 비지 않았다")
            self.jobs[0].index += 1
            self.pump()
        }
    }

    private func failAll(_ failure: BLEFailure) {
        timer?.cancel()
        timer = nil
        let pending = jobs
        jobs.removeAll()
        for var job in pending {
            for central in job.targets[job.index...] { job.failed[central] = failure }
            job.waiter.resolve(.success(NotifyResult(sentTo: job.sentTo, failed: job.failed)))
        }
    }
}
