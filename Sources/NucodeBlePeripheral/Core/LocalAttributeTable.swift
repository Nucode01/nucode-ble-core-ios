import Foundation
import NucodeBleCore

/// 등록한 서비스의 정의 조회와 등록 전 검사(peripheral-api.md §5.1). 순수 값이다.
/// 근거: 중복 UUID·descriptor 검사와 참조 조회를 서버 명령·요청 응답이 같은 규칙으로 쓴다.
package struct LocalAttributeTable {
    private(set) package var services: [LocalService] = []
    private var characteristics: [LocalCharacteristicRef: LocalCharacteristic] = [:]

    package init() {}

    package func characteristic(_ ref: LocalCharacteristicRef) -> LocalCharacteristic? { characteristics[ref] }

    package func contains(serviceUUID: BLEUUID) -> Bool { services.contains { $0.uuid == serviceUUID } }

    package mutating func insert(_ service: LocalService) {
        services.append(service)
        for characteristic in service.characteristics {
            characteristics[LocalCharacteristicRef(serviceUUID: service.uuid, characteristicUUID: characteristic.uuid)] = characteristic
        }
    }

    @discardableResult
    package mutating func remove(serviceUUID: BLEUUID) -> LocalService? {
        guard let index = services.firstIndex(where: { $0.uuid == serviceUUID }) else { return nil }
        let service = services.remove(at: index)
        for characteristic in service.characteristics {
            characteristics[LocalCharacteristicRef(serviceUUID: service.uuid, characteristicUUID: characteristic.uuid)] = nil
        }
        return service
    }

    package mutating func removeAll() {
        services.removeAll()
        characteristics.removeAll()
    }

    /// 등록 전 검사. `taken` 은 등록됐거나 등록을 기다리는 서비스 UUID
    package static func validate(_ service: LocalService, taken: Set<BLEUUID>) -> BLEFailure? {
        if taken.contains(service.uuid) {
            return BLEFailure(code: .duplicateLocalAttribute, message: "같은 UUID 의 서비스가 이미 있다: \(service.uuid)")
        }
        var seen: Set<BLEUUID> = []
        for characteristic in service.characteristics {
            if !seen.insert(characteristic.uuid).inserted {
                return BLEFailure(code: .duplicateLocalAttribute, message: "서비스 안에 같은 UUID 의 characteristic 이 있다: \(characteristic.uuid)")
            }
            for descriptor in characteristic.descriptors
            where descriptor.uuid != LocalDescriptor.userDescriptionUUID && descriptor.uuid != LocalDescriptor.presentationFormatUUID {
                return BLEFailure(code: .unsupportedDescriptor, message: "0x2901 · 0x2904 밖의 descriptor: \(descriptor.uuid)")
            }
        }
        return nil
    }
}
