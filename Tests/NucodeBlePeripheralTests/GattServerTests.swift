import Foundation
import NucodeBleCore
import XCTest
@testable import NucodeBlePeripheral

final class GattServerTests: XCTestCase {
    private var serviceUUID: BLEUUID { F.serviceUUID }
    private var tx: LocalCharacteristicRef { F.tx }
    private var copyRef: LocalCharacteristicRef { F.copyRef }
    private func service(onRead: (@Sendable (CentralID) -> Data)? = nil) -> LocalService { F.service(onRead: onRead) }

    private func ready(_ service: LocalService? = nil) async throws -> PeripheralHarness {
        let h = await PeripheralHarness()
        h.peripheral.start()
        try await h.peripheral.addService(service ?? F.service())
        return h
    }

    private func expectFailure(_ code: String, file: StaticString = #filePath, line: UInt = #line, _ body: () async throws -> Void) async {
        do {
            try await body()
            XCTFail("\(code) 를 던져야 한다", file: file, line: line)
        } catch {
            XCTAssertEqual(failureCode(error), code, "\(error)", file: file, line: line)
        }
    }

    private func collect(_ stream: AsyncStream<PeripheralEvent>, count: Int) async -> [String] {
        var out: [String] = []
        for await event in stream {
            switch event {
            case .read(let c, let r): out.append("read \(c) \(r.characteristicUUID.string.prefix(8))")
            case .write(let c, let r, let v): out.append("write \(c) \(r.characteristicUUID.string.prefix(8)) \(v.count)B")
            case .subscribed(let c, let r): out.append("sub \(c) \(r.characteristicUUID.string.prefix(8))")
            case .unsubscribed(let c, let r): out.append("unsub \(c) \(r.characteristicUUID.string.prefix(8))")
            case .errorResponded(let c, _, _, let s): out.append("error \(c) \(s)")
            case .serviceRestoreFailed(let u, let f): out.append("restoreFailed \(u.string.prefix(8)) \(f.code.value)")
            }
            if out.count == count { break }
        }
        return out
    }

    private func services(_ h: PeripheralHarness) -> [BLEUUID] {
        runOnCore { h.runtime.gatt.services.value.map(\.uuid) }
    }

    private func centrals(_ h: PeripheralHarness) -> [KnownCentral] {
        runOnCore { h.runtime.gatt.registry.known }
    }

    // MARK: 등록

    func testAddServicePublishesAndRejectsDuplicatesAndUnsupportedDescriptor() async throws {
        let h = try await ready()
        XCTAssertEqual(services(h), [serviceUUID])
        await expectFailure("DUPLICATE_LOCAL_ATTRIBUTE") { try await h.peripheral.addService(F.service()) }
        let other = BLEUUID(string: "180F")!
        let c = LocalCharacteristic(uuid: F.txUUID, properties: [.read])
        await expectFailure("DUPLICATE_LOCAL_ATTRIBUTE") { try await h.peripheral.addService(LocalService(uuid: other, characteristics: [c, c])) }
        let bad = LocalCharacteristic(uuid: F.txUUID, properties: [.read], descriptors: [LocalDescriptor(uuid: BLEUUID(string: "2902")!, value: Data())])
        await expectFailure("UNSUPPORTED_DESCRIPTOR") { try await h.peripheral.addService(LocalService(uuid: other, characteristics: [bad])) }
        let added = await h.manager.added.count
        XCTAssertEqual(added, 1)
    }

    func testAddBeforePoweredOnWaitsForAdapterThenRegisters() async throws {
        let h = await PeripheralHarness(state: .unknown)
        h.peripheral.start()
        let task = Task { [peripheral = h.peripheral, service = service()] in try await peripheral.addService(service) }
        try await Task.sleep(for: .milliseconds(5))
        let early = await h.manager.added.count
        XCTAssertEqual(early, 0)
        runOnCore { h.manager.setState(.poweredOn) }
        try await task.value
        XCTAssertEqual(services(h), [serviceUUID])
    }

    func testPlatformAddErrorAndTimeout() async throws {
        let h = await PeripheralHarness()
        h.peripheral.start()
        runOnCore { h.manager.addError = PortError(domain: "CBATTErrorDomain", code: 14, message: "x") }
        await expectFailure("SERVICE_ADD_FAILED") { try await h.peripheral.addService(F.service()) }
        runOnCore {
            h.manager.addError = nil
            h.manager.holdAdd = true
        }
        await expectFailure("OPERATION_TIMEOUT") { try await h.peripheral.addService(F.service()) }
        XCTAssertEqual(services(h), [])
    }

    // MARK: 요청 응답

    func testReadReturnsStoredValueWithOffsetAndRecordsOnce() async throws {
        let h = try await ready()
        let events = h.peripheral.events
        let (t1, t2, t3) = runOnCore { (h.manager.read(F.tx, from: F.phone), h.manager.read(F.tx, from: F.phone, offset: 2), h.manager.read(F.tx, from: F.phone, offset: 9)) }
        let r1 = runOnCore { h.manager.response(t1) }
        let r2 = runOnCore { h.manager.response(t2) }
        let r3 = runOnCore { h.manager.response(t3) }
        XCTAssertEqual(r1?.status, 0)
        XCTAssertEqual(r1?.value, Data("hello".utf8))
        XCTAssertEqual(r2?.value, Data("llo".utf8))
        XCTAssertEqual(r3?.status, ATTStatus.invalidOffset)
        let log = await collect(events, count: 2)
        XCTAssertEqual(log, ["read central-a c3a70003", "error central-a 7"])
        XCTAssertEqual(centrals(h).map(\.id.rawValue), ["central-a"])
    }

    func testOnReadIsCalledPerCentralAtOffsetZeroAndCached() async throws {
        let counter = Counter()
        let h = try await ready(service(onRead: { central in Data("v\(counter.next())-\(central)".utf8) }))
        let (a0, a5, b0) = runOnCore {
            (h.manager.read(F.tx, from: F.phone), h.manager.read(F.tx, from: F.phone, offset: 5), h.manager.read(F.tx, from: F.tablet))
        }
        let first = runOnCore { h.manager.response(a0)?.value }
        let cont = runOnCore { h.manager.response(a5)?.value }
        let other = runOnCore { h.manager.response(b0)?.value }
        XCTAssertEqual(first, Data("v1-central-a".utf8))
        XCTAssertEqual(cont, Data("ntral-a".utf8), "이어 읽기는 캐시를 쓴다")
        XCTAssertEqual(other, Data("v2-central-b".utf8))
    }

    func testWriteStoresAndRejectsWithoutSaving() async throws {
        let h = try await ready()
        let events = h.peripheral.events
        let ok = runOnCore { h.manager.write([(F.rx, Data([1, 2, 3]), 0)], from: F.phone) }
        let denied = runOnCore { h.manager.write([(F.rx, Data([9]), 0), (F.tx, Data([9]), 0)], from: F.phone) }
        let long = runOnCore { h.manager.write([(F.rx, Data(count: 513), 0)], from: F.phone) }
        XCTAssertEqual(runOnCore { h.manager.response(ok)?.status }, 0)
        XCTAssertEqual(runOnCore { h.manager.response(denied)?.status }, ATTStatus.writeNotPermitted)
        XCTAssertEqual(runOnCore { h.manager.response(long)?.status }, ATTStatus.invalidAttributeValueLength)
        let log = await collect(events, count: 3)
        XCTAssertEqual(log, ["write central-a c3a70001 3B", "error central-a 3", "error central-a 13"])
        let read = runOnCore { () -> Data? in
            h.runtime.gatt.characteristic(F.rx).map { _ in Data() }
        }
        XCTAssertNotNil(read)
    }

    func testPerCentralCopiesAreSeparateAndSharedSetValueRejectsCentral() async throws {
        let h = try await ready()
        runOnCore { _ = h.manager.write([(F.copyRef, Data([7]), 0)], from: F.phone) }
        let (pa, pb) = runOnCore { (h.manager.read(F.copyRef, from: F.phone), h.manager.read(F.copyRef, from: F.tablet)) }
        XCTAssertEqual(runOnCore { h.manager.response(pa)?.value }, Data([7]))
        XCTAssertEqual(runOnCore { h.manager.response(pb)?.value }, Data([1]), "다른 central 은 기본값 사본")
        try await h.peripheral.setValue(Data([5]), for: copyRef, central: CentralID(rawValue: "central-b"))
        let pb2 = runOnCore { h.manager.read(F.copyRef, from: F.tablet) }
        XCTAssertEqual(runOnCore { h.manager.response(pb2)?.value }, Data([5]))
        await expectFailure("INVALID_VALUE_SCOPE") { try await h.peripheral.setValue(Data(), for: F.tx, central: CentralID(rawValue: "nobody")) }
        await expectFailure("CENTRAL_NOT_CONNECTED") { try await h.peripheral.setValue(Data(), for: F.copyRef, central: CentralID(rawValue: "nobody")) }
        await expectFailure("LOCAL_ATTRIBUTE_NOT_FOUND") {
            try await h.peripheral.setValue(Data(), for: LocalCharacteristicRef(serviceUUID: F.serviceUUID, characteristicUUID: BLEUUID(string: "180A")!), central: nil)
        }
        await expectFailure("PAYLOAD_TOO_LARGE") { try await h.peripheral.setValue(Data(count: 513), for: F.tx, central: nil) }
    }

    func testScopeIsCheckedBeforeLengthLikeAndroid() async throws {
        let h = try await ready()
        await expectFailure("INVALID_VALUE_SCOPE") { try await h.peripheral.setValue(Data(count: 513), for: F.tx, central: CentralID(rawValue: "x")) }
    }

    func testRemoveWhilePendingAddLetsAddSucceedAndLeavesNoService() async throws {
        let h = await PeripheralHarness()
        h.peripheral.start()
        runOnCore { h.manager.holdAdd = true }
        let task = Task { [peripheral = h.peripheral] in try await peripheral.addService(F.service()) }
        for _ in 0..<100 where !runOnCore({ h.runtime.gatt.validate(F.service()) != nil }) { try await Task.sleep(for: .milliseconds(2)) }
        await h.peripheral.removeService(F.serviceUUID)
        // 드라이버는 지운 등록의 늦은 완료를 넘기지 않는다. 기한(OPERATION_TIMEOUT)을 기다리지 않고 성공해야 한다
        runOnCore { h.manager.deliverAdd(F.service(), error: nil) }
        try await task.value
        XCTAssertEqual(services(h), [])
        let added = await h.manager.added.count
        XCTAssertEqual(added, 0, "지운 등록은 올라가지 않는다")
    }

    func testRemoveAllWhilePendingAddLetsAddSucceedAndNextAddProceeds() async throws {
        let h = await PeripheralHarness()
        h.peripheral.start()
        runOnCore { h.manager.holdAdd = true }
        let task = Task { [peripheral = h.peripheral] in try await peripheral.addService(F.service()) }
        for _ in 0..<100 where !runOnCore({ h.runtime.gatt.validate(F.service()) != nil }) { try await Task.sleep(for: .milliseconds(2)) }
        await h.peripheral.removeAllServices()
        try await task.value
        // 뒤의 등록이 막히지 않는다: 앞 등록의 완료를 기다리지 않고 바로 다음 차례로 넘어간다
        runOnCore { h.manager.holdAdd = false }
        try await h.peripheral.addService(F.service())
        XCTAssertEqual(services(h), [F.serviceUUID])
    }

    // MARK: 알림

    func testNotifyAfterServiceRemovedWhileQueuedFailsThatCentral() async throws {
        let h = try await ready()
        runOnCore {
            h.manager.subscribe(F.phone, F.tx)
            h.manager.queueRoom = 0
        }
        let task = Task { [peripheral = h.peripheral] in try await peripheral.notify(Data([1]), for: F.tx, central: nil) }
        try await Task.sleep(for: .milliseconds(5))
        await h.peripheral.removeService(F.serviceUUID)
        runOnCore { h.manager.drainQueue() }
        let result = try await task.value
        XCTAssertTrue(result.sentTo.isEmpty)
        XCTAssertEqual(result.failed[CentralID(rawValue: "central-a")]?.code, .localAttributeNotFound)
    }

    func testNotifySendsToSubscribersAndWaitsForReady() async throws {
        let h = try await ready()
        runOnCore {
            h.manager.subscribe(F.phone, F.tx)
            h.manager.subscribe(F.tablet, F.tx)
            h.manager.queueRoom = 1
        }
        let task = Task { [peripheral = h.peripheral, tx] in try await peripheral.notify(Data("hi".utf8), for: tx, central: nil) }
        try await Task.sleep(for: .milliseconds(5))
        runOnCore { h.manager.drainQueue() }
        let result = try await task.value
        XCTAssertEqual(result.sentTo.map(\.rawValue), ["central-a", "central-b"])
        XCTAssertTrue(result.failed.isEmpty)
        let readBack = runOnCore { h.manager.read(F.tx, from: F.phone) }
        XCTAssertEqual(runOnCore { h.manager.response(readBack)?.value }, Data("hi".utf8), "notify 는 값도 바꾼다")
    }

    func testCloseWhileNotifyWaitsReturnsResultWithClosedForTheRest() async throws {
        let h = try await ready()
        runOnCore {
            h.manager.subscribe(F.phone, F.tx)
            h.manager.subscribe(F.tablet, F.tx)
            h.manager.queueRoom = 1
        }
        let task = Task { [peripheral = h.peripheral, tx] in try await peripheral.notify(Data([1]), for: tx, central: nil) }
        try await Task.sleep(for: .milliseconds(5))
        h.peripheral.close()
        let result = try await task.value
        XCTAssertEqual(result.sentTo.map(\.rawValue), ["central-a"], "이미 보낸 central 은 남긴다")
        XCTAssertEqual(result.failed.mapValues(\.code.value), [CentralID(rawValue: "central-b"): "PERIPHERAL_CLOSED"])
    }

    func testCentralUnsubscribedBeforeItsTurnIsLeftOut() async throws {
        let h = try await ready()
        runOnCore {
            h.manager.subscribe(F.phone, F.tx)
            h.manager.subscribe(F.tablet, F.tx)
            h.manager.queueRoom = 1
        }
        let task = Task { [peripheral = h.peripheral, tx] in try await peripheral.notify(Data([1]), for: tx, central: nil) }
        try await Task.sleep(for: .milliseconds(5))
        // 두 번째 central 은 차례를 기다리는 중에 해지한다
        runOnCore {
            h.manager.subscribe(F.tablet, F.tx, false)
            h.manager.drainQueue()
        }
        let result = try await task.value
        XCTAssertEqual(result.sentTo.map(\.rawValue), ["central-a"])
        XCTAssertTrue(result.failed.isEmpty, "해지한 central 은 failed 에도 넣지 않는다: \(result.failed)")
    }

    func testCancelledTimeoutDoesNotFailTheNextWait() async throws {
        // 기한 20000ms 는 200ms. 첫 기한(0ms 에 걺)은 취소돼도 200ms 에 깨어나고, 새 기한(150ms 에 걺)은 350ms 다
        let h = await PeripheralHarness(options: BLEPeripheralOptions(operationTimeoutMilliseconds: 20_000), clock: UncancellableClock())
        h.peripheral.start()
        try await h.peripheral.addService(service())
        runOnCore {
            h.manager.subscribe(F.phone, F.tx)
            h.manager.queueRoom = 0
        }
        let first = Task { [peripheral = h.peripheral, tx] in try await peripheral.notify(Data([1]), for: tx, central: nil) }
        try await Task.sleep(for: .milliseconds(10))
        let second = Task { [peripheral = h.peripheral, tx] in try await peripheral.notify(Data([2]), for: tx, central: nil) }
        try await Task.sleep(for: .milliseconds(140))
        // 첫 알림만 보낼 자리: 두 번째는 다시 기다리며 새 기한을 건다
        runOnCore { h.manager.drainQueue(room: 1) }
        _ = try await first.value
        // 첫 기한이 깨어난 뒤, 새 기한 전에 자리를 준다
        try await Task.sleep(for: .milliseconds(110))
        runOnCore { h.manager.drainQueue() }
        let result = try await second.value
        XCTAssertEqual(result.sentTo.map(\.rawValue), ["central-a"], "취소된 앞 기한이 새 기다림을 시간 초과로 끝내면 안 된다: \(result.failed)")
    }

    func testNotifyTooLongForOneCentralSendsNothingAndKeepsValue() async throws {
        let h = try await ready()
        runOnCore {
            h.manager.subscribe(F.phone, F.tx)
            h.manager.subscribe(F.tablet, F.tx)
        }
        await expectFailure("PAYLOAD_TOO_LARGE") { _ = try await h.peripheral.notify(Data(count: 21), for: F.tx, central: nil) }
        let sent = await h.manager.sent.count
        XCTAssertEqual(sent, 0)
        let t = runOnCore { h.manager.read(F.tx, from: F.phone) }
        XCTAssertEqual(runOnCore { h.manager.response(t)?.value }, Data("hello".utf8))
        await expectFailure("NOT_SUBSCRIBED") { _ = try await h.peripheral.notify(Data(), for: F.copyRef, central: CentralID(rawValue: "central-a")) }
        let empty = try await h.peripheral.notify(Data([1]), for: copyRef, central: nil)
        XCTAssertTrue(empty.sentTo.isEmpty && empty.failed.isEmpty, "구독자가 없으면 빈 결과")
    }

    func testNotifyTimeoutFailsThatCentralOnly() async throws {
        let h = try await ready()
        runOnCore {
            h.manager.subscribe(F.phone, F.tx)
            h.manager.queueRoom = 0
        }
        let result = try await h.peripheral.notify(Data([1]), for: tx, central: nil)
        XCTAssertEqual(result.failed[CentralID(rawValue: "central-a")]?.code, .operationTimeout)
    }

    // MARK: 어댑터와 수명

    func testPowerCycleClearsCentralsKeepsServicesAndReAdds() async throws {
        let h = try await ready()
        let events = h.peripheral.events
        runOnCore { h.manager.subscribe(F.phone, F.tx) }
        XCTAssertEqual(centrals(h).count, 1)
        runOnCore { h.manager.setState(.poweredOff) }
        XCTAssertEqual(centrals(h).count, 0)
        XCTAssertEqual(services(h), [serviceUUID], "등록 의도는 남는다")
        runOnCore { h.manager.addError = PortError(domain: "CBATTErrorDomain", code: 14, message: "x") }
        runOnCore { h.manager.setState(.poweredOn) }
        let log = await collect(events, count: 2)
        XCTAssertEqual(log, ["sub central-a c3a70003", "restoreFailed c3a70000 SERVICE_ADD_FAILED"])
        XCTAssertEqual(services(h), [])
    }

    func testPowerCycleReAddsService() async throws {
        let h = try await ready()
        runOnCore { h.manager.setState(.poweredOff) }
        runOnCore { h.manager.setState(.poweredOn) }
        for _ in 0..<100 where await h.manager.added.isEmpty { try await Task.sleep(for: .milliseconds(2)) }
        let added = await h.manager.added.map(\.uuid)
        XCTAssertEqual(added, [serviceUUID])
    }

    func testRemoveDuringReAddDoesNotWaitForTimeout() async throws {
        // 기한을 길게(배율 0.01 로 600ms) 두어, 기한까지 기다리면 아래 시간 검사가 드러낸다
        let h = await PeripheralHarness(options: BLEPeripheralOptions(operationTimeoutMilliseconds: 60_000))
        h.peripheral.start()
        try await h.peripheral.addService(service())
        runOnCore {
            h.manager.setState(.poweredOff)
            h.manager.holdAdd = true
            h.manager.setState(.poweredOn)
        }
        for _ in 0..<100 where await h.manager.pending.isEmpty { try await Task.sleep(for: .milliseconds(2)) }
        await h.peripheral.removeService(serviceUUID)
        runOnCore { h.manager.holdAdd = false }
        let started = ContinuousClock.now
        try await h.peripheral.addService(service())
        XCTAssertLessThan(ContinuousClock.now - started, .milliseconds(300), "지운 다시 올리기의 완료를 기다리지 않고 다음 등록으로 넘어간다")
        XCTAssertEqual(services(h), [serviceUUID])
    }

    func testRemoveServiceForgetsSubscriptionsAndCloseClearsServices() async throws {
        let h = try await ready()
        runOnCore { h.manager.subscribe(F.phone, F.tx) }
        await h.peripheral.removeService(serviceUUID)
        XCTAssertEqual(services(h), [])
        XCTAssertEqual(centrals(h).first?.subscriptions, [])
        try await h.peripheral.addService(service())
        await h.peripheral.removeAllServices()
        XCTAssertEqual(centrals(h).count, 0)
        try await h.peripheral.addService(service())
        h.peripheral.close()
        XCTAssertEqual(services(h), [])
        await expectFailure("PERIPHERAL_CLOSED") { try await h.peripheral.addService(F.service()) }
        await expectFailure("PERIPHERAL_CLOSED") { try await h.peripheral.setValue(Data(), for: F.tx, central: nil) }
    }
}

/// `onRead` 호출 수(동기 호출만 해서 잠금 없이 세지 않으려고 잠근다)
private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    func next() -> Int {
        lock.lock()
        defer { lock.unlock() }
        value += 1
        return value
    }
}

/// 시험 고정값(클로저가 시험 객체를 잡지 않게 파일 수준에 둔다)
private enum F {
    static let serviceUUID = BLEUUID(string: "c3a70000-5b1e-4f7a-9c2d-37a1b2c3d400")!
    static let txUUID = BLEUUID(string: "c3a70003-5b1e-4f7a-9c2d-37a1b2c3d400")!
    static let rxUUID = BLEUUID(string: "c3a70001-5b1e-4f7a-9c2d-37a1b2c3d400")!
    static let copyUUID = BLEUUID(string: "c3a70006-5b1e-4f7a-9c2d-37a1b2c3d400")!
    static let phone = PortCentral(id: "central-a", maximumUpdateValueLength: 20)
    static let tablet = PortCentral(id: "central-b", maximumUpdateValueLength: 182)

    static var tx: LocalCharacteristicRef { LocalCharacteristicRef(serviceUUID: serviceUUID, characteristicUUID: txUUID) }
    static var rx: LocalCharacteristicRef { LocalCharacteristicRef(serviceUUID: serviceUUID, characteristicUUID: rxUUID) }
    static var copyRef: LocalCharacteristicRef { LocalCharacteristicRef(serviceUUID: serviceUUID, characteristicUUID: copyUUID) }

    static func service(onRead: (@Sendable (CentralID) -> Data)? = nil) -> LocalService {
        LocalService(uuid: serviceUUID, characteristics: [
            LocalCharacteristic(uuid: txUUID, properties: [.read, .notify], value: Data("hello".utf8), onRead: onRead,
                                descriptors: [.userDescription("TX")]),
            LocalCharacteristic(uuid: rxUUID, properties: [.writeWithResponse, .writeWithoutResponse]),
            LocalCharacteristic(uuid: copyUUID, properties: [.read, .writeWithResponse, .notify], value: Data([1]), valueScope: .perCentral),
        ])
    }

}
