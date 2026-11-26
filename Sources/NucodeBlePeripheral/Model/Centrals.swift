import Foundation
import NucodeBleCore

/// central 하나. iOS 는 `CBCentral.identifier` 다. 앱을 다시 띄우면 같은 central 이라도 바뀌므로 실행 사이에 이어 쓰지 않는다
public struct CentralID: Hashable, Sendable, CustomStringConvertible {
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }
    public var description: String { rawValue }
}

/// 이 서버에 요청이나 구독을 보낸 central(결정 A6).
/// iOS 에는 접속·끊김 콜백이 없어 첫 요청이나 구독에서 처음 보이고, 끊겨도 남는다.
/// 블루투스 꺼짐, `removeAllServices`, `close` 에서 빠진다
public struct KnownCentral: Hashable, Sendable {
    public let id: CentralID
    /// 구독 중인 characteristic
    public let subscriptions: Set<LocalCharacteristicRef>
    /// 알림 한 번에 보낼 수 있는 최대 바이트(`maximumUpdateValueLength`)
    public let maxNotifyLength: Int

    public init(id: CentralID, subscriptions: Set<LocalCharacteristicRef>, maxNotifyLength: Int) {
        self.id = id
        self.subscriptions = subscriptions
        self.maxNotifyLength = maxNotifyLength
    }
}

/// `notify` 결과. "보냄"은 OS 가 보낼 대기열에 받아들였다는 뜻이다(상대가 받았다는 뜻이 아니다)
public struct NotifyResult: Sendable {
    public let sentTo: [CentralID]
    /// central → 실패(예: 기한 안에 대기열이 비지 않아 `OPERATION_TIMEOUT`)
    public let failed: [CentralID: BLEFailure]

    public init(sentTo: [CentralID], failed: [CentralID: BLEFailure]) {
        self.sentTo = sentTo
        self.failed = failed
    }
}

/// 받은 요청과 서버 사건의 기록. 기록용이고 버퍼가 차면 오래된 것부터 버린다
public enum PeripheralEvent: Sendable {
    /// offset 0 읽기 요청 하나
    case read(central: CentralID, characteristic: LocalCharacteristicRef)
    /// 저장한 쓰기 하나. iOS 요청에는 쓰기 종류가 없어 응답 여부를 싣지 않는다(결정 A7)
    case write(central: CentralID, characteristic: LocalCharacteristicRef, value: Data)
    case subscribed(central: CentralID, characteristic: LocalCharacteristicRef)
    case unsubscribed(central: CentralID, characteristic: LocalCharacteristicRef)
    /// 모듈이 프로토콜상 맞지 않는 요청에 오류로 답했다. `status` 는 `CBATTError.Code` 값
    case errorResponded(central: CentralID, characteristic: LocalCharacteristicRef?, descriptor: BLEUUID?, status: Int)
    /// 블루투스가 다시 켜진 뒤 서비스를 다시 올리지 못했다. 그 서비스는 `services` 에서 빠진다
    case serviceRestoreFailed(serviceUUID: BLEUUID, failure: BLEFailure)
}
