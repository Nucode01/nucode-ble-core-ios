import BleContract
import Foundation
import Testing

/// 중계 메시지 읽기 규칙(`relay-cases.json`)과 원격 central 의 요청 · 응답 처리
@Suite(.needsContract)
struct RelayCaseTests {
    struct Case: Sendable, CustomStringConvertible {
        let note: String
        let from: String
        let valid: Bool
        let line: String
        var description: String { "\(from): \(note)" }
    }

    static let cases: [Case] = {
        let url = Contract.dir.peripheralRoleURL.appendingPathComponent("format-tests/relay-cases.json")
        guard let data = try? Data(contentsOf: url),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let items = root["cases"] as? [[String: Any]] else { return [] }
        return items.compactMap { item in
            guard let note = item["note"] as? String, let from = item["from"] as? String, let valid = item["valid"] as? Bool else { return nil }
            let line: String
            if let raw = item["line"] as? String {
                line = raw
            } else if let message = item["message"],
                      let encoded = try? JSONSerialization.data(withJSONObject: message, options: [.fragmentsAllowed]) {
                line = String(decoding: encoded, as: UTF8.self)
            } else {
                return nil
            }
            return Case(note: note, from: from, valid: valid, line: line)
        }
    }()

    @Test func casesExist() {
        #expect(Self.cases.count >= 42)
        #expect(Set(Self.cases.map(\.from)) == ["hello", "target", "counterpart"])
    }

    @Test(arguments: cases)
    func readsLikeRelay(_ item: Case) {
        let accepted: Bool = switch item.from {
        case "hello": (try? RelayMessage.parseHello(item.line)) != nil
        case "target": (try? RelayMessage.parseFromTarget(item.line)) != nil
        default: (try? RelayMessage.parseFromCounterpart(item.line)) != nil
        }
        #expect(accepted == item.valid, "\(item.line)")
    }

    /// 보내는 줄도 읽기 규칙을 통과한다
    @Test func writtenLinesRead() throws {
        let gatt = try Contract.dir.loadRoleGatt(named: "lab")
        let target: [RelayMessage.FromTarget] = [
            .prepare(seq: 1, scenario: "x", gatt: gatt.wire),
            .perform(seq: 2, step: #"{"central":"read","char":"lab.rx"}"#),
            .finish(seq: 3),
        ]
        for message in target { #expect(try RelayMessage.parseFromTarget(RelayMessage.line(message)) == message) }
        let counterpart: [RelayMessage.FromCounterpart] = [
            .reply(.prepare, seq: 1, .ok(hex: nil, found: nil)),
            .reply(.perform, seq: 2, .ok(hex: "", found: nil)),
            .reply(.perform, seq: 2, .ok(hex: nil, found: false)),
            .reply(.perform, seq: 2, .code("GATT_STATUS_FAILED")),
            .reply(.prepare, seq: 1, .error("adapter off")),
            .notify(char: "lab.tx", hex: nil),
        ]
        for message in counterpart { #expect(try RelayMessage.parseFromCounterpart(RelayMessage.line(message)) == message) }
        #expect(try RelayMessage.parseHello(RelayMessage.hello(role: "target", platform: "ios")) == .init(role: "target", platform: "ios"))
    }
}

/// 원격 central ↔ 로컬 중계 ↔ 스크립트 상대. 상대는 받은 요청마다 정해 둔 줄을 보낸다
@Suite(.needsContract, .serialized)
struct RemoteRoleCentralTests {
    final class Script: @unchecked Sendable {
        let link: RelayLink
        let lock = NSLock()
        var received: [RelayMessage.FromTarget] = []
        /// 요청을 받으면 보낼 줄들. nil 이면 답하지 않는다
        let answer: @Sendable (RelayMessage.FromTarget) -> [String]?

        init(port: UInt16, answer: @escaping @Sendable (RelayMessage.FromTarget) -> [String]?) {
            link = RelayLink(host: "127.0.0.1", port: port)
            self.answer = answer
        }

        func start() async throws {
            try await link.connect()
            link.send(RelayMessage.hello(role: "counterpart", platform: "android"))
            let lines = link.lines
            Task {
                for await line in lines {
                    guard let message = try? RelayMessage.parseFromTarget(line) else { continue }
                    lock.withLock { received.append(message) }
                    for out in answer(message) ?? [] { link.send(out) }
                }
            }
        }
    }

    static func ok(_ m: RelayMessage.FromTarget, _ extra: String = "") -> String {
        let re = switch m { case .prepare: "prepare"; case .perform: "perform"; case .finish: "finish" }
        return #"{"re":"\#(re)","seq":\#(m.seq),"ok":true\#(extra)}"#
    }

    static func setUp(
        limits: RemoteRoleCentral.Limits = .init(),
        _ answer: @escaping @Sendable (RelayMessage.FromTarget) -> [String]?
    ) async throws -> (LoopbackRelay, RemoteRoleCentral, Script) {
        let relay = try LoopbackRelay()
        let port = try await relay.start()
        let script = Script(port: port, answer: answer)
        try await script.start()
        let central = RemoteRoleCentral(link: RelayLink(host: "127.0.0.1", port: port), limits: limits)
        try await central.connect()
        return (relay, central, script)
    }

    static func step(_ action: RoleCentralAction, _ wire: String) -> RoleCentralStep {
        RoleCentralStep(action: action, wire: wire)
    }

    @Test func repliesBecomeOutcomesAndNotifyComesFirst() async throws {
        let (relay, central, _) = try await Self.setUp { m in
            guard case .perform(let seq, let step) = m else { return [Self.ok(m)] }
            if step.contains("\"scan\"") { return [Self.ok(m, #","found":false"#)] }
            if step.contains("\"subscribe\"") { return [#"{"ev":"notify","char":"lab.tx","hex":"01"}"#, Self.ok(m)] }
            if step.contains("\"write\"") { return [#"{"re":"perform","seq":\#(seq),"ok":false,"code":"GATT_STATUS_FAILED"}"#] }
            return [Self.ok(m, #","hex":"0A0B""#)]
        }
        defer { relay.stop() }
        let gatt = try Contract.dir.loadRoleGatt(named: "lab")
        let observer = RoleObserver()
        try await central.prepare(scenario: "x", gatt: gatt, observer: observer)
        #expect(try await central.perform(Self.step(.scan(service: "lab", timeoutMs: 100), #"{"central":"scan","service":"lab"}"#)) == .none)
        #expect(try await central.perform(Self.step(.read(char: "lab.tx"), #"{"central":"read","char":"lab.tx"}"#)) == .read([0x0A, 0x0B]))
        #expect(try await central.perform(Self.step(.write(char: "lab.rx", value: [1], withResponse: true), #"{"central":"write","char":"lab.rx","hex":"01"}"#))
            == .failed(code: "GATT_STATUS_FAILED"))
        _ = try await central.perform(Self.step(.subscribe(char: "lab.tx"), #"{"central":"subscribe","char":"lab.tx"}"#))
        // 응답이 오기 전에 알림이 레인에 있어야 엔진의 결과 줄보다 앞선다
        #expect(observer[.central] == ["notify lab.tx"])
        await central.finish()
        let sent = relay.lines.filter { $0.hasPrefix("target ") }
        #expect(sent.first?.contains(#""gatt":{"format":1,"name":"lab""#) == true, "\(sent)")
        #expect(sent.map { (try? RelayMessage.parseFromTarget(String($0.dropFirst(7))))?.seq ?? 0 } == [1, 2, 3, 4, 5, 6])
    }

    @Test func lateReplyIsDroppedAndTimeoutFailsTheStep() async throws {
        var limits = RemoteRoleCentral.Limits()
        limits.reply = 200
        // seq 2 에는 답하지 않고, seq 3 을 받으면 늦은 seq 2 응답을 먼저 보낸다
        let (relay, central, _) = try await Self.setUp(limits: limits) { m in
            switch m.seq {
            case 2: nil
            case 3: [#"{"re":"perform","seq":2,"ok":true,"hex":"FF"}"#, Self.ok(m, #","hex":"01""#)]
            default: [Self.ok(m)]
            }
        }
        defer { relay.stop() }
        try await central.prepare(scenario: "x", gatt: try Contract.dir.loadRoleGatt(named: "lab"), observer: RoleObserver())
        let read = Self.step(.read(char: "lab.tx"), #"{"central":"read","char":"lab.tx"}"#)
        await #expect(throws: RemoteRoleCentral.RelayError(description: "no perform reply within 200ms")) {
            try await central.perform(read)
        }
        #expect(try await central.perform(read) == .read([0x01]))
    }

    @Test func counterpartErrorIsAStepFailure() async throws {
        let (relay, central, _) = try await Self.setUp { m in
            if case .perform = m { return [#"{"re":"perform","seq":\#(m.seq),"ok":false,"error":"no device from scan"}"#] }
            return [Self.ok(m)]
        }
        defer { relay.stop() }
        try await central.prepare(scenario: "x", gatt: try Contract.dir.loadRoleGatt(named: "lab"), observer: RoleObserver())
        await #expect(throws: RemoteRoleCentral.RelayError(description: "counterpart: no device from scan")) {
            try await central.perform(Self.step(.connect, #"{"central":"connect"}"#))
        }
    }

    @Test func closedRelayFailsPendingAndLaterRequests() async throws {
        let (relay, central, _) = try await Self.setUp { m in
            if case .perform = m { return nil }
            return [Self.ok(m)]
        }
        try await central.prepare(scenario: "x", gatt: try Contract.dir.loadRoleGatt(named: "lab"), observer: RoleObserver())
        let pending = Task { try await central.perform(Self.step(.connect, #"{"central":"connect"}"#)) }
        try await Task.sleep(for: .milliseconds(100))
        relay.drop("counterpart")
        await #expect(throws: RemoteRoleCentral.RelayError.closed) { try await pending.value }
        #expect(central.isClosed)
        await #expect(throws: RemoteRoleCentral.RelayError.closed) {
            try await central.perform(Self.step(.disconnect, #"{"central":"disconnect"}"#))
        }
        await central.finish()
    }

    @Test func engineReportsRelayClosed() async throws {
        let (relay, central, _) = try await Self.setUp { m in [Self.ok(m)] }
        relay.drop("counterpart")
        try await Task.sleep(for: .milliseconds(100))
        let scenario = try Contract.dir.loadRoleScenario(id: "adv-found-and-stop")
        let report = await RoleEngine(clock: .scaled(0.01)).run(scenario, target: PeripheralRoleEngineTests.StubTarget(.ok), central: central)
        #expect(report.verdict == .fail(reason: "prepare: relay closed"))
    }
}
