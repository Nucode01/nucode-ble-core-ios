import Foundation
import Network

/// macOS `swift test` 용 중계: 127.0.0.1 의 아무 포트에서 대상 · 상대 접속을 받아 줄을 잇는다.
/// `lab/peripheral_relay.py` 처럼 `hello` 를 받고, 나머지 줄은 같은 읽기 규칙으로 검사해 넘긴다. 규칙에 어긋나거나 한쪽이 끊기면 둘 다 닫는다.
/// 반대편이 아직 없으면 줄을 쌓아 두었다가 접속하면 넘긴다
public final class LoopbackRelay: @unchecked Sendable {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "loopback-relay")
    // queue 에서만 바꾼다
    private var connections: [String: NWConnection] = [:]
    private var accepted: [NWConnection] = []
    private var held: [String: [String]] = [:]
    private var buffers: [ObjectIdentifier: Data] = [:]
    private var stopped = false
    private var log: [String] = []

    public init() throws {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters)
    }

    /// 듣기 시작하고 포트를 돌려준다
    public func start() async throws -> UInt16 {
        try await withCheckedThrowingContinuation { (done: CheckedContinuation<UInt16, Error>) in
            let once = OnceResume(done)
            listener.stateUpdateHandler = { [listener] state in
                switch state {
                case .ready: once.resume(.success(listener.port?.rawValue ?? 0))
                case .failed(let error): once.resume(.failure(error))
                default: break
                }
            }
            listener.newConnectionHandler = { [weak self] connection in self?.accept(connection) }
            listener.start(queue: queue)
        }
    }

    /// 지나간 줄(`<역할> <줄>`)과 닫은 이유(`stop <이유>`)
    public var lines: [String] { queue.sync { log } }

    public func stop() {
        queue.async { self.stopAll("stopped") }
    }

    /// 시험용: 한쪽 접속을 끊는다(중계 끊김 재현)
    public func drop(_ role: String) {
        queue.async { self.stopAll("drop \(role)") }
    }

    private func accept(_ connection: NWConnection) {
        guard !stopped else { return connection.cancel() }
        accepted.append(connection)
        connection.start(queue: queue)
        receive(connection, role: nil)
    }

    private func receive(_ connection: NWConnection, role: String?) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isComplete, error in
            guard let self, !self.stopped else { return }
            let key = ObjectIdentifier(connection)
            var buffer = self.buffers[key, default: Data()]
            if let data { buffer.append(data) }
            var role = role
            while let newline = buffer.firstIndex(of: 0x0A) {
                let line = String(decoding: buffer[buffer.startIndex..<newline], as: UTF8.self)
                buffer.removeSubrange(buffer.startIndex...newline)
                role = self.handle(line, from: connection, role: role)
                if self.stopped { return }
            }
            self.buffers[key] = buffer
            if isComplete || error != nil {
                self.stopAll("\(role ?? "unknown") closed")
            } else {
                self.receive(connection, role: role)
            }
        }
    }

    /// 접속의 역할을 돌려준다
    private func handle(_ line: String, from connection: NWConnection, role: String?) -> String? {
        guard let role else {
            guard let hello = try? RelayMessage.parseHello(line), connections[hello.role] == nil else {
                stopAll("bad hello: \(line)")
                return nil
            }
            log.append("hello \(line)")
            connections[hello.role] = connection
            for waiting in held.removeValue(forKey: hello.role) ?? [] { send(waiting, to: connection) }
            return hello.role
        }
        let valid = role == "target"
            ? (try? RelayMessage.parseFromTarget(line)) != nil
            : (try? RelayMessage.parseFromCounterpart(line)) != nil
        guard valid else {
            stopAll("bad \(role) line: \(line)")
            return role
        }
        log.append("\(role) \(line)")
        let other = role == "target" ? "counterpart" : "target"
        if let peer = connections[other] {
            send(line, to: peer)
        } else {
            held[other, default: []].append(line)
        }
        return role
    }

    private func send(_ line: String, to connection: NWConnection) {
        connection.send(content: Data((line + "\n").utf8), completion: .idempotent)
    }

    private func stopAll(_ why: String) {
        guard !stopped else { return }
        stopped = true
        log.append("stop \(why)")
        accepted.forEach { $0.cancel() }
        listener.cancel()
    }
}
