import Foundation
import NucodeBleCore

/// 앱이 등록하는 서비스 하나. 같은 UUID 서비스를 두 번 등록하지 못한다
public struct LocalService: Hashable, Sendable {
    public let uuid: BLEUUID
    public let characteristics: [LocalCharacteristic]

    public init(uuid: BLEUUID, characteristics: [LocalCharacteristic]) {
        self.uuid = uuid
        self.characteristics = characteristics
    }
}

/// 값을 누가 나눠 쓰는가(결정 A2)
public enum ValueScope: Hashable, Sendable {
    /// 모든 central 이 값 하나를 같이 쓴다
    case shared
    /// central 마다 자기 사본. 처음 보인 때 그때의 기본값으로 만들고, central 목록에서 빠질 때 지운다
    case perCentral
}

/// 속성 접근에 필요한 링크 보안(결정 A8). 페어링과 본딩은 OS 가 한다
public enum AttributeSecurity: Hashable, Sendable {
    /// 암호화 없이 접근한다
    case open
    /// 암호화된 링크에서만 접근한다. 페어링하지 않은 central 의 접근에는 OS 가 페어링을 요청하고, 모듈은 그 요청을 받지 않는다
    case encrypted
}

/// 앱이 등록하는 characteristic. OS 에는 값 없이(dynamic) 만들고 값은 모듈이 든다(OS 캐시가 read 요청을 삼키지 않게).
///
/// 권한은 properties 로 정한다: Read 가 있으면 읽기, Write 둘 중 하나가 있으면 쓰기.
/// `readSecurity` · `writeSecurity` · `subscribeSecurity` 는 해당 속성이 있을 때만 쓰인다. descriptor 에는 보안이 없다(`CBMutableDescriptor` 에 권한이 없다).
/// 비교는 `onRead` 가 있는지만 본다(클로저는 같은지 비교할 수 없다).
public struct LocalCharacteristic: Hashable, Sendable {
    /// ATT 속성 값 최대 길이
    public static let maxAttributeBytes = 512

    /// 한 서비스 안에서 같은 UUID 를 두 번 쓰지 못한다
    public let uuid: BLEUUID
    public let properties: Set<CharacteristicProperty>
    /// 처음 값. 512바이트를 넘으면 프로그래머 오류로 trap 한다
    public let value: Data
    public let valueScope: ValueScope
    /// 읽기 값 공급 함수. core 큐에서 동기로 불린다. 빨리 돌아와야 하고 MainActor 상태에 접근하지 못한다.
    /// central 마다 offset 0 요청에서 부르고 이어지는 offset 요청은 그 값을 쓴다. 돌려준 값은 저장된 값을 바꾸지 않는다
    public let onRead: (@Sendable (CentralID) -> Data)?
    /// 0x2901 · 0x2904 만 된다. CCCD 는 시스템이 만든다
    public let descriptors: [LocalDescriptor]
    /// 읽기 보안. Read 가 없으면 무시한다
    public let readSecurity: AttributeSecurity
    /// 쓰기(응답 있음 · 없음) 보안. Write 가 없으면 무시한다
    public let writeSecurity: AttributeSecurity
    /// 구독(Notify · Indicate 켜기) 보안. 둘 다 없으면 무시한다.
    /// 읽기만 잠그면 페어링하지 않은 central 도 구독해 알림으로 값을 받는다(기기 확인)
    public let subscribeSecurity: AttributeSecurity

    /// 나중에 더하는 필드는 기본값이 있는 인자로 맨 끝에 더한다
    public init(
        uuid: BLEUUID,
        properties: Set<CharacteristicProperty>,
        value: Data = Data(),
        valueScope: ValueScope = .shared,
        onRead: (@Sendable (CentralID) -> Data)? = nil,
        descriptors: [LocalDescriptor] = [],
        readSecurity: AttributeSecurity = .open,
        writeSecurity: AttributeSecurity = .open,
        subscribeSecurity: AttributeSecurity = .open
    ) {
        precondition(value.count <= Self.maxAttributeBytes, "value 는 \(Self.maxAttributeBytes)바이트 이하다")
        self.uuid = uuid
        self.properties = properties
        self.value = value
        self.valueScope = valueScope
        self.onRead = onRead
        self.descriptors = descriptors
        self.readSecurity = readSecurity
        self.writeSecurity = writeSecurity
        self.subscribeSecurity = subscribeSecurity
    }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.uuid == rhs.uuid && lhs.properties == rhs.properties && lhs.value == rhs.value
            && lhs.valueScope == rhs.valueScope && (lhs.onRead == nil) == (rhs.onRead == nil)
            && lhs.descriptors == rhs.descriptors
            && lhs.readSecurity == rhs.readSecurity && lhs.writeSecurity == rhs.writeSecurity
            && lhs.subscribeSecurity == rhs.subscribeSecurity
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(uuid)
        hasher.combine(properties)
        hasher.combine(value)
        hasher.combine(valueScope)
        hasher.combine(onRead == nil)
        hasher.combine(descriptors)
        hasher.combine(readSecurity)
        hasher.combine(writeSecurity)
        hasher.combine(subscribeSecurity)
    }
}

/// 고정 값 descriptor. 읽기만 되고 쓰기 요청에는 모듈이 쓰기 불가로 답한다
public struct LocalDescriptor: Hashable, Sendable {
    public static let userDescriptionUUID = BLEUUID(string: "2901")!
    public static let presentationFormatUUID = BLEUUID(string: "2904")!

    public let uuid: BLEUUID
    public let value: Data

    /// 0x2901 · 0x2904 밖의 UUID 는 `addService` 가 `UNSUPPORTED_DESCRIPTOR` 로 거절한다
    public init(uuid: BLEUUID, value: Data) {
        self.uuid = uuid
        self.value = value
    }

    /// 사용자 설명(0x2901)
    public static func userDescription(_ text: String) -> LocalDescriptor {
        LocalDescriptor(uuid: userDescriptionUUID, value: Data(text.utf8))
    }

    /// 형식(0x2904) 7바이트
    public static func presentationFormat(_ value: Data) -> LocalDescriptor {
        LocalDescriptor(uuid: presentationFormatUUID, value: value)
    }
}

/// 등록한 characteristic 참조. 한 서비스 안 UUID 중복 금지 규칙으로 하나로 정해진다
public struct LocalCharacteristicRef: Hashable, Sendable {
    public let serviceUUID: BLEUUID
    public let characteristicUUID: BLEUUID

    public init(serviceUUID: BLEUUID, characteristicUUID: BLEUUID) {
        self.serviceUUID = serviceUUID
        self.characteristicUUID = characteristicUUID
    }
}
