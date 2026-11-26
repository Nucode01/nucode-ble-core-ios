import NucodeBleCore

/// 공개 `BLEPeripheral` 을 만든다.
public enum BLEPeripheralFactory {
    /// CoreBluetooth 로 잇는다. manager 는 `start()` 에서 만든다. 한 프로세스에 하나만 만든다(막지는 않는다)
    public static func make(options: BLEPeripheralOptions = BLEPeripheralOptions()) -> any BLEPeripheral {
        DefaultBLEPeripheral(
            options: options,
            environment: .bundle(.main),
            clock: ScaledClock.realtime,
            authorization: CoreBluetoothPeripheralManager.authorization
        ) {
            CoreBluetoothPeripheralManager()
        }
    }
}
