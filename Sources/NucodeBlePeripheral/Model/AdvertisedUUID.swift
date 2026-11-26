import NucodeBleCore

extension BLEUUID {
    /// Bluetooth 기본 UUID(0000xxxx-0000-1000-8000-00805f9b34fb) 위의 16비트 값이면 4자 16진, 아니면 nil.
    /// 광고 크기 계산(`AdvertisingPayload`)과 실제 인코딩(Driver)이 같은 판정을 쓰려고 한 곳에 둔다
    package var sixteenBitString: String? {
        let text = string
        guard text.hasPrefix("0000"), text.hasSuffix("-0000-1000-8000-00805f9b34fb") else { return nil }
        return String(text.dropFirst(4).prefix(4))
    }
}
