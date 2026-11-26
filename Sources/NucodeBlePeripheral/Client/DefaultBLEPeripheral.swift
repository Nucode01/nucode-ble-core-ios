import Foundation
import NucodeBleCore

/// `BLEPeripheral` 구현: 상태 없는 Sendable view. 상태는 `PeripheralRuntime` 이 `@BLECoreActor` 위에서 갖는다.
/// 공개 생성은 `BLEPeripheralFactory` 가 한다. `package` 생성자는 시험이 포트·시계·환경을 주입한다.
package final class DefaultBLEPeripheral: BLEPeripheral {
    package let runtime: PeripheralRuntime

    package init(
        options: BLEPeripheralOptions = BLEPeripheralOptions(),
        environment: BLEEnvironment,
        clock: any BLEClock,
        authorization: PortAuthorization,
        managerFactory: @escaping @BLECoreActor @Sendable () -> any PeripheralManagerPort
    ) {
        runtime = runOnCore {
            PeripheralRuntime(
                options: options,
                environment: environment,
                clock: clock,
                authorization: authorization,
                managerFactory: managerFactory
            )
        }
    }

    public var adapterStates: AsyncStream<AdapterState> {
        runOnCore { [runtime] in runtime.adapter.states.subscribe() }
    }

    public var advertisingStates: AsyncStream<AdvertisingState> {
        runOnCore { [runtime] in runtime.advertising.states.subscribe() }
    }

    public func start() {
        runOnCore { [runtime] in runtime.start() }
    }

    public func startAdvertising(_ request: AdvertiseRequest) async throws {
        try await runtime.startAdvertising(request)
    }

    public func stopAdvertising() async {
        runOnCore { [runtime] in runtime.stopAdvertising() }
    }

    public var services: AsyncStream<[LocalService]> {
        runOnCore { [runtime] in runtime.gatt.services.subscribe() }
    }

    public var centrals: AsyncStream<[KnownCentral]> {
        runOnCore { [runtime] in runtime.gatt.registry.states.subscribe() }
    }

    public var events: AsyncStream<PeripheralEvent> {
        runOnCore { [runtime] in runtime.gatt.events.subscribe(bufferLimit: runtime.eventBufferCapacity) }
    }

    public func addService(_ service: LocalService) async throws {
        try await runtime.addService(service)
    }

    public func removeService(_ uuid: BLEUUID) async {
        runOnCore { [runtime] in runtime.removeService(uuid) }
    }

    public func removeAllServices() async {
        runOnCore { [runtime] in runtime.removeAllServices() }
    }

    public func setValue(_ value: Data, for characteristic: LocalCharacteristicRef, central: CentralID?) async throws {
        try runOnCore { [runtime] in Result { try runtime.setValue(value, for: characteristic, central: central) } }.get()
    }

    public func notify(_ value: Data, for characteristic: LocalCharacteristicRef, central: CentralID?) async throws -> NotifyResult {
        try await runtime.notify(value, for: characteristic, central: central)
    }

    public func close() {
        runOnCore { [runtime] in runtime.close() }
    }
}
