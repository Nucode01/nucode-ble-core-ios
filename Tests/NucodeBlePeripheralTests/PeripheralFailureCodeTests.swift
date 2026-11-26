import Foundation
import NucodeBleCore
import XCTest
@testable import NucodeBlePeripheral

/// 상수를 contract/peripheral-failure-codes.json 과 맞춘다. 계약 폴더가 없으면 건너뛰지 않고 실패한다.
final class PeripheralFailureCodeTests: XCTestCase {
    private struct Entry {
        let code: String
        let category: String
        let retryability: String
        let platforms: [String]
    }

    /// Tests/NucodeBlePeripheralTests/<파일> 에서 세 단계 위가 패키지 루트
    private static let packageRoot = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

    private func entries() throws -> [Entry] {
        let dir = ProcessInfo.processInfo.environment["BLE_CONTRACT_DIR"].map { URL(fileURLWithPath: $0) }
            ?? Self.packageRoot.deletingLastPathComponent().appendingPathComponent("contract")
        let url = dir.appendingPathComponent("peripheral-failure-codes.json")
        let data = try XCTUnwrap(FileManager.default.contents(atPath: url.path), "계약 파일이 없다: \(url.path)")
        let root = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let codes = try XCTUnwrap(root["codes"] as? [[String: Any]])
        return try codes.map { item in
            Entry(
                code: try XCTUnwrap(item["code"] as? String),
                category: try XCTUnwrap(item["category"] as? String),
                retryability: try XCTUnwrap(item["retryability"] as? String),
                platforms: try XCTUnwrap(item["platforms"] as? [String])
            )
        }
    }

    func testEveryIosCodeIsAConstantWithSameCategoryAndRetryability() throws {
        let entries = try entries()
        XCTAssertEqual(entries.count, 15)
        let byValue = Dictionary(uniqueKeysWithValues: FailureCode.peripheralAll.map { ($0.value, $0) })
        for entry in entries where entry.platforms.contains("ios") {
            let constant = try XCTUnwrap(byValue[entry.code], "iOS 코드 \(entry.code) 의 상수가 없다")
            XCTAssertEqual(constant.category.value, entry.category, entry.code)
            XCTAssertEqual(constant.retryability.rawValue, entry.retryability, entry.code)
        }
    }

    func testNoConstantForAndroidOnlyCodesAndNoClashWithCore() throws {
        let entries = try entries()
        let iosCodes = Set(entries.filter { $0.platforms.contains("ios") }.map(\.code))
        XCTAssertEqual(Set(FailureCode.peripheralAll.map(\.value)), iosCodes)
        XCTAssertEqual(Set(FailureCode.peripheralAll.map(\.value)).count, FailureCode.peripheralAll.count, "중복 상수")
        let core = Set(FailureCode.all.map(\.value))
        XCTAssertTrue(core.isDisjoint(with: Set(entries.map(\.code))), "core 와 같은 코드를 새로 두지 않는다")
    }
}
