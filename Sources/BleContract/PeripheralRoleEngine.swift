import Foundation

/// 폰 호출 하나의 결과. `result` 레인에 남는 모양(`contract/peripheral-role/README.md` §기록)
public enum RoleCallOutcome: Sendable, Equatable {
    case ok
    /// `notify` 성공: `ok <sentTo 수> {<failed 의 실패 코드, 이름순, 쉼표>}`
    case notified(sentTo: Int, failedCodes: [String])
    case failed(code: String)
    case exception(typeName: String)

    var rendered: String {
        switch self {
        case .ok: "ok"
        case .notified(let n, let codes): "ok \(n) {\(codes.sorted().joined(separator: ","))}"
        case .failed(let code): "fail \(code)"
        case .exception(let typeName): "fail EXCEPTION:\(typeName)"
        }
    }
}

/// 상대 central 동작 하나의 결과. `central` 레인에 남는 모양
public enum RoleCentralOutcome: Sendable, Equatable {
    case ok
    /// 읽기 성공. 값은 대문자 16진수로 붙고, 빈 값이면 `ok` 만 남는다
    case read([UInt8])
    /// `scan` 이 기한 안에 못 찾음
    case none
    case failed(code: String)

    var rendered: String {
        switch self {
        case .ok: "ok"
        case .read(let bytes): bytes.isEmpty ? "ok" : "ok \(RoleSyntax.hex(bytes))"
        case .none: "none"
        case .failed(let code): "fail \(code)"
        }
    }
}

/// 공개 관찰과 상대 central 관찰을 밀어 넣는 입구. 어느 스레드에서 불러도 된다. 기록을 닫은 뒤의 관찰은 버린다
public final class RoleObserver: @unchecked Sendable {
    private let lock = NSLock()
    private var lanes: [RoleLane: [String]] = [:]
    private var closed = false
    private let onNotify: (@Sendable (String, [UInt8]?) -> Void)?

    public init() { onNotify = nil }

    /// `notify(_:value:)` 로 남긴 알림을 값과 함께 바로 넘겨받는다(상대 agent 가 알림을 중계로 보낼 때)
    public init(onNotify: @escaping @Sendable (_ symbol: String, _ value: [UInt8]?) -> Void) { self.onNotify = onNotify }

    /// 값 레인(`advertising` · `services` · `centrals`)은 시작 값을 넣고 바뀔 때만 남긴다(연속 중복 합침)
    public func record(_ entry: String, lane: RoleLane) {
        _ = keep(entry, lane)
    }

    /// 상대 central 이 받은 알림: `central` 레인에 `notify <기호>` 를 남긴다. 값은 레인에 남기지 않는다(진단용)
    public func notify(_ symbol: String, value: [UInt8]?) {
        if keep("notify \(symbol)", .central) { onNotify?(symbol, value) }
    }

    private func keep(_ entry: String, _ lane: RoleLane) -> Bool {
        lock.withLock { () -> Bool in
            guard !closed else { return false }
            if lane.isValueLane, lanes[lane]?.last == entry { return false }
            lanes[lane, default: []].append(entry)
            return true
        }
    }

    /// `services` 레인 모양 `{a,b}`(이름순, 공백 없음)
    public static func renderSet(_ symbols: some Sequence<String>) -> String {
        "{" + Set(symbols).sorted().joined(separator: ",") + "}"
    }

    public subscript(lane: RoleLane) -> [String] {
        lock.withLock { lanes[lane] ?? [] }
    }

    func close() {
        lock.withLock { closed = true }
    }

    var snapshot: [RoleLane: [String]] {
        lock.withLock { lanes }
    }
}

/// 시험 대상 폰(공개 API). sim 과 device 가 같은 모양을 쓴다
public protocol RoleTarget: Sendable {
    /// 첫 단계 전에 부른다. peripheral 을 만들고(iOS 는 `start()` 뒤 어댑터 Ready 까지) 관찰을 `observer` 에 잇는다
    func prepare(gatt: RoleGatt, observer: RoleObserver) async throws
    func call(_ call: RoleCall) async -> RoleCallOutcome
    /// 기록을 닫은 뒤 부른다. peripheral 을 `close` 한다
    func finish() async
}

/// 상대 central(sim: 가짜 central, device: 중계 너머 반대편 폰의 ble-core central)
public protocol RoleCentral: Sendable {
    /// 받은 알림은 `observer` 의 `central` 레인에 `notify <기호>` 로 남긴다. 앞 시나리오의 연결 · 구독이 남아 있으면 정리한다
    func prepare(scenario: String, gatt: RoleGatt, observer: RoleObserver) async throws
    /// core 실패는 `.failed` 결과다. 던지면 단계 실패다(응답 시간 초과, 실행할 수 없는 단계, 중계 끊김)
    func perform(_ step: RoleCentralStep) async throws -> RoleCentralOutcome
    /// 기록을 닫은 뒤 부른다. 연결이 있으면 끊는다
    func finish() async
}

/// 시나리오 한 번의 결과
public struct RoleReport: Sendable {
    public let scenarioId: String
    public let lanes: [RoleLane: [String]]
    public let verdict: Verdict

    /// `CONTRACT|<플랫폼>|<id>|<레인>|<기록>` 줄들(레인 순서는 `RoleLane` 선언 순서)과 끝의 verdict 줄
    public func lines(platform: String) -> [String] {
        RoleLane.allCases.flatMap { lane in
            (lanes[lane] ?? []).map { "CONTRACT|\(platform)|\(scenarioId)|\(lane.rawValue)|\($0)" }
        } + [ContractLog.verdictLine(verdict, platform: platform, scenarioId: scenarioId)]
    }
}

/// 단계를 차례로 실행하고 레인을 판정한다. 호출의 실패는 결과 줄이고, 기다림 시간 초과와 준비 실패만 단계 실패다
public struct RoleEngine: Sendable {
    public let clock: ContractClock
    /// 마지막 단계 뒤 늦게 오는 관찰을 받으려고 기록을 닫기 전에 기다리는 시간(시나리오 ms)
    public let settleMs: Int

    public init(clock: ContractClock = .continuous, settleMs: Int = 200) {
        self.clock = clock
        self.settleMs = settleMs
    }

    static let pollMs = 10

    public func run(_ scenario: RoleScenario, target: some RoleTarget, central: some RoleCentral) async -> RoleReport {
        let observer = RoleObserver()
        var failure: String?
        do {
            try await target.prepare(gatt: scenario.gatt, observer: observer)
            try await central.prepare(scenario: scenario.id, gatt: scenario.gatt, observer: observer)
        } catch {
            failure = "prepare: \(error)"
        }
        if failure == nil {
            failure = await runSteps(scenario, target: target, central: central, observer: observer)
        }
        try? await clock.sleep(settleMs)
        observer.close()
        await central.finish()
        await target.finish()

        let lanes = observer.snapshot
        let verdict: Verdict
        if let failure {
            verdict = .fail(reason: failure)
        } else {
            let mismatched = RoleLane.allCases.filter { lane in
                guard let expected = scenario.expect[lane] else { return false }
                return !ContractMatcher.matches(expected: expected, actual: lanes[lane] ?? [])
            }
            verdict = mismatched.isEmpty ? .pass : .fail(reason: "mismatch: " + mismatched.map(\.rawValue).joined(separator: ","))
        }
        return RoleReport(scenarioId: scenario.id, lanes: lanes, verdict: verdict)
    }

    /// 단계 실패면 그 이유
    private func runSteps(_ scenario: RoleScenario, target: some RoleTarget, central: some RoleCentral, observer: RoleObserver) async -> String? {
        for (i, step) in scenario.steps.enumerated() {
            switch step {
            case .call(let call):
                let outcome = await target.call(call)
                observer.record(Self.line(call.name, call.symbol, outcome.rendered), lane: .result)
            case .central(let action):
                let outcome: RoleCentralOutcome
                do {
                    outcome = try await central.perform(RoleCentralStep(action: action, wire: scenario.wireSteps[i]))
                } catch {
                    return "steps[\(i)]: central \(action.name): \(error)"
                }
                observer.record(Self.line(action.name, action.symbol, outcome.rendered), lane: .central)
            case .await(let lane, let condition, let timeoutMs):
                if !(await wait(lane: lane, condition: condition, timeoutMs: timeoutMs, observer: observer)) {
                    return "steps[\(i)]: await \(lane.rawValue) timed out"
                }
            }
        }
        return nil
    }

    private func wait(lane: RoleLane, condition: RoleAwaitCondition, timeoutMs: Int, observer: RoleObserver) async -> Bool {
        var waited = 0
        while true {
            let entries = observer[lane]
            switch condition {
            case .is(let pattern):
                if let last = entries.last, ContractMatcher.matchesEntry(pattern: pattern, entry: last) { return true }
            case .count(let n):
                if entries.count >= n { return true }
            }
            guard waited < timeoutMs else { return false }
            do { try await clock.sleep(Self.pollMs) } catch { return false }
            waited += Self.pollMs
        }
    }

    static func line(_ name: String, _ symbol: String?, _ outcome: String) -> String {
        [name, symbol, outcome].compactMap { $0 }.joined(separator: " ")
    }
}
