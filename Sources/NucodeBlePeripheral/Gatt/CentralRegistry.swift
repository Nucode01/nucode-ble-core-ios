import Foundation
import NucodeBleCore

/// 이 서버가 아는 central 과 central 마다의 상태(구독, `PerCentral` 사본, `onRead` 캐시)의 유일한 주인(peripheral-api.md §5.4).
/// 근거: 요청·구독 콜백, 값 명령, 서비스 제거, 어댑터 상실이 같은 목록을 바꾼다.
/// iOS 는 접속·끊김을 모르므로 첫 요청·구독에서 넣고, 블루투스 꺼짐·`removeAllServices`·`close` 에서만 뺀다.
@BLECoreActor
package final class CentralRegistry {
    package let states = StateBroadcaster<[KnownCentral]>([])

    private struct Entry {
        var subscriptions: Set<LocalCharacteristicRef> = []
        var maxNotifyLength: Int
        var copies: [LocalCharacteristicRef: Data] = [:]
        var readCache: [LocalCharacteristicRef: Data] = [:]
    }

    /// 처음 보인 순서
    private var order: [CentralID] = []
    private var entries: [CentralID: Entry] = [:]

    package init() {}

    package var known: [KnownCentral] { states.value }

    package func contains(_ id: CentralID) -> Bool { entries[id] != nil }

    package func isSubscribed(_ id: CentralID, to ref: LocalCharacteristicRef) -> Bool {
        entries[id]?.subscriptions.contains(ref) ?? false
    }

    /// 요청·구독을 보낸 central 을 목록에 넣거나 최대 길이를 고친다
    package func touch(_ central: PortCentral) -> CentralID {
        let id = CentralID(rawValue: central.id)
        if var entry = entries[id] {
            if entry.maxNotifyLength != central.maximumUpdateValueLength {
                entry.maxNotifyLength = central.maximumUpdateValueLength
                entries[id] = entry
                publish()
            }
        } else {
            order.append(id)
            entries[id] = Entry(maxNotifyLength: central.maximumUpdateValueLength)
            publish()
        }
        return id
    }

    package func setSubscribed(_ id: CentralID, _ ref: LocalCharacteristicRef, _ subscribed: Bool) {
        guard var entry = entries[id] else { return }
        if subscribed { entry.subscriptions.insert(ref) } else { entry.subscriptions.remove(ref) }
        entries[id] = entry
        publish()
    }

    // MARK: PerCentral 사본

    /// 사본이 없으면 `fallback`(그때의 기본값)으로 만든다
    package func copy(_ id: CentralID, _ ref: LocalCharacteristicRef, fallback: Data) -> Data {
        if let value = entries[id]?.copies[ref] { return value }
        entries[id]?.copies[ref] = fallback
        return fallback
    }

    package func setCopy(_ id: CentralID, _ ref: LocalCharacteristicRef, _ value: Data) {
        entries[id]?.copies[ref] = value
    }

    /// 목록의 모든 사본을 바꾼다(central 을 지정하지 않은 `setValue`)
    package func setAllCopies(_ ref: LocalCharacteristicRef, _ value: Data) {
        for id in order { entries[id]?.copies[ref] = value }
    }

    // MARK: onRead 캐시

    package func cachedRead(_ id: CentralID, _ ref: LocalCharacteristicRef) -> Data? { entries[id]?.readCache[ref] }

    package func cacheRead(_ id: CentralID, _ ref: LocalCharacteristicRef, _ value: Data) {
        entries[id]?.readCache[ref] = value
    }

    // MARK: 빼기

    /// 서비스가 빠졌다. 그 characteristic 의 구독·사본·캐시를 지운다
    package func forget(refs: Set<LocalCharacteristicRef>) {
        guard !refs.isEmpty else { return }
        var changed = false
        for id in order {
            guard var entry = entries[id] else { continue }
            if !entry.subscriptions.isDisjoint(with: refs) { changed = true }
            entry.subscriptions.subtract(refs)
            for ref in refs {
                entry.copies[ref] = nil
                entry.readCache[ref] = nil
            }
            entries[id] = entry
        }
        if changed { publish() }
    }

    /// 목록을 비우고 뺀 central 을 돌려준다
    @discardableResult
    package func removeAll() -> [CentralID] {
        let removed = order
        order.removeAll()
        entries.removeAll()
        if !removed.isEmpty { publish() }
        return removed
    }

    package func close() {
        removeAll()
        states.close()
    }

    private func publish() {
        states.send(order.compactMap { id in
            entries[id].map { KnownCentral(id: id, subscriptions: $0.subscriptions, maxNotifyLength: $0.maxNotifyLength) }
        })
    }
}
