import NucodeBleCore

/// 광고 수명의 상태 기계(peripheral-api.md §4). `(상태, 사건) → (새 상태, 할 일 목록)` 순수 함수다.
/// 입출력·시간·스레드·플랫폼 타입을 쓰지 않는다. 기한은 `armTimeout`/`timeoutFired` 로 오간다.
/// 근거: 광고 단계, 시작을 기다리는 호출자들, 시작 시도 번호가 한 사건에서 함께 바뀐다.
///
/// 할 일 순서: 시작은 platformStart → armTimeout, 끝남은 platformStop → publish → finish(호출 순서).
package enum AdvertisingCore {
    package typealias CallerID = UInt64
    package typealias AttemptID = UInt64

    package enum Phase {
        case idle
        /// 시작을 기다린다. `callers` 는 같은 요청으로 기다리는 호출자(먼저 온 것이 앞)
        case starting(AdvertiseRequest, attempt: AttemptID, callers: [CallerID])
        case advertising(AdvertiseRequest)
    }

    package struct State {
        package fileprivate(set) var phase: Phase = .idle
        /// 게시된 값
        package fileprivate(set) var published: AdvertisingState = .idle
        package fileprivate(set) var lastCallerID: CallerID = 0
        package fileprivate(set) var lastAttemptID: AttemptID = 0
        /// `stopRequested` 마다 1 늘어난다. 어댑터 판정을 기다리는 동안 멈춤이 있었는지 가린다
        package fileprivate(set) var stopEpoch: UInt64 = 0
        package fileprivate(set) var isClosed = false

        package init() {}
    }

    package enum Event {
        /// 어댑터 판정과 크기 검사를 지난 시작 요청. `stopEpoch` 는 판정 대기 전에 읽은 값이다
        case startRequested(AdvertiseRequest, stopEpoch: UInt64)
        /// 플랫폼 시작 알림. nil 이면 성공
        case platformStarted(failure: BLEFailure?)
        case timeoutFired(AttemptID)
        case callerCancelled(CallerID)
        case stopRequested
        /// 어댑터가 Ready 를 벗어났다
        case adapterLost
        case close
    }

    package enum Outcome {
        case success
        case failed(BLEFailure)
        case cancelled
    }

    package enum Effect {
        case platformStart(AdvertiseRequest)
        case platformStop
        case armTimeout(AttemptID)
        case publish(AdvertisingState)
        case finish(CallerID, Outcome)
        case closeStates
    }

    package enum Admission {
        /// 같은 요청으로 이미 광고 중이다. 아무 일도 하지 않는다
        case alreadyAdvertising
        case rejected(BLEFailure)
        case proceed
    }

    // MARK: 질의

    /// 다음 `startRequested` 가 받을 호출자 번호
    package static func nextCallerID(_ state: State) -> CallerID { state.lastCallerID + 1 }

    /// 시작 요청을 받아도 되는지. 진입 계층이 크기 검사 전에, `startRequested` 가 다시 한 번 부른다
    package static func admission(_ state: State, _ request: AdvertiseRequest) -> Admission {
        switch state.phase {
        case .idle:
            return .proceed
        case .advertising(let current), .starting(let current, _, _):
            if current == request {
                if case .advertising = state.phase { return .alreadyAdvertising }
                return .proceed
            }
            return .rejected(BLEFailure(code: .advertisingAlreadyRunning, message: "다른 요청으로 이미 광고 중이다"))
        }
    }

    // MARK: 전이

    package static func step(_ state: State, _ event: Event) -> (State, [Effect]) {
        var next = state
        var effects: [Effect] = []
        switch event {
        case .startRequested(let request, let stopEpoch):
            next.lastCallerID += 1
            let caller = next.lastCallerID
            if next.isClosed {
                effects.append(.finish(caller, .failed(closedFailure)))
                break
            }
            if stopEpoch != next.stopEpoch {
                // Android 는 판정이 동기라 이 창이 없다. 시작 대기 중 멈춤과 같은 결과로 맞춘다
                effects.append(.finish(caller, .failed(stoppedWhileStarting)))
                break
            }
            switch admission(next, request) {
            case .alreadyAdvertising:
                effects.append(.finish(caller, .success))
            case .rejected(let failure):
                effects.append(.finish(caller, .failed(failure)))
            case .proceed:
                if case .starting(let current, let attempt, let callers) = next.phase {
                    next.phase = .starting(current, attempt: attempt, callers: callers + [caller])
                } else {
                    next.lastAttemptID += 1
                    next.phase = .starting(request, attempt: next.lastAttemptID, callers: [caller])
                    effects.append(.platformStart(request))
                    effects.append(.armTimeout(next.lastAttemptID))
                }
            }

        case .platformStarted(let failure):
            guard case .starting(let request, _, let callers) = next.phase else {
                // 멈춘 뒤·기한 뒤에 온 성공: OS 는 광고를 시작했으니 상태와 맞게 멈춘다
                if failure == nil, !isAdvertising(next) { effects.append(.platformStop) }
                break
            }
            if let failure {
                end(&next, &effects, publish: .failed(failure), callers: callers, outcome: .failed(failure), stopPlatform: false)
            } else {
                next.phase = .advertising(request)
                publish(&next, &effects, .advertising(request))
                for caller in callers { effects.append(.finish(caller, .success)) }
            }

        case .timeoutFired(let attempt):
            guard case .starting(_, let current, let callers) = next.phase, current == attempt else { break }
            let failure = BLEFailure(code: .operationTimeout, message: "광고 시작 알림이 기한 안에 오지 않았다")
            end(&next, &effects, publish: .failed(failure), callers: callers, outcome: .failed(failure), stopPlatform: true)

        case .callerCancelled(let caller):
            guard case .starting(let request, let attempt, let callers) = next.phase, callers.contains(caller) else { break }
            let remaining = callers.filter { $0 != caller }
            effects.append(.finish(caller, .cancelled))
            if remaining.isEmpty {
                // 기다리는 호출자가 없으면 OS 가 뒤늦게 시작하지 않게 멈춘다. 게시 값은 그대로 둔다
                next.phase = .idle
                effects.append(.platformStop)
            } else {
                next.phase = .starting(request, attempt: attempt, callers: remaining)
            }

        case .stopRequested:
            guard !next.isClosed else { break }
            next.stopEpoch += 1
            switch next.phase {
            case .starting(_, _, let callers):
                end(&next, &effects, publish: .idle, callers: callers, outcome: .failed(stoppedWhileStarting), stopPlatform: true)
            case .advertising:
                end(&next, &effects, publish: .idle, callers: [], outcome: .success, stopPlatform: true)
            case .idle:
                publish(&next, &effects, .idle)
            }

        case .adapterLost:
            guard !next.isClosed else { break }
            let failure = BLEFailure(code: .advertisingStoppedByAdapter, message: "블루투스가 꺼지거나 권한을 잃어 광고가 멈췄다")
            switch next.phase {
            case .starting(_, _, let callers):
                // 꺼진 manager 에 stopAdvertising 을 부르지 않는다(OS 가 이미 멈췄다)
                end(&next, &effects, publish: .failed(failure), callers: callers, outcome: .failed(failure), stopPlatform: false)
            case .advertising:
                end(&next, &effects, publish: .failed(failure), callers: [], outcome: .success, stopPlatform: false)
            case .idle:
                break
            }

        case .close:
            guard !next.isClosed else { break }
            next.isClosed = true
            let failure = closedFailure
            switch next.phase {
            case .starting(_, _, let callers):
                end(&next, &effects, publish: .idle, callers: callers, outcome: .failed(failure), stopPlatform: true)
            case .advertising:
                end(&next, &effects, publish: .idle, callers: [], outcome: .success, stopPlatform: true)
            case .idle:
                publish(&next, &effects, .idle)
            }
            effects.append(.closeStates)
        }
        return (next, effects)
    }

    // MARK: 내부

    private static let stoppedWhileStarting = BLEFailure(code: .advertisingStartFailed, message: "시작을 기다리는 중에 광고를 멈췄다")

    package static let closedFailure = BLEFailure(code: .peripheralClosed, message: "peripheral 이 닫혔다")

    private static func isAdvertising(_ state: State) -> Bool {
        if case .advertising = state.phase { return true }
        return false
    }

    private static func end(
        _ state: inout State,
        _ effects: inout [Effect],
        publish value: AdvertisingState,
        callers: [CallerID],
        outcome: Outcome,
        stopPlatform: Bool
    ) {
        state.phase = .idle
        if stopPlatform { effects.append(.platformStop) }
        publish(&state, &effects, value)
        for caller in callers { effects.append(.finish(caller, outcome)) }
    }

    /// `idle` 에서 `idle` 로는 다시 게시하지 않는다
    private static func publish(_ state: inout State, _ effects: inout [Effect], _ value: AdvertisingState) {
        if case .idle = state.published, case .idle = value { return }
        state.published = value
        effects.append(.publish(value))
    }
}
