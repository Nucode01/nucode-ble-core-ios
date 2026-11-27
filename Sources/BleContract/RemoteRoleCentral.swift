import Foundation

/// device 실행의 상대 central: 단계를 중계 너머 상대 agent 에 보내고 응답을 기다린다(`lab/peripheral-role.md` §중계 메시지).
/// 한 실행(여러 시나리오)에 하나를 쓴다. `hello` 는 `connect` 에서 한 번이고 `seq` 는 실행 전체에서 1부터 는다.
/// 중계가 끊기면 이후 모든 요청은 `relay closed` 로 던지고, 러너는 `isClosed` 를 보고 남은 시나리오를 건너뛴다
public final class RemoteRoleCentral: RoleCentral, @unchecked Sendable {
    /// 응답 기다림 상한(ms). 정본 §중계 메시지 기다림 상한 표
    public struct Limits: Sendable {
        public var prepare = 40_000
        public var connect = 30_000
        /// scan 은 단계의 timeoutMs 에 더한다
        public var scanExtra = 5_000
        public var reply = 10_000

        public init() {}
    }

    public struct RelayError: Error, CustomStringConvertible, Equatable {
        public let description: String
        public init(description: String) { self.description = description }
        public static let closed = RelayError(description: "relay closed")
    }

    private let link: RelayLink
    private let platform: String
    private let clock: ContractClock
    private let limits: Limits

    private let lock = NSLock()
    private var nextSeq = 1
    private var pending: [Int: (request: RelayMessage.Request, done: CheckedContinuation<RelayMessage.Reply, Error>)] = [:]
    private var observer: RoleObserver?
    private var reader: Task<Void, Never>?
    private var closedReason: String?

    public init(link: RelayLink, platform: String = "ios", clock: ContractClock = .continuous, limits: Limits = Limits()) {
        self.link = link
        self.platform = platform
        self.clock = clock
        self.limits = limits
    }

    public var isClosed: Bool { lock.withLock { closedReason != nil } }

    /// 접속하고 `hello` 를 보낸다. 실행 처음에 한 번 부른다
    public func connect(timeoutMs: Int = 10_000) async throws {
        try await link.connect(timeoutMs: timeoutMs)
        let lines = link.lines
        lock.withLock {
            reader = Task { [weak self] in
                for await line in lines { self?.receive(line) }
                self?.shut("relay closed")
            }
        }
        link.send(RelayMessage.hello(role: "target", platform: platform))
    }

    public func close() {
        link.close()
    }

    public func prepare(scenario: String, gatt: RoleGatt, observer: RoleObserver) async throws {
        lock.withLock { self.observer = observer }
        let reply = try await request(.prepare, limitMs: limits.prepare) { .prepare(seq: $0, scenario: scenario, gatt: gatt.wire) }
        switch reply {
        case .ok: return
        case .error(let why), .code(let why): throw RelayError(description: "counterpart prepare: \(why)")
        }
    }

    public func perform(_ step: RoleCentralStep) async throws -> RoleCentralOutcome {
        let limit: Int = switch step.action {
        case .scan(_, let timeoutMs): timeoutMs + limits.scanExtra
        case .connect: limits.connect
        default: limits.reply
        }
        let reply = try await request(.perform, limitMs: limit) { .perform(seq: $0, step: step.wire) }
        switch reply {
        case .ok(let hex, let found):
            if case .scan = step.action { return found == true ? .ok : .none }
            if case .read = step.action { return .read(try RoleSyntax.upperHex(hex ?? "", path: "reply.hex")) }
            return .ok
        case .code(let code):
            return .failed(code: code)
        case .error(let why):
            throw RelayError(description: "counterpart: \(why)")
        }
    }

    /// 상대에게 연결 · 구독 정리를 시키고 응답을 기다린다. 끊긴 뒤면 바로 돌아온다
    public func finish() async {
        guard !isClosed else { return }
        _ = try? await request(.finish, limitMs: limits.reply) { .finish(seq: $0) }
        lock.withLock { observer = nil }
    }

    // MARK: 요청과 응답

    private func request(
        _ kind: RelayMessage.Request,
        limitMs: Int,
        _ message: (Int) -> RelayMessage.FromTarget
    ) async throws -> RelayMessage.Reply {
        let (seq, closed) = lock.withLock { () -> (Int, Bool) in
            defer { nextSeq += 1 }
            return (nextSeq, closedReason != nil)
        }
        if closed { throw RelayError.closed }
        let line = RelayMessage.line(message(seq))
        let timer = Task { [clock] in
            try? await clock.sleep(limitMs)
            guard !Task.isCancelled else { return }
            self.fail(seq, RelayError(description: "no \(kind.rawValue) reply within \(limitMs)ms"))
        }
        defer { timer.cancel() }
        return try await withCheckedThrowingContinuation { done in
            let stillOpen = lock.withLock { () -> Bool in
                guard closedReason == nil else { return false }
                pending[seq] = (kind, done)
                return true
            }
            guard stillOpen else { return done.resume(throwing: RelayError.closed) }
            link.send(line)
        }
    }

    /// 받은 순서대로 부른다. 알림은 받는 즉시 `central` 레인에 남겨, 뒤에 온 응답의 결과 줄보다 앞선다
    private func receive(_ line: String) {
        let message: RelayMessage.FromCounterpart
        do {
            message = try RelayMessage.parseFromCounterpart(line)
        } catch {
            // 중계가 같은 규칙으로 읽으므로 여기 닿으면 중계도 닫는다
            shut("relay closed (bad counterpart line: \(error))")
            link.close()
            return
        }
        switch message {
        case .notify(let char, _):
            lock.withLock { observer }?.record("notify \(char)", lane: .central)
        case .reply(let kind, let seq, let reply):
            // seq 가 없는 응답은 시간 초과 뒤 늦게 온 것이라 버린다
            let waiting = lock.withLock { () -> CheckedContinuation<RelayMessage.Reply, Error>? in
                guard let entry = pending[seq], entry.request == kind else { return nil }
                pending[seq] = nil
                return entry.done
            }
            waiting?.resume(returning: reply)
        }
    }

    private func fail(_ seq: Int, _ error: Error) {
        lock.withLock { pending.removeValue(forKey: seq) }?.done.resume(throwing: error)
    }

    private func shut(_ reason: String) {
        let waiting = lock.withLock { () -> [CheckedContinuation<RelayMessage.Reply, Error>] in
            if closedReason == nil { closedReason = reason }
            defer { pending = [:] }
            return pending.values.map(\.done)
        }
        waiting.forEach { $0.resume(throwing: RelayError.closed) }
    }
}
