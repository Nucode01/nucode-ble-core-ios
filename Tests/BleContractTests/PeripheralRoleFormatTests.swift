import BleContract
import Foundation
import Testing

/// `contract/peripheral-role/` 읽기기: `tools/check_peripheral_role.py` 와 같은 사례를 같은 결과로 읽는다
@Suite(.needsContract)
struct PeripheralRoleFormatTests {
    static let cases: [RoleLoadCase] = (try? Contract.dir.loadRoleLoadCases()) ?? []

    @Test func loadCasesExist() throws {
        let cases = try Contract.dir.loadRoleLoadCases()
        #expect(cases.contains { $0.kind == .scenario })
        #expect(cases.contains { $0.kind == .gatt })
    }

    @Test(arguments: cases)
    func loadCase(_ item: RoleLoadCase) throws {
        let codes = try Contract.dir.roleFailureCodes()
        let error = item.attempt(knownCodes: codes) { name in try Contract.dir.loadRoleGatt(named: name) }
        if item.valid {
            #expect(error == nil, "받아들여야 하는데 거부: \(error?.message ?? "")")
        } else {
            #expect(error != nil, "거부해야 하는데 받아들임")
        }
    }

    @Test func everyScenarioAndGattLoads() throws {
        let ids = try Contract.dir.roleScenarioIds()
        #expect(!ids.isEmpty)
        for id in ids {
            let scenario = try Contract.dir.loadRoleScenario(id: id)
            #expect(scenario.id == id)
        }
    }

    @Test func patternPayloadIsIndexModulo256() throws {
        let scenario = try Contract.dir.loadRoleScenario(id: "gatt-notify-too-large")
        let values = scenario.steps.compactMap { step -> [UInt8]? in
            if case .call(.notify(_, let value)) = step { return value }
            return nil
        }
        let value = try #require(values.first)
        #expect(value.count == 768)
        #expect(value[255] == 255 && value[256] == 0 && value[767] == 255)
    }
}
