import CoreBluetooth
import NucodeBleCore
import XCTest
@testable import NucodeBlePeripheral

/// 속성 보안(결정 A8): 공개 값과 CoreBluetooth 권한 대응
final class AttributeSecurityTests: XCTestCase {
    private let uuid = BLEUUID(string: "c3a70101-5b1e-4f7a-9c2d-37a1b2c3d400")!

    private func permissions(
        _ properties: Set<CharacteristicProperty>,
        read: AttributeSecurity = .open,
        write: AttributeSecurity = .open
    ) -> CBAttributePermissions {
        CoreBluetoothPeripheralManager.permissions(
            LocalCharacteristic(uuid: uuid, properties: properties, readSecurity: read, writeSecurity: write)
        )
    }

    // MARK: 공개 API

    func testDefaultsAreOpenAndOldCallsCompile() {
        let old = LocalCharacteristic(uuid: uuid, properties: [.read], value: Data([1]), valueScope: .perCentral, descriptors: [.userDescription("x")])
        XCTAssertEqual(old.readSecurity, .open)
        XCTAssertEqual(old.writeSecurity, .open)
    }

    func testSecurityTakesPartInEquality() {
        let open = LocalCharacteristic(uuid: uuid, properties: [.read, .writeWithResponse])
        let encryptedRead = LocalCharacteristic(uuid: uuid, properties: [.read, .writeWithResponse], readSecurity: .encrypted)
        let encryptedWrite = LocalCharacteristic(uuid: uuid, properties: [.read, .writeWithResponse], writeSecurity: .encrypted)
        XCTAssertNotEqual(open, encryptedRead)
        XCTAssertNotEqual(open, encryptedWrite)
        XCTAssertNotEqual(encryptedRead, encryptedWrite)
        XCTAssertEqual(Set([open, encryptedRead, encryptedWrite, open]).count, 3)
    }

    /// 등록 경로는 보안 값을 그대로 플랫폼에 넘긴다
    @BLECoreActor
    func testAddServicePassesSecurityToPlatform() async throws {
        let harness = PeripheralHarness()
        harness.peripheral.start()
        let characteristic = LocalCharacteristic(uuid: uuid, properties: [.read, .writeWithResponse], readSecurity: .encrypted, writeSecurity: .encrypted)
        let service = LocalService(uuid: BLEUUID(string: "c3a70100-5b1e-4f7a-9c2d-37a1b2c3d400")!, characteristics: [characteristic])
        try await harness.peripheral.addService(service)
        XCTAssertEqual(harness.manager.added.first?.characteristics.first?.readSecurity, .encrypted)
        XCTAssertEqual(harness.manager.added.first?.characteristics.first?.writeSecurity, .encrypted)
    }

    // MARK: 권한 대응

    func testOpenMapsToPlainPermissions() {
        XCTAssertEqual(permissions([.read]), [.readable])
        XCTAssertEqual(permissions([.writeWithResponse]), [.writeable])
        XCTAssertEqual(permissions([.writeWithoutResponse]), [.writeable])
        XCTAssertEqual(permissions([.read, .writeWithResponse, .notify]), [.readable, .writeable])
        XCTAssertEqual(permissions([.notify]), [])
    }

    func testEncryptedReplacesPlainPermission() {
        XCTAssertEqual(permissions([.read], read: .encrypted), [.readEncryptionRequired])
        XCTAssertEqual(permissions([.writeWithResponse], write: .encrypted), [.writeEncryptionRequired])
        XCTAssertEqual(permissions([.writeWithoutResponse], write: .encrypted), [.writeEncryptionRequired])
        XCTAssertEqual(permissions([.read, .writeWithResponse], read: .encrypted, write: .encrypted),
                       [.readEncryptionRequired, .writeEncryptionRequired])
        XCTAssertEqual(permissions([.read, .writeWithResponse], read: .encrypted), [.readEncryptionRequired, .writeable])
        XCTAssertEqual(permissions([.read, .writeWithResponse], write: .encrypted), [.readable, .writeEncryptionRequired])
    }

    func testSecurityWithoutTheMatchingPropertyIsIgnored() {
        XCTAssertEqual(permissions([.read], write: .encrypted), [.readable])
        XCTAssertEqual(permissions([.writeWithResponse], read: .encrypted), [.writeable])
        XCTAssertEqual(permissions([.notify], read: .encrypted, write: .encrypted), [])
    }
}
