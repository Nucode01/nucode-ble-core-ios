import Foundation

/// device 실행 중계 메시지(`lab/peripheral-role.md` §중계 메시지, `format` 1). 읽기 규칙은 중계 `lab/peripheral_relay.py` 의 `check_*` 와 같다
public enum RelayMessage {
    public static let format = 1
    static let roles: Set<String> = ["target", "counterpart"]
    static let platforms: Set<String> = ["android", "ios"]
    static let centralSteps: Set<String> = ["scan", "connect", "disconnect", "read", "write", "subscribe", "unsubscribe"]

    /// 대상 → 상대
    public enum FromTarget: Sendable, Equatable {
        /// `gatt` 는 객체 JSON 한 줄
        case prepare(seq: Int, scenario: String, gatt: String)
        /// `step` 은 단계 JSON 한 줄
        case perform(seq: Int, step: String)
        case finish(seq: Int)

        public var seq: Int {
            switch self {
            case .prepare(let seq, _, _), .perform(let seq, _), .finish(let seq): seq
            }
        }
    }

    /// 응답 `re` 의 값
    public enum Request: String, Sendable {
        case prepare, perform, finish
    }

    public enum Reply: Sendable, Equatable {
        /// `ok: true`. `hex` · `found` 는 perform 응답에만
        case ok(hex: String?, found: Bool?)
        /// core 실패 코드(perform 응답에만)
        case code(String)
        /// 준비 실패 · 실행할 수 없는 단계
        case error(String)
    }

    /// 상대 → 대상
    public enum FromCounterpart: Sendable, Equatable {
        case reply(Request, seq: Int, Reply)
        case notify(char: String, hex: String?)
    }

    public struct Hello: Sendable, Equatable {
        public let role: String
        public let platform: String

        public init(role: String, platform: String) {
            self.role = role
            self.platform = platform
        }
    }

    // MARK: 읽기

    public static func parseHello(_ line: String) throws -> Hello {
        let o = try object(line)
        try keys(o, ["hello", "platform", "format"])
        let role = try o.string("hello"), platform = try o.string("platform")
        try need(roles.contains(role), "hello is target or counterpart")
        try need(platforms.contains(platform), "platform is android or ios")
        try need(try o.int("format") == format, "format is \(format)")
        return Hello(role: role, platform: platform)
    }

    public static func parseFromTarget(_ line: String) throws -> FromTarget {
        let o = try object(line)
        try need(o.has("op"), "no op")
        switch try o.string("op") {
        case "prepare":
            try keys(o, ["op", "seq", "scenario", "gatt"])
            let scenario = try o.string("scenario")
            try need(!scenario.isEmpty, "scenario is empty")
            let gatt = try o.object("gatt")
            try need((try? gatt.string("name")) != nil, "gatt has no name")
            return .prepare(seq: try seq(o), scenario: scenario, gatt: try wire(o, "gatt"))
        case "perform":
            try keys(o, ["op", "seq", "step"])
            let step = try o.object("step")
            try need(centralSteps.contains((try? step.string("central")) ?? ""), "step is not a central step")
            return .perform(seq: try seq(o), step: try wire(o, "step"))
        case "finish":
            try keys(o, ["op", "seq"])
            return .finish(seq: try seq(o))
        case let op:
            throw ContractError("unknown op \(op)")
        }
    }

    public static func parseFromCounterpart(_ line: String) throws -> FromCounterpart {
        let o = try object(line)
        if o.has("ev") {
            try keys(o, ["ev", "char"], optional: ["hex"])
            try need(try o.string("ev") == "notify", "unknown ev")
            let char = try o.string("char")
            try need(!char.isEmpty, "char is empty")
            return .notify(char: char, hex: try hex(o))
        }
        try need(o.has("re"), "neither re nor ev")
        guard let request = Request(rawValue: try o.string("re")) else { throw ContractError("unknown re") }
        try keys(o, ["re", "seq", "ok"], optional: ["hex", "found", "code", "error"])
        let seq = try seq(o)
        if try o.bool("ok") {
            try need(!o.has("code") && !o.has("error"), "ok true with code or error")
            if request == .perform {
                try need(!(o.has("hex") && o.has("found")), "both hex and found")
                return .reply(request, seq: seq, .ok(hex: try hex(o), found: try o.optionalBool("found")))
            }
            try need(!o.has("hex") && !o.has("found"), "\(request) reply with hex or found")
            return .reply(request, seq: seq, .ok(hex: nil, found: nil))
        }
        try need(!o.has("hex") && !o.has("found"), "ok false with hex or found")
        try need(o.has("code") != o.has("error"), "ok false needs exactly one of code, error")
        if o.has("code") {
            try need(request == .perform, "code only in perform reply")
            let code = try o.string("code")
            try need(code.range(of: #"^[A-Z][A-Z0-9_]*$"#, options: .regularExpression) != nil, "code is not a failure code")
            return .reply(request, seq: seq, .code(code))
        }
        let error = try o.string("error")
        try need(!error.isEmpty, "error is empty")
        return .reply(request, seq: seq, .error(error))
    }

    // MARK: 쓰기

    public static func hello(role: String, platform: String) -> String {
        line([("hello", .string(role)), ("platform", .string(platform)), ("format", .int(format))])
    }

    /// `gatt` · `step` 은 이미 JSON 한 줄이라 다시 쓰지 않고 그대로 끼운다
    public static func line(_ message: FromTarget) -> String {
        switch message {
        case .prepare(let seq, let scenario, let gatt):
            #"{"op":"prepare","seq":\#(seq),"scenario":\#(quoted(scenario)),"gatt":\#(gatt)}"#
        case .perform(let seq, let step):
            #"{"op":"perform","seq":\#(seq),"step":\#(step)}"#
        case .finish(let seq):
            line([("op", .string("finish")), ("seq", .int(seq))])
        }
    }

    public static func line(_ message: FromCounterpart) -> String {
        switch message {
        case .notify(let char, let hex):
            var fields: [(String, JSONValue)] = [("ev", .string("notify")), ("char", .string(char))]
            if let hex { fields.append(("hex", .string(hex))) }
            return line(fields)
        case .reply(let request, let seq, let reply):
            var fields: [(String, JSONValue)] = [("re", .string(request.rawValue)), ("seq", .int(seq))]
            switch reply {
            case .ok(let hex, let found):
                fields.append(("ok", .bool(true)))
                if let hex { fields.append(("hex", .string(hex))) }
                if let found { fields.append(("found", .bool(found))) }
            case .code(let code):
                fields += [("ok", .bool(false)), ("code", .string(code))]
            case .error(let error):
                fields += [("ok", .bool(false)), ("error", .string(error))]
            }
            return line(fields)
        }
    }

    // MARK: 도우미

    private static func object(_ line: String) throws -> JSONObject {
        let value: JSONValue
        do {
            value = try JSONParser.parse(Data(line.utf8))
        } catch {
            throw ContractError("not JSON")
        }
        return try JSONObject(value, path: "message")
    }

    private static func keys(_ o: JSONObject, _ required: Set<String>, optional: Set<String> = []) throws {
        let missing = required.filter { !o.has($0) }
        try need(missing.isEmpty, "missing keys \(missing.sorted())")
        try o.only(required.union(optional))
    }

    private static func seq(_ o: JSONObject) throws -> Int {
        let seq = try o.int("seq")
        try need(seq >= 1, "seq must be 1 or more")
        return seq
    }

    private static func hex(_ o: JSONObject) throws -> String? {
        guard o.has("hex") else { return nil }
        let hex = try o.string("hex")
        try need(hex.range(of: #"^(?:[0-9A-F]{2})*$"#, options: .regularExpression) != nil, "hex is not uppercase even-length hex")
        return hex
    }

    private static func wire(_ o: JSONObject, _ key: String) throws -> String {
        let inner = try o.object(key)
        return String(decoding: try JSONValue.object(JSONFields(keys: inner.keys, values: inner.fields)).serialized(), as: UTF8.self)
    }

    private static func need(_ condition: Bool, _ why: String) throws {
        if !condition { throw ContractError(why) }
    }

    private static func quoted(_ s: String) -> String {
        String(decoding: (try? JSONValue.string(s).serialized()) ?? Data("\"\"".utf8), as: UTF8.self)
    }

    private static func line(_ fields: [(String, JSONValue)]) -> String {
        let object = JSONFields(keys: fields.map(\.0), values: Dictionary(uniqueKeysWithValues: fields))
        return String(decoding: (try? JSONValue.object(object).serialized()) ?? Data(), as: UTF8.self)
    }
}
