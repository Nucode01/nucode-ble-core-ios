import Foundation
import NucodeBleCore

/// 광고 요청 하나. iOS 광고 키는 이름과 service UUID 둘뿐이다.
///
/// 크기는 시작 전에 모듈이 계산한다. 넘으면 `ADVERTISING_DATA_TOO_LARGE` 로 실패하고 잘라 내지 않는다.
/// iOS 는 넘치는 광고를 오류 없이 줄이기 때문이다(이름은 앞 8바이트만, UUID 는 첫 하나만 남는다).
public struct AdvertiseRequest: Hashable, Sendable {
    /// 광고에 싣는 service UUID. 백그라운드에서는 Apple overflow 영역으로 가서 그 UUID 를 스캔하는 iOS 기기만 본다
    public let serviceUUIDs: [BLEUUID]
    /// iOS 전용. 앱이 정한 이름이고 포그라운드에서만 실린다. nil 이면 이름을 싣지 않는다
    public let localName: String?

    /// 나중에 더하는 필드는 기본값이 있는 인자로 맨 끝에 더한다
    public init(serviceUUIDs: [BLEUUID] = [], localName: String? = nil) {
        self.serviceUUIDs = serviceUUIDs
        self.localName = localName
    }
}

/// 광고 상태. 시작 중 상태는 없다. `startAdvertising` 이 OS 의 시작 알림까지 기다린다.
public enum AdvertisingState: Sendable {
    /// 광고하지 않는다
    case idle
    /// 광고 중
    case advertising(AdvertiseRequest)
    /// 광고가 실패로 끝났다(예: 블루투스가 꺼져 `ADVERTISING_STOPPED_BY_ADAPTER`). 자동으로 다시 시작하지 않는다
    case failed(BLEFailure)
}
