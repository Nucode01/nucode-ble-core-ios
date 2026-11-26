import NucodeBleCore
import XCTest
@testable import NucodeBlePeripheral

final class AdvertisingPayloadTests: XCTestCase {
    private let long1 = BLEUUID(string: "c3a70000-5b1e-4f7a-9c2d-37a1b2c3d400")!
    private let long2 = BLEUUID(string: "c3a7f001-5b1e-4f7a-9c2d-37a1b2c3d400")!
    private let short1 = BLEUUID(string: "180F")!
    private let short2 = BLEUUID(string: "180A")!
    private let thirtyTwo = BLEUUID(string: "1234ABCD")!

    private func code(_ request: AdvertiseRequest) -> String? {
        AdvertisingPayload.validate(request)?.code.value
    }

    func testUUIDBytesPerWidthField() {
        XCTAssertEqual(AdvertisingPayload.uuidBytes([]), 0)
        XCTAssertEqual(AdvertisingPayload.uuidBytes([short1, short2]), 6)
        XCTAssertEqual(AdvertisingPayload.uuidBytes([long1]), 18)
        XCTAssertEqual(AdvertisingPayload.uuidBytes([long1, short1]), 22)
        XCTAssertEqual(AdvertisingPayload.uuidBytes([long1, long1]), 18, "같은 UUID 는 한 번")
        XCTAssertEqual(AdvertisingPayload.uuidBytes([thirtyTwo]), 18, "32비트는 넘치는 쪽으로 128비트로 센다")
    }

    func testTwo128BitUUIDsAreTooLarge() {
        XCTAssertNil(code(AdvertiseRequest(serviceUUIDs: [long1])))
        XCTAssertEqual(code(AdvertiseRequest(serviceUUIDs: [long1, long2])), "ADVERTISING_DATA_TOO_LARGE")
        XCTAssertNil(code(AdvertiseRequest(serviceUUIDs: Array(repeating: 0, count: 13).enumerated().map { BLEUUID(string: String(format: "%04X", 0x1800 + $0.offset))! })))
        XCTAssertEqual(code(AdvertiseRequest(serviceUUIDs: (0..<14).map { BLEUUID(string: String(format: "%04X", 0x1800 + $0))! })), "ADVERTISING_DATA_TOO_LARGE")
    }

    func testNameUsesScanResponseOrRemainingMainBytes() {
        // UUID 128비트 하나(18바이트) 뒤 남은 10바이트 = scan response 10바이트: 이름 8바이트까지
        XCTAssertNil(code(AdvertiseRequest(serviceUUIDs: [long1], localName: "PPROBE-O")))
        XCTAssertEqual(code(AdvertiseRequest(serviceUUIDs: [long1], localName: "PPROBE-OV")), "ADVERTISING_DATA_TOO_LARGE")
        // UUID 없음: 28바이트에서 헤더 2를 빼고 26바이트
        XCTAssertNil(code(AdvertiseRequest(localName: String(repeating: "N", count: 26))))
        XCTAssertEqual(code(AdvertiseRequest(localName: String(repeating: "N", count: 27))), "ADVERTISING_DATA_TOO_LARGE")
        // 16비트 하나(4바이트): 24바이트 남아 이름 22바이트까지
        XCTAssertNil(code(AdvertiseRequest(serviceUUIDs: [short1], localName: String(repeating: "N", count: 22))))
        XCTAssertEqual(code(AdvertiseRequest(serviceUUIDs: [short1], localName: String(repeating: "N", count: 23))), "ADVERTISING_DATA_TOO_LARGE")
    }

    func testNameLengthIsUTF8Bytes() {
        XCTAssertNil(code(AdvertiseRequest(serviceUUIDs: [long1], localName: "가나")), "6바이트")
        XCTAssertEqual(code(AdvertiseRequest(serviceUUIDs: [long1], localName: "가나다")), "ADVERTISING_DATA_TOO_LARGE", "9바이트")
    }
}
