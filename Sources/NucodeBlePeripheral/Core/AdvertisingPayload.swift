import Foundation
import NucodeBleCore

/// iOS 포그라운드 광고의 크기 한도(Apple `startAdvertising` 문서, 기기 확인 11).
/// 첫 광고는 flags 를 뺀 28바이트, 넘치면 scan response 10바이트를 이름에만 쓴다. 필드마다 헤더 2바이트.
///
/// 이름이 첫 광고의 남은 칸에 들어가는 것은 기기로 확인했다(UUID 없이 26바이트, 16비트 UUID 와 22바이트, iOS 18.7).
/// 32비트 UUID 의 실제 길이는 확인하지 않아 128비트(16바이트)로 세어 넘치는 쪽으로 막는다(잠정).
package enum AdvertisingPayload {
    package static let mainBytes = 28
    package static let scanResponseBytes = 10
    private static let fieldHeader = 2

    /// 넘으면 실패, 들어가면 nil
    package static func validate(_ request: AdvertiseRequest) -> BLEFailure? {
        let uuids = uuidBytes(request.serviceUUIDs)
        if uuids > mainBytes {
            return tooLarge("service UUID \(uuids)바이트 > \(mainBytes)")
        }
        guard let name = request.localName else { return nil }
        let nameBytes = fieldHeader + name.utf8.count
        let room = max(mainBytes - uuids, scanResponseBytes)
        if nameBytes > room {
            return tooLarge("이름 \(nameBytes)바이트 > \(room)(service UUID \(uuids)바이트)")
        }
        return nil
    }

    /// 너비마다 필드 하나(헤더 2바이트 + UUID 목록)
    package static func uuidBytes(_ uuids: [BLEUUID]) -> Int {
        var short = 0
        var long = 0
        for uuid in Set(uuids) {
            if uuid.sixteenBitString != nil { short += 1 } else { long += 1 }
        }
        return (short > 0 ? fieldHeader + 2 * short : 0) + (long > 0 ? fieldHeader + 16 * long : 0)
    }

    private static func tooLarge(_ message: String) -> BLEFailure {
        BLEFailure(code: .advertisingDataTooLarge, message: "광고 데이터가 한도를 넘는다: \(message)")
    }
}
