import Foundation

/// device 실행의 상대 agent 줄 루프: 중계로 받은 요청을 `RoleCentral` 실행기에 넘기고 응답 · 알림을 돌려준다.
/// 시나리오를 읽지 않는다. 요청은 받은 순서대로 하나씩 처리한다(대상은 응답을 받고 다음 요청을 보낸다).
/// 응답과 알림은 생긴 순서대로 보낸다: 알림은 실행기가 남기는 즉시, 응답은 실행이 끝난 뒤
public final class RoleCounterpart: @unchecked Sendable {
    private let link: RelayLink
    private let platform: String
    private let central: @Sendable () async -> any RoleCentral

    /// - Parameter central: `prepare` 마다 부른다. 실제 실행기는 같은 것을 돌려주고, sim 시험은 시나리오마다 새것을 돌려준다
    public init(link: RelayLink, platform: String = "ios", central: @escaping @Sendable () async -> any RoleCentral) {
        self.link = link
        self.platform = platform
        self.central = central
    }

    /// 접속해 `hello` 를 보내고 중계가 끊길 때까지 돈다. 끝나면 실행기의 연결을 정리한다
    public func run(connectTimeoutMs: Int = 10_000) async throws {
        try await link.connect(timeoutMs: connectTimeoutMs)
        link.send(RelayMessage.hello(role: "counterpart", platform: platform))
        var current: (central: any RoleCentral, gatt: RoleGatt)?
        for await line in link.lines {
            let message: RelayMessage.FromTarget
            do {
                message = try RelayMessage.parseFromTarget(line)
            } catch {
                link.close()
                break
            }
            switch message {
            case .prepare(let seq, let scenario, let gattWire):
                if let current { await current.central.finish() }
                current = nil
                do {
                    let gatt = try RoleGatt.parse(wire: gattWire)
                    let next = await central()
                    try await next.prepare(scenario: scenario, gatt: gatt, observer: forwarder())
                    current = (next, gatt)
                    reply(.prepare, seq, .ok(hex: nil, found: nil))
                } catch {
                    reply(.prepare, seq, .error("\(error)"))
                }
            case .perform(let seq, let wire):
                guard let current else {
                    reply(.perform, seq, .error("perform before prepare"))
                    continue
                }
                do {
                    let step = try RoleCentralStep.parse(wire: wire, gatt: current.gatt)
                    reply(.perform, seq, Self.reply(for: try await current.central.perform(step), step.action))
                } catch {
                    reply(.perform, seq, .error("\(error)"))
                }
            case .finish(let seq):
                if let current { await current.central.finish() }
                reply(.finish, seq, .ok(hex: nil, found: nil))
            }
        }
        if let current { await current.central.finish() }
    }

    static func reply(for outcome: RoleCentralOutcome, _ action: RoleCentralAction) -> RelayMessage.Reply {
        switch outcome {
        case .ok:
            if case .scan = action { return .ok(hex: nil, found: true) }
            if case .read = action { return .ok(hex: "", found: nil) }
            return .ok(hex: nil, found: nil)
        case .read(let bytes): return .ok(hex: RoleSyntax.hex(bytes), found: nil)
        case .none: return .ok(hex: nil, found: false)
        case .failed(let code): return .code(code)
        }
    }

    private func reply(_ request: RelayMessage.Request, _ seq: Int, _ reply: RelayMessage.Reply) {
        link.send(RelayMessage.line(.reply(request, seq: seq, reply)))
    }

    /// 실행기가 `central` 레인에 남기는 `notify <기호>` 를 알림 메시지로 바로 보낸다
    private func forwarder() -> RoleObserver {
        RoleObserver { [link] entry, lane in
            guard lane == .central, entry.hasPrefix("notify ") else { return }
            link.send(RelayMessage.line(.notify(char: String(entry.dropFirst("notify ".count)), hex: nil)))
        }
    }
}
