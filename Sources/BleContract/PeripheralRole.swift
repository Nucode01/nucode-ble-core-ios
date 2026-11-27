import Foundation

// 폰이 peripheral 일 때의 계약(`contract/peripheral-role/README.md`, 형식 1).
// 상위 `scenarios/` 와 따로 읽는다. 읽기 규칙의 root 쪽 기준 구현은 `tools/check_peripheral_role.py` 이고,
// 두 구현이 `format-tests/load-cases.json` 의 같은 사례를 통과해야 한다.

/// peripheral 역할 기록 레인. 선언 순서가 `CONTRACT|…` 출력 순서다
public enum RoleLane: String, Sendable, CaseIterable {
    case result, advertising, events, services, centrals, central

    /// 시작 값을 한 번 넣고 바뀔 때만 남기는 값 레인. 연속으로 같은 값은 합친다
    public var isValueLane: Bool {
        switch self {
        case .advertising, .services, .centrals: true
        default: false
        }
    }

    var awaitableByIs: Bool { self != .result }
    var awaitableByCount: Bool { self == .events || self == .central }
}

/// 서비스 정의 파일(`gatt/<이름>.json`)
public struct RoleGatt: Sendable, Equatable {
    public struct Service: Sendable, Equatable {
        public let symbol: String
        /// 소문자 128비트 UUID 문자열
        public let uuid: String
        public let advertiseOnly: Bool
    }

    public struct Characteristic: Sendable, Equatable {
        public let symbol: String
        public let service: String
        public let uuid: String
        /// `read` · `write` · `writeWithoutResponse` · `notify` · `indicate`
        public let properties: [String]
        public let value: [UInt8]
    }

    public let name: String
    /// 파일에 적힌 순서
    public let services: [Service]
    public let characteristics: [Characteristic]
    /// 파일 내용을 JSON 한 줄로 다시 쓴 것. 중계 `prepare` 에 그대로 싣는다
    public let wire: String

    public func service(_ symbol: String) -> Service? { services.first { $0.symbol == symbol } }
    public func characteristic(_ symbol: String) -> Characteristic? { characteristics.first { $0.symbol == symbol } }

    static let properties: Set<String> = ["read", "write", "writeWithoutResponse", "notify", "indicate"]
    static let maxValueBytes = 512

    static func parse(_ data: Data, expectedName: String) throws -> RoleGatt {
        let source = "gatt/\(expectedName).json"
        let value = try JSONValue.parse(data, source: source)
        let root = try JSONObject(value, path: source)
        try root.only(["format", "name", "summary", "services", "characteristics"])
        guard try root.int("format") == 1 else { throw ContractError("\(source): format is not 1") }
        guard try root.string("name") == expectedName else { throw ContractError("\(source): name differs from file name") }

        let servicesObject = try root.object("services")
        guard !servicesObject.keys.isEmpty else { throw ContractError("\(source): services is empty") }
        var services: [Service] = []
        for symbol in servicesObject.keys {
            let path = "\(source).services.\(symbol)"
            guard RoleSyntax.isSymbol(symbol) else { throw ContractError("\(path): bad service symbol") }
            let o = try JSONObject(servicesObject.fields[symbol]!, path: path)
            try o.only(["uuid", "advertiseOnly"])
            let uuid = try o.string("uuid")
            guard RoleSyntax.isUUID(uuid) else { throw ContractError("\(path): uuid is not a lowercase 128-bit UUID") }
            guard !services.contains(where: { $0.uuid == uuid }) else { throw ContractError("\(path): duplicate uuid") }
            let advertiseOnly = try o.optionalBool("advertiseOnly")
            guard advertiseOnly != false else { throw ContractError("\(path): advertiseOnly is true only") }
            services.append(Service(symbol: symbol, uuid: uuid, advertiseOnly: advertiseOnly == true))
        }

        var characteristics: [Characteristic] = []
        if root.has("characteristics") {
            let charsObject = try root.object("characteristics")
            for symbol in charsObject.keys {
                let path = "\(source).characteristics.\(symbol)"
                guard let prefix = RoleSyntax.characteristicPrefix(symbol) else { throw ContractError("\(path): bad characteristic symbol") }
                let o = try JSONObject(charsObject.fields[symbol]!, path: path)
                try o.only(["service", "uuid", "properties", "value"])
                let serviceSymbol = try o.string("service")
                guard let service = services.first(where: { $0.symbol == serviceSymbol }) else {
                    throw ContractError("\(path): no service \(serviceSymbol)")
                }
                guard !service.advertiseOnly else { throw ContractError("\(path): advertiseOnly service cannot have characteristics") }
                guard prefix == serviceSymbol else { throw ContractError("\(path): symbol prefix differs from service") }
                let uuid = try o.string("uuid")
                guard RoleSyntax.isUUID(uuid) else { throw ContractError("\(path): uuid is not a lowercase 128-bit UUID") }
                guard !characteristics.contains(where: { $0.service == serviceSymbol && $0.uuid == uuid }) else {
                    throw ContractError("\(path): duplicate uuid in service")
                }
                let properties = try o.stringArray("properties")
                guard !properties.isEmpty else { throw ContractError("\(path): properties is empty") }
                guard properties.allSatisfy(Self.properties.contains) else { throw ContractError("\(path): unknown properties") }
                guard Set(properties).count == properties.count else { throw ContractError("\(path): duplicate properties") }
                var value: [UInt8] = []
                if o.has("value") {
                    value = try RoleSyntax.upperHex(try o.string("value"), path: "\(path).value")
                    guard value.count <= maxValueBytes else { throw ContractError("\(path): value exceeds 512 bytes") }
                }
                characteristics.append(Characteristic(symbol: symbol, service: serviceSymbol, uuid: uuid, properties: properties, value: value))
            }
        }
        let wire = String(decoding: try value.serialized(), as: UTF8.self)
        return RoleGatt(name: expectedName, services: services, characteristics: characteristics, wire: wire)
    }

    /// 중계 `prepare` 에 실려 온 gatt 객체. 이름은 객체의 `name` 이다
    public static func parse(wire: String) throws -> RoleGatt {
        let data = Data(wire.utf8)
        let root = try JSONObject(try JSONValue.parse(data, source: "prepare.gatt"), path: "prepare.gatt")
        return try parse(data, expectedName: try root.string("name"))
    }
}

/// 폰 호출(`call`)
public enum RoleCall: Sendable, Equatable {
    case startAdvertising(services: [String])
    case stopAdvertising
    case addService(String)
    case removeService(String)
    case removeAllServices
    case setValue(char: String, value: [UInt8])
    case notify(char: String, value: [UInt8])
    case close

    public var name: String {
        switch self {
        case .startAdvertising: "startAdvertising"
        case .stopAdvertising: "stopAdvertising"
        case .addService: "addService"
        case .removeService: "removeService"
        case .removeAllServices: "removeAllServices"
        case .setValue: "setValue"
        case .notify: "notify"
        case .close: "close"
        }
    }

    /// 결과 줄에 붙는 기호(`service` 또는 `char`)
    var symbol: String? {
        switch self {
        case .addService(let s), .removeService(let s): s
        case .setValue(let c, _), .notify(let c, _): c
        default: nil
        }
    }
}

/// 상대 central 단계 하나: 해석한 동작과 시나리오 파일의 단계 JSON(한 줄). 원격 central 은 `wire` 를 중계 `perform` 에 그대로 싣는다
public struct RoleCentralStep: Sendable, Equatable {
    public let action: RoleCentralAction
    public let wire: String

    public init(action: RoleCentralAction, wire: String) {
        self.action = action
        self.wire = wire
    }

    /// 중계 `perform` 의 `step` 을 시나리오 단계와 같은 규칙으로 읽는다(상대 agent 용)
    public static func parse(wire: String, gatt: RoleGatt) throws -> RoleCentralStep {
        let value = try JSONValue.parse(Data(wire.utf8), source: "perform.step")
        guard case .central(let action) = try RoleScenario.parseStep(JSONObject(value, path: "perform.step"), gatt: gatt) else {
            throw ContractError("perform.step: not a central step")
        }
        return RoleCentralStep(action: action, wire: wire)
    }
}

/// 상대 central 동작(`central`)
public enum RoleCentralAction: Sendable, Equatable {
    case scan(service: String, timeoutMs: Int)
    case connect
    case disconnect
    case read(char: String)
    case write(char: String, value: [UInt8], withResponse: Bool)
    case subscribe(char: String)
    case unsubscribe(char: String)

    public var name: String {
        switch self {
        case .scan: "scan"
        case .connect: "connect"
        case .disconnect: "disconnect"
        case .read: "read"
        case .write: "write"
        case .subscribe: "subscribe"
        case .unsubscribe: "unsubscribe"
        }
    }

    /// 결과 줄에 붙는 characteristic 기호
    var symbol: String? {
        switch self {
        case .read(let c), .write(let c, _, _), .subscribe(let c), .unsubscribe(let c): c
        default: nil
        }
    }
}

public enum RoleAwaitCondition: Sendable, Equatable {
    /// 그 레인의 마지막 기록이 패턴과 맞는다
    case `is`(String)
    /// 시나리오 시작 뒤 그 레인의 기록이 n개 이상
    case count(Int)
}

public enum RoleStep: Sendable, Equatable {
    case call(RoleCall)
    case central(RoleCentralAction)
    case await(lane: RoleLane, condition: RoleAwaitCondition, timeoutMs: Int)
}

/// peripheral 역할 시나리오 하나
public struct RoleScenario: Sendable, Equatable {
    public enum Status: String, Sendable { case draft, frozen }

    public let id: String
    public let summary: String
    public let status: Status
    /// `sim` · `device`
    public let runsOn: [String]
    /// `android` · `ios`
    public let platforms: [String]
    public let gatt: RoleGatt
    public let steps: [RoleStep]
    /// `steps` 와 같은 순서의 단계 JSON(한 줄)
    public let wireSteps: [String]
    public let expect: [RoleLane: [String]]
    public let diffIgnore: [String]

    static let defaultScanTimeoutMs = 10_000
    static let defaultAwaitTimeoutMs = 15_000

    private static let calls: [String: Set<String>] = [
        "startAdvertising": ["services"],
        "stopAdvertising": [],
        "addService": ["service"],
        "removeService": ["service"],
        "removeAllServices": [],
        "setValue": ["char", "hex", "pattern"],
        "notify": ["char", "hex", "pattern"],
        "close": [],
    ]
    private static let centrals: [String: Set<String>] = [
        "scan": ["service", "timeoutMs"],
        "connect": [],
        "disconnect": [],
        "read": ["char"],
        "write": ["char", "hex", "pattern", "mode"],
        "subscribe": ["char"],
        "unsubscribe": ["char"],
    ]

    static func parse(
        _ data: Data,
        expectedId: String,
        knownCodes: Set<String>,
        gatt loadGatt: (String) throws -> RoleGatt
    ) throws -> RoleScenario {
        let source = "scenarios/\(expectedId).json"
        let root = try JSONObject(try JSONValue.parse(data, source: source), path: source)
        try root.only(["format", "id", "summary", "status", "runsOn", "platforms", "gatt", "steps", "expect", "diffIgnore"])
        guard try root.int("format") == 1 else { throw ContractError("\(source): format is not 1") }
        guard try root.string("id") == expectedId else { throw ContractError("\(source): id differs from file name") }
        let summary = try root.string("summary")
        guard let status = Status(rawValue: try root.string("status")) else { throw ContractError("\(source): bad status") }
        let runsOn = try root.stringArray("runsOn")
        guard RoleSyntax.isNonEmptyUniqueSubset(runsOn, of: ["sim", "device"]) else { throw ContractError("\(source): bad runsOn") }
        let platforms = try root.optionalStringArray("platforms") ?? ["android", "ios"]
        guard RoleSyntax.isNonEmptyUniqueSubset(platforms, of: ["android", "ios"]) else { throw ContractError("\(source): bad platforms") }
        let gatt = try loadGatt(try root.string("gatt"))

        let rawSteps = try root.array("steps")
        guard !rawSteps.isEmpty else { throw ContractError("\(source): steps is empty") }
        var steps: [RoleStep] = []
        var wireSteps: [String] = []
        var scanned = false
        for (i, raw) in rawSteps.enumerated() {
            let step = try parseStep(JSONObject(raw, path: "\(source).steps[\(i)]"), gatt: gatt)
            if case .central(.scan) = step { scanned = true }
            if case .central(.connect) = step, !scanned {
                throw ContractError("\(source).steps[\(i)]: connect without an earlier central scan")
            }
            steps.append(step)
            wireSteps.append(String(decoding: try raw.serialized(), as: UTF8.self))
        }

        let expectObject = try root.object("expect")
        var expect: [RoleLane: [String]] = [:]
        for key in expectObject.keys {
            guard let lane = RoleLane(rawValue: key) else { throw ContractError("\(source).expect: unknown lane \(key)") }
            let lines = try expectObject.stringArray(key)
            for line in lines {
                for code in RoleSyntax.failureCodes(in: line) where !knownCodes.contains(code) {
                    throw ContractError("\(source).expect.\(key): unknown failure code \(code)")
                }
            }
            expect[lane] = lines
        }
        if expect[.centrals] != nil, platforms.count != 1 {
            throw ContractError("\(source): expect.centrals is only for single-platform scenarios")
        }

        let diffIgnore = try root.optionalStringArray("diffIgnore") ?? []
        for item in diffIgnore {
            let parts = item.split(separator: "|", maxSplits: 1, omittingEmptySubsequences: false)
            guard parts.count == 2, RoleLane(rawValue: String(parts[0])) != nil else {
                throw ContractError("\(source).diffIgnore: \(item) is not '<lane>|<pattern>'")
            }
        }

        return RoleScenario(
            id: expectedId, summary: summary, status: status, runsOn: runsOn, platforms: platforms,
            gatt: gatt, steps: steps, wireSteps: wireSteps, expect: expect, diffIgnore: diffIgnore
        )
    }

    static func parseStep(_ o: JSONObject, gatt: RoleGatt) throws -> RoleStep {
        let kinds = ["call", "central", "await"].filter(o.has)
        guard kinds.count == 1 else { throw ContractError("\(o.path): give exactly one of call, central, await") }
        let kind = kinds[0]
        let name = try o.string(kind)
        if kind == "await" { return try parseAwait(o, laneName: name) }

        let table = kind == "call" ? calls : centrals
        guard let allowed = table[name] else { throw ContractError("\(o.path): unknown \(kind) \(name)") }
        try o.only(allowed.union([kind]))

        func serviceSymbol(forRegistration: Bool) throws -> String {
            let symbol = try o.string("service")
            guard let service = gatt.service(symbol) else { throw ContractError("\(o.path): no service \(symbol)") }
            if forRegistration, service.advertiseOnly {
                throw ContractError("\(o.path): advertiseOnly service \(symbol) cannot be used with \(name)")
            }
            return symbol
        }
        func charSymbol() throws -> String {
            let symbol = try o.string("char")
            guard gatt.characteristic(symbol) != nil else { throw ContractError("\(o.path): no characteristic \(symbol)") }
            return symbol
        }
        func timeout(default value: Int) throws -> Int {
            guard o.has("timeoutMs") else { return value }
            let ms = try o.int("timeoutMs")
            guard ms >= 1 else { throw ContractError("\(o.path): timeoutMs must be 1 or more") }
            return ms
        }

        if kind == "call" {
            switch name {
            case "startAdvertising":
                let symbols = try o.optionalStringArray("services") ?? []
                guard Set(symbols).count == symbols.count else { throw ContractError("\(o.path): duplicate services") }
                for symbol in symbols where gatt.service(symbol) == nil { throw ContractError("\(o.path): no service \(symbol)") }
                return .call(.startAdvertising(services: symbols))
            case "stopAdvertising": return .call(.stopAdvertising)
            case "addService": return .call(.addService(try serviceSymbol(forRegistration: true)))
            case "removeService": return .call(.removeService(try serviceSymbol(forRegistration: true)))
            case "removeAllServices": return .call(.removeAllServices)
            case "setValue": return .call(.setValue(char: try charSymbol(), value: try payload(o)))
            case "notify": return .call(.notify(char: try charSymbol(), value: try payload(o)))
            default: return .call(.close)
            }
        }
        switch name {
        case "scan":
            return .central(.scan(service: try serviceSymbol(forRegistration: false), timeoutMs: try timeout(default: defaultScanTimeoutMs)))
        case "connect": return .central(.connect)
        case "disconnect": return .central(.disconnect)
        case "read": return .central(.read(char: try charSymbol()))
        case "write":
            let char = try charSymbol()
            let value = try payload(o)
            let mode = try o.optionalString("mode") ?? "withResponse"
            guard mode == "withResponse" || mode == "withoutResponse" else { throw ContractError("\(o.path): bad mode \(mode)") }
            return .central(.write(char: char, value: value, withResponse: mode == "withResponse"))
        case "subscribe": return .central(.subscribe(char: try charSymbol()))
        default: return .central(.unsubscribe(char: try charSymbol()))
        }
    }

    private static func parseAwait(_ o: JSONObject, laneName: String) throws -> RoleStep {
        try o.only(["await", "is", "count", "timeoutMs"])
        guard o.has("is") != o.has("count") else { throw ContractError("\(o.path): give exactly one of is, count") }
        guard let lane = RoleLane(rawValue: laneName) else { throw ContractError("\(o.path): unknown lane \(laneName)") }
        let condition: RoleAwaitCondition
        if o.has("is") {
            guard lane.awaitableByIs else { throw ContractError("\(o.path): lane \(laneName) cannot be awaited with is") }
            condition = .is(try o.string("is"))
        } else {
            guard lane.awaitableByCount else { throw ContractError("\(o.path): lane \(laneName) cannot be awaited with count") }
            let n = try o.int("count")
            guard n >= 1 else { throw ContractError("\(o.path): count must be 1 or more") }
            condition = .count(n)
        }
        var timeoutMs = defaultAwaitTimeoutMs
        if o.has("timeoutMs") {
            timeoutMs = try o.int("timeoutMs")
            guard timeoutMs >= 1 else { throw ContractError("\(o.path): timeoutMs must be 1 or more") }
        }
        return .await(lane: lane, condition: condition, timeoutMs: timeoutMs)
    }

    /// `hex`(대문자, 짝수 길이) 또는 `pattern`(n 바이트, i번째는 i mod 256, n 은 256의 배수 256~65536)
    private static func payload(_ o: JSONObject) throws -> [UInt8] {
        guard o.has("hex") != o.has("pattern") else { throw ContractError("\(o.path): give exactly one of hex, pattern") }
        if o.has("hex") { return try RoleSyntax.upperHex(try o.string("hex"), path: "\(o.path).hex") }
        let n = try o.int("pattern")
        guard (256...65536).contains(n), n % 256 == 0 else { throw ContractError("\(o.path): pattern must be a multiple of 256 in 256...65536") }
        return (0..<n).map { UInt8($0 % 256) }
    }
}

/// `format-tests/load-cases.json` 의 사례 하나. 시나리오 사례는 이 폴더의 gatt 로 읽고 id 를 "x" 로,
/// gatt 사례는 이름을 "g" 로 준다. 실제 파일과 같은 읽기 경로를 탄다
public struct RoleLoadCase: Sendable, CustomStringConvertible {
    public enum Kind: String, Sendable { case scenario, gatt }

    public let kind: Kind
    public let note: String
    public let valid: Bool
    let body: Data

    public var description: String { "\(kind.rawValue): \(note)" }

    /// 받아들였으면 nil, 거부했으면 그 오류
    public func attempt(knownCodes: Set<String>, gatt: (String) throws -> RoleGatt) -> ContractError? {
        do {
            switch kind {
            case .scenario: _ = try RoleScenario.parse(body, expectedId: "x", knownCodes: knownCodes, gatt: gatt)
            case .gatt: _ = try RoleGatt.parse(body, expectedName: "g")
            }
            return nil
        } catch let error as ContractError {
            return error
        } catch {
            return ContractError("\(error)")
        }
    }

    static func parseAll(_ data: Data) throws -> [RoleLoadCase] {
        let source = "peripheral-role/format-tests/load-cases.json"
        let root = try JSONObject(try JSONValue.parse(data, source: source), path: source)
        try root.only(["format", "summary", "scenarioCases", "gattCases"])
        guard try root.int("format") == 1 else { throw ContractError("\(source): unsupported format") }
        var cases: [RoleLoadCase] = []
        for (key, kind) in [("scenarioCases", Kind.scenario), ("gattCases", Kind.gatt)] where root.has(key) {
            for (i, raw) in try root.array(key).enumerated() {
                let o = try JSONObject(raw, path: "\(source).\(key)[\(i)]")
                try o.only(["note", "valid", kind.rawValue])
                guard let body = o.fields[kind.rawValue] else { throw ContractError("\(o.path): missing \(kind.rawValue)") }
                cases.append(RoleLoadCase(kind: kind, note: try o.string("note"), valid: try o.bool("valid"), body: try body.serialized()))
            }
        }
        return cases
    }
}

/// `contract/peripheral-role/` 폴더 읽기. 상위 `scenarios/` 로더와 따로 둔다
public extension ContractDirectory {
    var peripheralRoleURL: URL { url.appendingPathComponent("peripheral-role", isDirectory: true) }

    func roleScenarioIds() throws -> [String] {
        try roleJSONNames(in: peripheralRoleURL.appendingPathComponent("scenarios", isDirectory: true))
    }

    func loadRoleGatt(named name: String) throws -> RoleGatt {
        try RoleGatt.parse(roleRead(peripheralRoleURL.appendingPathComponent("gatt/\(name).json")), expectedName: name)
    }

    func loadRoleScenario(id: String) throws -> RoleScenario {
        try RoleScenario.parse(
            roleRead(peripheralRoleURL.appendingPathComponent("scenarios/\(id).json")),
            expectedId: id,
            knownCodes: roleFailureCodes(),
            gatt: loadRoleGatt(named:)
        )
    }

    func loadRoleLoadCases() throws -> [RoleLoadCase] {
        try RoleLoadCase.parseAll(roleRead(peripheralRoleURL.appendingPathComponent("format-tests/load-cases.json")))
    }

    /// `failure-codes.json` 과 `peripheral-failure-codes.json` 의 코드
    func roleFailureCodes() throws -> Set<String> {
        var codes: Set<String> = []
        for name in ["failure-codes.json", "peripheral-failure-codes.json"] {
            let root = try JSONObject(try JSONValue.parse(roleRead(url.appendingPathComponent(name)), source: name), path: name)
            for (i, raw) in try root.array("codes").enumerated() {
                codes.insert(try JSONObject(raw, path: "\(name).codes[\(i)]").string("code"))
            }
        }
        return codes
    }

    private func roleRead(_ file: URL) throws -> Data {
        do {
            return try Data(contentsOf: file)
        } catch {
            throw ContractError("cannot read \(file.path): \(error.localizedDescription)")
        }
    }

    private func roleJSONNames(in dir: URL) throws -> [String] {
        do {
            return try FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)
                .filter { $0.pathExtension == "json" }
                .map { $0.deletingPathExtension().lastPathComponent }
                .sorted()
        } catch {
            throw ContractError("cannot list \(dir.path): \(error.localizedDescription)")
        }
    }
}

/// README 의 기호 · UUID · 16진수 · 실패 코드 모양
enum RoleSyntax {
    static func isSymbol(_ s: String) -> Bool {
        guard let first = s.unicodeScalars.first, ("a"..."z").contains(first) else { return false }
        return s.unicodeScalars.allSatisfy { ("a"..."z").contains($0) || ("0"..."9").contains($0) }
    }

    /// `<서비스 기호>.<이름>` 이면 서비스 기호
    static func characteristicPrefix(_ s: String) -> String? {
        let parts = s.split(separator: ".", omittingEmptySubsequences: false).map(String.init)
        guard parts.count == 2, isSymbol(parts[0]), isSymbol(parts[1]) else { return nil }
        return parts[0]
    }

    static func isUUID(_ s: String) -> Bool {
        let groups = s.split(separator: "-", omittingEmptySubsequences: false)
        guard groups.map(\.count) == [8, 4, 4, 4, 12] else { return false }
        return groups.allSatisfy { $0.unicodeScalars.allSatisfy { ("0"..."9").contains($0) || ("a"..."f").contains($0) } }
    }

    static func upperHex(_ hex: String, path: String) throws -> [UInt8] {
        let ok = hex.utf8.count % 2 == 0
            && hex.unicodeScalars.allSatisfy { ("0"..."9").contains($0) || ("A"..."F").contains($0) }
        guard ok else { throw ContractError("\(path): not uppercase even-length hex") }
        return try parseHex(hex, path: path)
    }

    static func isNonEmptyUniqueSubset(_ values: [String], of allowed: Set<String>) -> Bool {
        !values.isEmpty && Set(values).count == values.count && Set(values).isSubset(of: allowed)
    }

    /// `fail <코드>` · `(Failed:<코드>)` 의 코드
    static func failureCodes(in line: String) -> [String] {
        let regex = try! NSRegularExpression(pattern: #"(?:\bfail |\(Failed:)([A-Z][A-Z0-9_]*)"#)
        let range = NSRange(line.startIndex..., in: line)
        return regex.matches(in: line, range: range).compactMap { Range($0.range(at: 1), in: line).map { String(line[$0]) } }
    }

    static func hex(_ bytes: some Sequence<UInt8>) -> String {
        bytes.map { String(format: "%02X", $0) }.joined()
    }
}
