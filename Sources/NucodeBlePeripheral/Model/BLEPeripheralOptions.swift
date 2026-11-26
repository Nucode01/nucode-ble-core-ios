/// 생성 옵션
public struct BLEPeripheralOptions: Hashable, Sendable {
    /// OS 완료 콜백(광고 시작, 서비스 등록, 알림 대기열)을 기다리는 상한(밀리초). Android `BlePeripheralConfig.operationTimeoutMillis` 와 같다
    public let operationTimeoutMilliseconds: Int
    /// `events` 버퍼. 차면 오래된 것부터 버린다(central `events` 와 같은 규칙)
    public let eventBufferCapacity: Int

    /// 나중에 더하는 필드는 기본값이 있는 인자로 맨 끝에 더한다
    public init(operationTimeoutMilliseconds: Int = 5000, eventBufferCapacity: Int = 256) {
        precondition(operationTimeoutMilliseconds > 0, "operationTimeoutMilliseconds 는 양수다")
        precondition(eventBufferCapacity > 0, "eventBufferCapacity 는 양수다")
        self.operationTimeoutMilliseconds = operationTimeoutMilliseconds
        self.eventBufferCapacity = eventBufferCapacity
    }
}
