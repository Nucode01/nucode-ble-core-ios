import NucodeBleCore

/// peripheral 모듈이 내는 실패 코드(contract/peripheral-failure-codes.json). 상수는 iOS 가 내는 코드만 둔다.
/// 같은 뜻의 core 코드(`adapterUnavailable`, `bleUnsupported`, `permissionDenied`, `payloadTooLarge`, `operationTimeout`)는 core 상수를 쓴다.
extension FailureCode {
    /// 다른 요청으로 이미 광고 중이다
    public static let advertisingAlreadyRunning = FailureCode(value: "ADVERTISING_ALREADY_RUNNING", category: .operation, retryability: .never)
    /// 광고 데이터가 크기 한도를 넘는다. 아무것도 광고하지 않았다
    public static let advertisingDataTooLarge = FailureCode(value: "ADVERTISING_DATA_TOO_LARGE", category: .validation, retryability: .never)
    /// 그 밖의 광고 시작 실패
    public static let advertisingStartFailed = FailureCode(value: "ADVERTISING_START_FAILED", category: .operation, retryability: .transientMayHelp)
    /// 블루투스가 꺼지거나 권한을 잃어 광고가 멈췄다(`advertisingStates`)
    public static let advertisingStoppedByAdapter = FailureCode(value: "ADVERTISING_STOPPED_BY_ADAPTER", category: .environment, retryability: .afterEnvironmentChange)
    /// OS 가 서비스 등록을 거절했다
    public static let serviceAddFailed = FailureCode(value: "SERVICE_ADD_FAILED", category: .operation, retryability: .transientMayHelp)
    /// 같은 UUID 의 서비스, 또는 한 서비스 안 같은 UUID 의 characteristic
    public static let duplicateLocalAttribute = FailureCode(value: "DUPLICATE_LOCAL_ATTRIBUTE", category: .validation, retryability: .never)
    /// 0x2901, 0x2904 밖의 descriptor
    public static let unsupportedDescriptor = FailureCode(value: "UNSUPPORTED_DESCRIPTOR", category: .validation, retryability: .never)
    /// 등록되지 않은 서비스나 characteristic 참조
    public static let localAttributeNotFound = FailureCode(value: "LOCAL_ATTRIBUTE_NOT_FOUND", category: .validation, retryability: .never)
    /// `shared` 값에 central 을 지정했다
    public static let invalidValueScope = FailureCode(value: "INVALID_VALUE_SCOPE", category: .validation, retryability: .never)
    /// 지정한 central 을 본 적이 없다(iOS 는 요청이나 구독을 보낸 central 만 안다)
    public static let centralNotConnected = FailureCode(value: "CENTRAL_NOT_CONNECTED", category: .operation, retryability: .never)
    /// 지정한 central 이 구독하지 않았다
    public static let notSubscribed = FailureCode(value: "NOT_SUBSCRIBED", category: .operation, retryability: .never)
    /// 닫힌 peripheral 에 명령했거나 `close()` 가 대기 중 명령을 끝냈다
    public static let peripheralClosed = FailureCode(value: "PERIPHERAL_CLOSED", category: .operation, retryability: .never)

    /// 위 상수 전부. 시험이 peripheral-failure-codes.json 과 맞춰 본다
    package static let peripheralAll: [FailureCode] = [
        advertisingAlreadyRunning, advertisingDataTooLarge, advertisingStartFailed, advertisingStoppedByAdapter,
        serviceAddFailed, duplicateLocalAttribute, unsupportedDescriptor, localAttributeNotFound, invalidValueScope,
        centralNotConnected, notSubscribed, peripheralClosed,
    ]
}
