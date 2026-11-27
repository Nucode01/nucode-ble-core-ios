import Foundation
import Network
import XCTest

/// 전제 확인 P1(CANDIDATE-37 device 러너): iPhone 시험 프로세스가 Mac 중계 자리에 TCP 로 접속해 줄을 왕복할 수 있는지 본다.
/// 자기 scheme RelayProbe 로만 돈다. 주소는 BLE_RELAY=<IP>:<포트>(xcodebuild 에는 TEST_RUNNER_ 접두), 회수는 BLE_RELAY_ROUNDS(기본 10).
/// Mac 쪽은 받은 줄을 그대로 돌려준다. 기록 줄 `PROBE|ios|relay|rounds=…|connectMs=…|totalMs=…|maxRttMs=…|states=…`
final class RelayProbe: XCTestCase {
    func testRoundTrip() async throws {
        let env = ProcessInfo.processInfo.environment
        let address = try XCTUnwrap(env["BLE_RELAY"], "BLE_RELAY 없음")
        let rounds = env["BLE_RELAY_ROUNDS"].flatMap(Int.init) ?? 10
        let parts = address.split(separator: ":")
        let port = try XCTUnwrap(parts.count == 2 ? UInt16(parts[1]) : nil, "BLE_RELAY 모양: <IP>:<포트>")

        let clock = ContinuousClock()
        let begin = clock.now
        let client = LineClient(host: String(parts[0]), port: port)
        defer { client.close() }
        // 로컬 네트워크 대화상자가 떠 있으면 접속이 waiting 에 머문다. 60초 안에 사람이 누르면 그대로 이어진다
        try await client.connect(timeoutSeconds: 60)
        let connected = clock.now
        var maxRtt = Duration.zero
        for i in 1...rounds {
            let sent = clock.now
            let line = "{\"probe\":\"relay\",\"seq\":\(i)}"
            try await client.send(line)
            let echoed = try await client.readLine(timeoutSeconds: 10)
            XCTAssertEqual(echoed, line, "seq \(i)")
            maxRtt = max(maxRtt, clock.now - sent)
        }
        let end = clock.now
        print("PROBE|ios|relay|rounds=\(rounds)|connectMs=\(Self.ms(connected - begin))|totalMs=\(Self.ms(end - begin))|maxRttMs=\(Self.ms(maxRtt))|states=\(client.states.joined(separator: ","))")
    }

    static func ms(_ d: Duration) -> Int {
        Int(d.components.seconds * 1000 + d.components.attoseconds / 1_000_000_000_000_000)
    }
}

struct ProbeError: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}

/// 줄 단위 TCP 접속. 모든 상태는 `queue` 에서만 바꾼다
final class LineClient: @unchecked Sendable {
    private let connection: NWConnection
    private let queue = DispatchQueue(label: "relay-probe")
    private var buffer = Data()
    private var stateLog: [String] = []

    init(host: String, port: UInt16) {
        connection = NWConnection(host: NWEndpoint.Host(host), port: NWEndpoint.Port(rawValue: port)!, using: .tcp)
    }

    /// 지나간 접속 상태(대화상자가 떴는지 보려고 남긴다)
    var states: [String] { queue.sync { stateLog } }

    func connect(timeoutSeconds: Double) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let once = Once(continuation)
            connection.stateUpdateHandler = { [weak self] state in
                guard let self else { return }
                self.stateLog.append(Self.name(state))
                switch state {
                case .ready: once.resume(.success(()))
                case .failed(let error): once.resume(.failure(error))
                case .cancelled: once.resume(.failure(ProbeError("cancelled")))
                default: break
                }
            }
            connection.start(queue: queue)
            queue.asyncAfter(deadline: .now() + timeoutSeconds) { [weak self] in
                once.resume(.failure(ProbeError("connect timeout, states \(self?.stateLog ?? [])")))
            }
        }
    }

    func send(_ line: String) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            connection.send(content: Data((line + "\n").utf8), completion: .contentProcessed { error in
                if let error { continuation.resume(throwing: error) } else { continuation.resume() }
            })
        }
    }

    func readLine(timeoutSeconds: Double) async throws -> String {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<String, Error>) in
            let once = Once(continuation)
            queue.async { self.pump(once) }
            queue.asyncAfter(deadline: .now() + timeoutSeconds) { once.resume(.failure(ProbeError("read timeout"))) }
        }
    }

    func close() {
        connection.cancel()
    }

    private func pump(_ once: Once<String>) {
        if let newline = buffer.firstIndex(of: 0x0A) {
            let line = String(decoding: buffer[buffer.startIndex..<newline], as: UTF8.self)
            buffer.removeSubrange(buffer.startIndex...newline)
            once.resume(.success(line))
            return
        }
        connection.receive(minimumIncompleteLength: 1, maximumLength: 4096) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            if let data { self.buffer.append(data) }
            if let error { once.resume(.failure(error)); return }
            if isComplete, self.buffer.firstIndex(of: 0x0A) == nil { once.resume(.failure(ProbeError("closed by peer"))); return }
            self.pump(once)
        }
    }

    private static func name(_ state: NWConnection.State) -> String {
        switch state {
        case .setup: "setup"
        case .preparing: "preparing"
        case .ready: "ready"
        case .waiting(let error): "waiting(\(error))"
        case .failed(let error): "failed(\(error))"
        case .cancelled: "cancelled"
        @unknown default: "unknown"
        }
    }
}

/// 접속 결과와 시간 초과 중 먼저 온 것 하나만 continuation 에 넘긴다
final class Once<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<T, Error>?

    init(_ continuation: CheckedContinuation<T, Error>) { self.continuation = continuation }

    func resume(_ result: Result<T, Error>) {
        let pending = lock.withLock { () -> CheckedContinuation<T, Error>? in
            defer { continuation = nil }
            return continuation
        }
        pending?.resume(with: result)
    }
}
