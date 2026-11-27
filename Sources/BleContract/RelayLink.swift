import Foundation
import Network

/// 중계와 잇는 TCP 연결 하나. UTF-8 JSON 한 줄이 메시지 하나다.
/// `send` 는 부른 순서대로 나간다(NWConnection 이 보낸 순서를 지킨다). 받은 줄은 `lines` 로 받은 순서대로 나온다.
/// 끊기면(상대가 닫음 · 오류 · `close`) `lines` 가 끝나고 `isClosed` 가 참이 된다
public final class RelayLink: @unchecked Sendable {
    private let connection: NWConnection
    private let queue = DispatchQueue(label: "relay-link")
    private let continuation: AsyncStream<String>.Continuation
    public let lines: AsyncStream<String>
    // queue 에서만 바꾼다
    private var buffer = Data()
    private var closed = false

    public init(host: String, port: UInt16) {
        connection = NWConnection(host: NWEndpoint.Host(host), port: NWEndpoint.Port(rawValue: port) ?? .any, using: .tcp)
        (lines, continuation) = AsyncStream.makeStream(bufferingPolicy: .unbounded)
    }

    /// `<주소>:<포트>`(IPv4 · 호스트 이름)
    public convenience init(address: String) throws {
        guard let colon = address.lastIndex(of: ":"), let port = UInt16(address[address.index(after: colon)...]), port > 0 else {
            throw ContractError("relay address is not <host>:<port>: \(address)")
        }
        self.init(host: String(address[..<colon]), port: port)
    }

    public var isClosed: Bool { queue.sync { closed } }

    /// ready 가 되면 돌아온다. iPhone 은 로컬 네트워크 권한이 없으면 waiting 에 머물러 시간 초과가 된다
    public func connect(timeoutMs: Int = 10_000) async throws {
        try await withCheckedThrowingContinuation { (done: CheckedContinuation<Void, Error>) in
            let once = OnceResume(done)
            connection.stateUpdateHandler = { [weak self] state in
                switch state {
                case .ready:
                    once.resume(.success(()))
                    self?.receive()
                case .waiting(let error):
                    // 권한 · 경로 문제는 waiting 으로 온다. 시간 초과 메시지에 담으려고 남긴다
                    once.note("\(error)")
                case .failed(let error):
                    once.resume(.failure(ContractError("relay connect failed: \(error)")))
                    self?.finish()
                case .cancelled:
                    once.resume(.failure(ContractError("relay closed")))
                    self?.finish()
                default:
                    break
                }
            }
            connection.start(queue: queue)
            queue.asyncAfter(deadline: .now() + .milliseconds(timeoutMs)) {
                once.resume(.failure(ContractError("relay connect timed out (\(once.lastNote ?? "no state"))")))
            }
        }
    }

    public func send(_ line: String) {
        connection.send(content: Data((line + "\n").utf8), completion: .contentProcessed { [weak self] error in
            if error != nil { self?.close() }
        })
    }

    public func close() {
        connection.cancel()
        queue.async { self.finish() }
    }

    private func receive() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            if let data { self.buffer.append(data) }
            while let newline = self.buffer.firstIndex(of: 0x0A) {
                let line = String(decoding: self.buffer[self.buffer.startIndex..<newline], as: UTF8.self)
                self.buffer.removeSubrange(self.buffer.startIndex...newline)
                self.continuation.yield(line)
            }
            if isComplete || error != nil {
                self.connection.cancel()
                self.finish()
            } else {
                self.receive()
            }
        }
    }

    private func finish() {
        guard !closed else { return }
        closed = true
        continuation.finish()
    }
}

/// 결과와 시간 초과 중 먼저 온 것 하나만 넘긴다
final class OnceResume<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<T, Error>?
    private var noted: String?

    init(_ continuation: CheckedContinuation<T, Error>) { self.continuation = continuation }

    func resume(_ result: Result<T, Error>) {
        let pending = lock.withLock { () -> CheckedContinuation<T, Error>? in
            defer { continuation = nil }
            return continuation
        }
        pending?.resume(with: result)
    }

    func note(_ text: String) { lock.withLock { noted = text } }
    var lastNote: String? { lock.withLock { noted } }
}
