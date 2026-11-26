import Foundation
import XCTest

/// add-on 모듈 의존 규칙(peripheral-module.md §4.1)과 이 모듈 안의 층 규칙.
/// core 는 add-on 을 참조하지 않는다. CoreBluetooth 는 Driver 만, Domain(`Core/`)은 Foundation·NucodeBleCore 만 쓴다.
final class PeripheralArchitectureTests: XCTestCase {
    private static let sources = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("Sources")

    /// (모듈 안 상대경로, import 이름들)
    private func imports(in module: String) throws -> [(file: String, modules: Set<String>)] {
        let root = Self.sources.appendingPathComponent(module)
        let files = try XCTUnwrap(FileManager.default.enumerator(atPath: root.path)).compactMap { $0 as? String }
            .filter { $0.hasSuffix(".swift") }
        XCTAssertFalse(files.isEmpty, "\(module) 소스가 없다")
        return try files.map { file in
            let text = try String(contentsOf: root.appendingPathComponent(file), encoding: .utf8)
            let modules = text.split(separator: "\n").compactMap { line -> String? in
                let parts = line.split(separator: " ")
                guard let index = parts.firstIndex(of: "import"), index + 1 < parts.count else { return nil }
                return parts[..<index].allSatisfy { $0.hasPrefix("@") || $0 == "package" || $0 == "public" } ? String(parts[index + 1]) : nil
            }
            return (file, Set(modules))
        }
    }

    func testCoreNeverImportsAddOn() throws {
        for (file, modules) in try imports(in: "NucodeBleCore") {
            XCTAssertFalse(modules.contains("NucodeBlePeripheral"), "addOnRule: NucodeBleCore/\(file) -> NucodeBlePeripheral")
        }
    }

    func testOnlyDriverImportsCoreBluetooth() throws {
        for (file, modules) in try imports(in: "NucodeBlePeripheral") where !file.hasPrefix("Driver/") {
            XCTAssertFalse(modules.contains("CoreBluetooth"), "driverOnly: NucodeBlePeripheral/\(file)")
        }
    }

    func testDomainImportsOnlyFoundationAndCore() throws {
        for (file, modules) in try imports(in: "NucodeBlePeripheral") where file.hasPrefix("Core/") {
            XCTAssertTrue(modules.isSubset(of: ["Foundation", "NucodeBleCore"]), "domainPure: NucodeBlePeripheral/\(file) \(modules)")
        }
    }

    func testEveryFolderIsClassified() throws {
        let known: Set<String> = ["Model", "Client", "Core", "Advertising", "Gatt", "Ports", "Driver", "Factory"]
        for (file, _) in try imports(in: "NucodeBlePeripheral") {
            let folder = String(file.split(separator: "/").first ?? "")
            XCTAssertTrue(known.contains(folder), "unclassified: NucodeBlePeripheral/\(file)")
        }
    }
}
