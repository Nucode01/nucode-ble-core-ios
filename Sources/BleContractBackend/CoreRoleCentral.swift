import BleContract
import Foundation
import NucodeBleCore

/// device 실행 상대 agent 의 실행기: peripheral 역할 계약의 `central` 단계를 공개 `BLEClient` 로 실행한다.
/// 실행 내내 클라이언트 하나를 쓴다(한 프로세스, 시나리오마다 연결 · 구독만 정리). 결과의 실패 코드는 core 실패 코드다.
/// 받은 알림은 거르지 않고 모두 `notify <기호>` 로 남긴다(iOS 는 구독 중 read 응답도 알림 스트림에 올 수 있다)
public final class CoreRoleCentral: RoleCentral, @unchecked Sendable {
    /// connect 뒤 Ready 또는 Disconnected(Failed)까지 기다리는 시간. core 최악 38초보다 길고, 중계 connect 응답 상한(45초)보다 짧다
    static let readyTimeout: Duration = .seconds(40)
    /// 끊은 뒤 Disconnected 를 기다리는 시간. 중계 finish 응답 상한(10초)보다 짧다
    static let disconnectTimeout: Duration = .seconds(8)
    static let adapterTimeout: Duration = .seconds(10)

    private let client: any BLEClient
    private let diag: @Sendable (String) -> Void
    private let started = ContinuousClock.now
    private let lock = NSLock()
    private var gatt: RoleGatt?
    private var observer: RoleObserver?
    private var found: PeripheralID?
    /// 진단용: 앞 시나리오에서 찾은 기기(finish 뒤에도 남긴다)
    private var lastFound: PeripheralID?
    private var session: (any BLESession)?
    private var notifyTasks: [Task<Void, Never>] = []

    /// - Parameter diag: 진단 줄(판정에 쓰지 않는다). 기본은 표준 출력 `COUNTERPART|diag|<ms>|…`
    public init(
        client: any BLEClient = BLEClientFactory.make(options: BLEOptions()),
        diag: (@Sendable (String) -> Void)? = nil
    ) {
        self.client = client
        let started = self.started
        self.diag = diag ?? { line in
            let ms = (ContinuousClock.now - started).components
            print("COUNTERPART|diag|\(ms.seconds * 1000 + ms.attoseconds / 1_000_000_000_000_000)|\(line)")
        }
        client.start()
    }

    public func prepare(scenario: String, gatt: RoleGatt, observer: RoleObserver) async throws {
        await finish()
        try await Self.within(Self.adapterTimeout, "adapter Ready") { [client] in
            for await state in client.adapterStates {
                switch state {
                case .ready: return
                case .unknown, .resetting: continue
                default: throw ContractError("Bluetooth unavailable: \(state)")
                }
            }
            throw ContractError("adapter state stream ended")
        }
        lock.withLock {
            self.gatt = gatt
            self.observer = observer
        }
        diag("prepare \(scenario)")
    }

    public func perform(_ step: RoleCentralStep) async throws -> RoleCentralOutcome {
        guard let gatt = lock.withLock({ gatt }) else { throw ContractError("perform before prepare") }
        diag("perform \(step.wire)")
        let outcome = try await run(step, gatt)
        diag("result \(step.action.name) \(outcome)")
        return outcome
    }

    private func run(_ step: RoleCentralStep, _ gatt: RoleGatt) async throws -> RoleCentralOutcome {
        do {
            switch step.action {
            case .scan(let symbol, let timeoutMs):
                return try await scan(gatt, symbol, timeoutMs: timeoutMs)
            case .connect:
                return try await connect()
            case .disconnect:
                await disconnect()
                return .ok
            case .read(let symbol):
                return .read(Array(try await currentSession().read(try Self.ref(gatt, symbol))))
            case .write(let symbol, let value, let withResponse):
                let options = WriteOptions(mode: withResponse ? .withResponse : .withoutResponse)
                _ = try await currentSession().write(try Self.ref(gatt, symbol), value: Data(value), options: options)
                return .ok
            case .subscribe(let symbol):
                let session = try currentSession()
                let ref = try Self.ref(gatt, symbol)
                // 스트림을 먼저 받아야 CCCD 확인 직후 온 알림을 잃지 않는다
                let stream = session.notifications(for: ref)
                let observer = lock.withLock { self.observer }
                let diag = diag
                let task = Task {
                    for await value in stream {
                        diag("notify \(symbol) \(value.map { String(format: "%02X", $0) }.joined())")
                        observer?.notify(symbol, value: Array(value))
                    }
                }
                lock.withLock { notifyTasks.append(task) }
                try await session.subscribe(ref)
                return .ok
            case .unsubscribe(let symbol):
                try await currentSession().unsubscribe(try Self.ref(gatt, symbol))
                return .ok
            }
        } catch let error as BLEError {
            return .failed(code: error.failure.code.value)
        }
    }

    /// 연결을 끊고 알림 수집을 멈춘다. 클라이언트는 닫지 않는다
    public func finish() async {
        await disconnect()
        lock.withLock {
            session = nil
            found = nil
            gatt = nil
            observer = nil
        }
    }

    public func close() {
        client.close()
    }

    // MARK: 단계

    private func scan(_ gatt: RoleGatt, _ symbol: String, timeoutMs: Int) async throws -> RoleCentralOutcome {
        guard let uuid = gatt.service(symbol).flatMap({ BLEUUID(string: $0.uuid) }) else { throw ContractError("no service \(symbol)") }
        let results = client.scanResults
        try await client.startScan(request: ScanRequest(filter: NucodeBleCore.ScanFilter(serviceUUIDs: [uuid])))
        let diag = diag
        let id = try? await Self.within(.milliseconds(timeoutMs), "scan") {
            for await result in results {
                diag("scan found \(result.peripheralID.rawValue) rssi \(result.rssi) previous \(self.lock.withLock { self.lastFound?.rawValue ?? "-" })")
                return result.peripheralID
            }
            throw ContractError("scan result stream ended")
        }
        await client.stopScan()
        lock.withLock {
            found = id
            if let id { lastFound = id }
        }
        return id == nil ? .none : .ok
    }

    private func connect() async throws -> RoleCentralOutcome {
        guard let id = lock.withLock({ found }) else { throw ContractError("no device from scan") }
        let session = try client.session(for: id)
        let states = session.connectionStates
        lock.withLock { self.session = session }
        try await session.connect(options: ConnectOptions())
        let diag = diag
        let failure: String? = try await Self.within(Self.readyTimeout, "connect Ready") {
            var started = false
            for await state in states {
                diag("connection \(state)")
                switch state {
                case .ready: return nil
                case .disconnected(.failed(let failure)) where started: return failure.code.value
                case .disconnected where started: throw ContractError("disconnected before Ready without a failure")
                case .disconnected: continue
                default: started = true
                }
            }
            throw ContractError("connection state stream ended")
        }
        return failure.map { .failed(code: $0) } ?? .ok
    }

    /// 세션은 남긴다: 끊긴 뒤의 read · write 는 core 가 내는 실패 코드로 판정한다
    private func disconnect() async {
        let (session, tasks) = lock.withLock { () -> ((any BLESession)?, [Task<Void, Never>]) in
            defer { notifyTasks = [] }
            return (self.session, notifyTasks)
        }
        tasks.forEach { $0.cancel() }
        guard let session else { return }
        // 다음 시나리오가 앞 링크 위에서 시작하지 않게 Disconnected 를 본 뒤 돌아온다
        let states = session.connectionStates
        await session.disconnect()
        let diag = diag
        let settled = (try? await Self.within(Self.disconnectTimeout, "Disconnected") {
            for await state in states {
                if case .disconnected = state { return true }
                diag("disconnect waiting \(state)")
            }
            return false
        }) ?? false
        diag(settled ? "disconnected" : "disconnect not settled within \(Self.disconnectTimeout)")
    }

    private func currentSession() throws -> any BLESession {
        guard let session = lock.withLock({ session }) else { throw ContractError("not connected") }
        return session
    }

    static func ref(_ gatt: RoleGatt, _ symbol: String) throws -> CharacteristicRef {
        guard let c = gatt.characteristic(symbol),
              let service = gatt.service(c.service).flatMap({ BLEUUID(string: $0.uuid) }),
              let uuid = BLEUUID(string: c.uuid) else { throw ContractError("no characteristic \(symbol)") }
        return CharacteristicRef(service: ServiceRef(uuid: service, instanceIndex: 0), uuid: uuid, instanceIndex: 0)
    }

    static func within<T: Sendable>(_ limit: Duration, _ what: String, _ body: @escaping @Sendable () async throws -> T) async throws -> T {
        try await withThrowingTaskGroup(of: T.self) { group in
            group.addTask { try await body() }
            group.addTask {
                try await Task.sleep(for: limit)
                throw ContractError("\(what) timed out")
            }
            defer { group.cancelAll() }
            return try await group.next()!
        }
    }
}
