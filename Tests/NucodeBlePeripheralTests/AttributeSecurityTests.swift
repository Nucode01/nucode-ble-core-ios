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

    private func properties(_ properties: Set<CharacteristicProperty>, subscribe: AttributeSecurity) -> CBCharacteristicProperties {
        CoreBluetoothPeripheralManager.properties(LocalCharacteristic(uuid: uuid, properties: properties, subscribeSecurity: subscribe))
    }

    // MARK: 공개 API

    func testDefaultsAreOpenAndOldCallsCompile() {
        let old = LocalCharacteristic(uuid: uuid, properties: [.read], value: Data([1]), valueScope: .perCentral, descriptors: [.userDescription("x")])
        XCTAssertEqual(old.readSecurity, .open)
        XCTAssertEqual(old.writeSecurity, .open)
        XCTAssertEqual(old.subscribeSecurity, .open)
    }

    func testSecurityTakesPartInEquality() {
        let open = LocalCharacteristic(uuid: uuid, properties: [.read, .writeWithResponse])
        let encryptedRead = LocalCharacteristic(uuid: uuid, properties: [.read, .writeWithResponse], readSecurity: .encrypted)
        let encryptedWrite = LocalCharacteristic(uuid: uuid, properties: [.read, .writeWithResponse], writeSecurity: .encrypted)
        XCTAssertNotEqual(open, encryptedRead)
        XCTAssertNotEqual(open, encryptedWrite)
        let encryptedSubscribe = LocalCharacteristic(uuid: uuid, properties: [.read, .writeWithResponse], subscribeSecurity: .encrypted)
        XCTAssertNotEqual(encryptedRead, encryptedWrite)
        XCTAssertNotEqual(open, encryptedSubscribe)
        XCTAssertEqual(Set([open, encryptedRead, encryptedWrite, encryptedSubscribe, open]).count, 4)
    }

    /// 등록 경로는 보안 값을 그대로 플랫폼에 넘긴다
    @BLECoreActor
    func testAddServicePassesSecurityToPlatform() async throws {
        let harness = PeripheralHarness()
        harness.peripheral.start()
        let characteristic = LocalCharacteristic(uuid: uuid, properties: [.read, .writeWithResponse, .notify],
                                                 readSecurity: .encrypted, writeSecurity: .encrypted, subscribeSecurity: .encrypted)
        let service = LocalService(uuid: BLEUUID(string: "c3a70100-5b1e-4f7a-9c2d-37a1b2c3d400")!, characteristics: [characteristic])
        try await harness.peripheral.addService(service)
        XCTAssertEqual(harness.manager.added.first?.characteristics.first?.readSecurity, .encrypted)
        XCTAssertEqual(harness.manager.added.first?.characteristics.first?.writeSecurity, .encrypted)
        XCTAssertEqual(harness.manager.added.first?.characteristics.first?.subscribeSecurity, .encrypted)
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

    func testOpenSubscribeKeepsPlainProperties() {
        XCTAssertEqual(properties([.read, .notify], subscribe: .open), [.read, .notify])
        XCTAssertEqual(properties([.indicate], subscribe: .open), [.indicate])
    }

    /// 암호화 비트는 `.notify` · `.indicate` 와 함께 둔다
    func testEncryptedSubscribeAddsEncryptionBitsNextToNotifyAndIndicate() {
        XCTAssertEqual(properties([.read, .notify], subscribe: .encrypted), [.read, .notify, .notifyEncryptionRequired])
        XCTAssertEqual(properties([.indicate], subscribe: .encrypted), [.indicate, .indicateEncryptionRequired])
        XCTAssertEqual(properties([.notify, .indicate], subscribe: .encrypted),
                       [.notify, .notifyEncryptionRequired, .indicate, .indicateEncryptionRequired])
    }

    func testEncryptedSubscribeDoesNotChangePermissions() {
        XCTAssertEqual(CoreBluetoothPeripheralManager.permissions(
            LocalCharacteristic(uuid: uuid, properties: [.read, .notify], subscribeSecurity: .encrypted)), [.readable])
    }

    func testSecurityWithoutTheMatchingPropertyIsIgnored() {
        XCTAssertEqual(properties([.read, .writeWithResponse], subscribe: .encrypted), [.read, .write])
        XCTAssertEqual(permissions([.read], write: .encrypted), [.readable])
        XCTAssertEqual(permissions([.writeWithResponse], read: .encrypted), [.writeable])
        XCTAssertEqual(permissions([.notify], read: .encrypted, write: .encrypted), [])
    }
}
