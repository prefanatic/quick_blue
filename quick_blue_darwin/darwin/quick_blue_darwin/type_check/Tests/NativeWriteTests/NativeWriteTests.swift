import XCTest
import CoreBluetooth
import Flutter
import AccessorySetupKit
import QuickBlueRestorationSummary
@testable import QuickBlueDarwinPluginTypeCheck

private final class Messenger: FlutterBinaryMessenger {
    var serviceMessages: [(String, [Any?])] = []
    var serviceMessage: XCTestExpectation?
    var l2cap: FlutterStreamHandler?

    func record(name: String, message: Any?) {
        if name.contains(".onService"), let args = message as? [Any?] {
            serviceMessages.append((String(name.split(separator: ".").last!), args))
            serviceMessage?.fulfill()
        }
    }

    func listen(name: String, handler: FlutterStreamHandler?) {
        if name.hasSuffix(".l2CapSocketEvents") { l2cap = handler }
    }
}

private final class Registrar: FlutterPluginRegistrar {
    let channel = Messenger()
    var plugin: QuickBlueDarwinPlugin?
    func messenger() -> FlutterBinaryMessenger { channel }
    func publish(_ value: NSObject) { plugin = value as? QuickBlueDarwinPlugin }
}

private final class RecordingPeripheral: CBPeripheral {
    var writes: [(Data, CBCharacteristicWriteType)] = []
    var acknowledgedLimit = 512
    var commandLimit = 97
    var commandSlots: Int?
    var characteristics: [CBCharacteristic] = []

    override func maximumWriteValueLength(for type: CBCharacteristicWriteType) -> Int {
        type == .withResponse ? acknowledgedLimit : commandLimit
    }

    override func writeValue(_ data: Data, for characteristic: CBCharacteristic, type: CBCharacteristicWriteType) {
        writes.append((data, type))
        characteristics.append(characteristic)
        if type == .withoutResponse, let slots = commandSlots {
            commandSlots = slots - 1
            canSendWriteWithoutResponse = slots > 1
        }
    }
}

private final class WriteFixture {
    let messenger = Messenger()
    let peripheral = RecordingPeripheral()
    let service = CBService()
    let characteristic = CBCharacteristic()
    let plugin: QuickBlueDarwinPlugin
    let manager: CBCentralManager
    var clients: [QuickBlueDarwinPlugin] = []

    var deviceId: String { peripheral.identifier.uuidString }

    init() throws {
        peripheral.state = .connected
        peripheral.canSendWriteWithoutResponse = false
        service.uuid = CBUUID(string: "180d")
        characteristic.uuid = CBUUID(string: "2a37")
        characteristic.properties = [.write, .writeWithoutResponse]
        characteristic.service = service
        service.characteristics = [characteristic]
        peripheral.services = [service]
        CBCentralManager.testPeripherals.append(peripheral)
        plugin = Self.makePlugin(messenger)
        try plugin.connect(deviceId: peripheral.identifier.uuidString)
        manager = try XCTUnwrap(CBCentralManager.testInstance)
        clients.append(plugin)
    }

    private static func makePlugin(_ messenger: Messenger = Messenger()) -> QuickBlueDarwinPlugin {
        QuickBlueDarwinPlugin(
            flutterApi: QuickBlueFlutterApi(binaryMessenger: messenger),
            restorationBootstrapPolicy: CoreBluetoothRestorationBootstrapPolicy(persistentOptIn: false)
        )
    }

    func addClient() throws -> QuickBlueDarwinPlugin {
        let client = Self.makePlugin()
        try client.connect(deviceId: deviceId)
        clients.append(client)
        return client
    }

    func write(
        _ byte: UInt8,
        client: QuickBlueDarwinPlugin? = nil,
        characteristic: CBCharacteristic? = nil,
        completion: @escaping (Result<Void, Error>) -> Void
    ) {
        let target = characteristic ?? self.characteristic
        (client ?? plugin).writeValue(
            deviceId: deviceId,
            service: target.service!.uuid.uuidStr,
            characteristic: target.uuid.uuidStr,
            value: FlutterStandardTypedData(bytes: Data([byte])),
            bleOutputProperty: .withoutResponse,
            completion: completion
        )
    }

    func ready(slots: Int? = nil) {
        peripheral.commandSlots = slots
        peripheral.canSendWriteWithoutResponse = true
        peripheral.delegate?.peripheralIsReady(toSendWriteWithoutResponse: peripheral)
    }

    func disconnectRemotely() {
        peripheral.state = .disconnected
        manager.delegate?.centralManager(manager, didDisconnectPeripheral: peripheral, error: nil)
    }

    func close() {
        disconnectRemotely()
        for client in clients {
            client.detachFromEngine(for: Registrar())
        }
        CBCentralManager.testPeripherals.removeAll { $0 === peripheral }
    }
}

final class NativeWriteTests: XCTestCase {
    private func codes(_ results: [Result<Void, Error>]) -> [String] {
        results.map { result in
            switch result {
            case .success: return "success"
            case .failure(let error): return (error as? PigeonError)?.code ?? "unknown"
            }
        }
    }

    func testNativeLimitsBackpressureAndCompletion() throws {
        let fixture = try WriteFixture()
        defer { fixture.close() }
        let peripheral = fixture.peripheral
        peripheral.canSendWriteWithoutResponse = true
        let characteristic = fixture.characteristic
        let plugin = fixture.plugin
        let deviceId = fixture.deviceId
        XCTAssertEqual(try plugin.maximumWriteValueLength(deviceId: deviceId, bleOutputProperty: .withResponse), 512)
        XCTAssertEqual(try plugin.maximumWriteValueLength(deviceId: deviceId, bleOutputProperty: .withoutResponse), 97)
        peripheral.commandLimit = 80
        XCTAssertEqual(try plugin.maximumWriteValueLength(deviceId: deviceId, bleOutputProperty: .withoutResponse), 80)

        func write(_ size: Int, _ mode: PlatformBleOutputProperty, _ completion: @escaping (Result<Void, Error>) -> Void) {
            plugin.writeValue(
                deviceId: deviceId, service: "180d", characteristic: "2a37",
                value: FlutterStandardTypedData(bytes: Data(repeating: 1, count: size)),
                bleOutputProperty: mode, completion: completion
            )
        }

        var commandCompletions = 0
        write(80, .withoutResponse) { result in
            if case .failure(let error) = result { XCTFail("Unexpected error: \(error)") }
            commandCompletions += 1
        }
        XCTAssertEqual(commandCompletions, 1)
        XCTAssertEqual(peripheral.writes.count, 1)

        peripheral.canSendWriteWithoutResponse = false
        var blockedResults: [Result<Void, Error>] = []
        write(1, .withoutResponse) { result in
            blockedResults.append(result)
        }
        XCTAssertTrue(blockedResults.isEmpty)
        XCTAssertEqual(peripheral.writes.count, 1)

        var lengthError: String?
        write(81, .withoutResponse) { result in
            if case .failure(let error) = result { lengthError = (error as? PigeonError)?.code }
        }
        XCTAssertEqual(lengthError, "IllegalArgument")
        XCTAssertEqual(peripheral.writes.count, 1)

        var acknowledgedCompletions = 0
        write(512, .withResponse) { result in
            if case .failure(let error) = result { XCTFail("Unexpected error: \(error)") }
            acknowledgedCompletions += 1
        }
        XCTAssertEqual(acknowledgedCompletions, 0)
        XCTAssertEqual(peripheral.writes.count, 2)
        peripheral.delegate?.peripheral(peripheral, didWriteValueFor: characteristic, error: nil)
        XCTAssertEqual(acknowledgedCompletions, 1)

        peripheral.canSendWriteWithoutResponse = true
        peripheral.delegate?.peripheralIsReady(toSendWriteWithoutResponse: peripheral)
        XCTAssertEqual(codes(blockedResults), ["success"])
        write(1, .withoutResponse) { result in
            if case .failure(let error) = result { XCTFail("Unexpected error: \(error)") }
            commandCompletions += 1
        }
        XCTAssertEqual(commandCompletions, 2)
        XCTAssertEqual(peripheral.writes.count, 4)
        XCTAssertThrowsError(try plugin.maximumWriteValueLength(deviceId: UUID().uuidString, bleOutputProperty: .withResponse))
    }

    func testBlockedWriteWaitsForReadinessAndCompletesOnce() throws {
        let fixture = try WriteFixture()
        defer { fixture.close() }
        var results: [Result<Void, Error>] = []
        fixture.write(7) { results.append($0) }
        XCTAssertTrue(results.isEmpty)
        XCTAssertTrue(fixture.peripheral.writes.isEmpty)
        fixture.peripheral.delegate?.peripheralIsReady(toSendWriteWithoutResponse: fixture.peripheral)
        XCTAssertTrue(results.isEmpty)
        XCTAssertTrue(fixture.peripheral.writes.isEmpty)
        fixture.ready()
        fixture.ready()
        XCTAssertEqual(codes(results), ["success"])
        XCTAssertEqual(fixture.peripheral.writes.map { $0.0 }, [Data([7])])
    }

    func testSharedQueuePreservesOrderAndChecksCapacityForEveryWrite() throws {
        let fixture = try WriteFixture()
        defer { fixture.close() }
        let peer = try fixture.addClient()
        let other = CBCharacteristic()
        other.uuid = CBUUID(string: "2a38")
        other.properties = [.writeWithoutResponse]
        other.service = fixture.service
        fixture.service.characteristics?.append(other)
        var completed: [UInt8] = []
        fixture.write(1) { result in
            XCTAssertEqual(self.codes([result]), ["success"])
            completed.append(1)
        }
        fixture.write(2, client: peer, characteristic: other) { result in
            XCTAssertEqual(self.codes([result]), ["success"])
            completed.append(2)
        }
        fixture.write(3) { result in
            XCTAssertEqual(self.codes([result]), ["success"])
            completed.append(3)
        }
        fixture.ready(slots: 1)
        XCTAssertEqual(completed, [1])
        fixture.ready(slots: 1)
        XCTAssertEqual(completed, [1, 2])
        fixture.ready(slots: 1)
        XCTAssertEqual(completed, [1, 2, 3])
        XCTAssertEqual(fixture.peripheral.writes.map { $0.0 }, [Data([1]), Data([2]), Data([3])])
        XCTAssertTrue(fixture.peripheral.characteristics[0] === fixture.characteristic)
        XCTAssertTrue(fixture.peripheral.characteristics[1] === other)
        XCTAssertTrue(fixture.peripheral.characteristics[2] === fixture.characteristic)
    }

    func testReadinessDrainsAllWritesThatFit() throws {
        let fixture = try WriteFixture()
        defer { fixture.close() }
        var results: [Result<Void, Error>] = []
        fixture.write(1) { results.append($0) }
        fixture.write(2) { results.append($0) }
        fixture.ready()
        XCTAssertEqual(codes(results), ["success", "success"])
        XCTAssertEqual(fixture.peripheral.writes.map { $0.0 }, [Data([1]), Data([2])])
    }

    func testPeripheralsHaveIndependentReadiness() throws {
        let first = try WriteFixture()
        defer { first.close() }
        let second = try WriteFixture()
        defer { second.close() }
        var firstResults: [Result<Void, Error>] = []
        var secondResults: [Result<Void, Error>] = []
        first.write(1) { firstResults.append($0) }
        second.write(2) { secondResults.append($0) }
        second.ready()
        XCTAssertTrue(firstResults.isEmpty)
        XCTAssertTrue(first.peripheral.writes.isEmpty)
        XCTAssertEqual(codes(secondResults), ["success"])
        first.ready()
        XCTAssertEqual(codes(firstResults), ["success"])
    }

    func testCompletionCanSubmitAnotherWrite() throws {
        let fixture = try WriteFixture()
        defer { fixture.close() }
        var results: [Result<Void, Error>] = []
        fixture.write(1) { result in
            results.append(result)
            fixture.write(2) { results.append($0) }
        }
        fixture.ready()
        XCTAssertEqual(codes(results), ["success", "success"])
        XCTAssertEqual(fixture.peripheral.writes.map { $0.0 }, [Data([1]), Data([2])])
    }

    func testDisconnectRejectsQueuedWritesBeforeALateReadinessCallback() throws {
        let fixture = try WriteFixture()
        defer { fixture.close() }
        var results: [Result<Void, Error>] = []
        fixture.write(1) { results.append($0) }
        try fixture.plugin.disconnect(deviceId: fixture.deviceId)
        XCTAssertEqual(codes(results), ["Disconnected"])
        fixture.ready()
        XCTAssertEqual(codes(results), ["Disconnected"])
        XCTAssertTrue(fixture.peripheral.writes.isEmpty)
    }

    func testNativeDisconnectRejectsAllClientsAndDoesNotReplayAfterReconnect() throws {
        let fixture = try WriteFixture()
        defer { fixture.close() }
        let peer = try fixture.addClient()
        var results: [Result<Void, Error>] = []
        fixture.write(1) { results.append($0) }
        fixture.write(2, client: peer) { results.append($0) }
        fixture.disconnectRemotely()
        XCTAssertEqual(codes(results), ["Disconnected", "Disconnected"])
        fixture.peripheral.state = .connected
        try fixture.plugin.connect(deviceId: fixture.deviceId)
        fixture.write(3) { results.append($0) }
        fixture.ready()
        XCTAssertEqual(codes(results), ["Disconnected", "Disconnected", "success"])
        XCTAssertEqual(fixture.peripheral.writes.map { $0.0 }, [Data([3])])
    }

    func testDisconnectCompletionCannotSubmitAnotherWrite() throws {
        let fixture = try WriteFixture()
        defer { fixture.close() }
        var results: [Result<Void, Error>] = []
        fixture.write(1) { result in
            results.append(result)
            fixture.write(2) { results.append($0) }
        }
        try fixture.plugin.disconnect(deviceId: fixture.deviceId)
        XCTAssertEqual(codes(results), ["Disconnected", "Disconnected"])
        fixture.ready()
        XCTAssertEqual(codes(results), ["Disconnected", "Disconnected"])
        XCTAssertTrue(fixture.peripheral.writes.isEmpty)
    }

    func testClientDisconnectPreservesTheOtherClientsQueuedWrites() throws {
        for disconnectHost in [false, true] {
            let fixture = try WriteFixture()
            defer { fixture.close() }
            let peer = try fixture.addClient()
            let departing = disconnectHost ? fixture.plugin : peer
            let remaining = disconnectHost ? peer : fixture.plugin
            var rejected: [Result<Void, Error>] = []
            var retained: [Result<Void, Error>] = []
            fixture.write(1, client: departing) { rejected.append($0) }
            fixture.write(2, client: remaining) { retained.append($0) }
            try departing.disconnect(deviceId: fixture.deviceId)
            XCTAssertEqual(codes(rejected), ["Disconnected"])
            XCTAssertTrue(retained.isEmpty)
            fixture.ready()
            XCTAssertEqual(codes(retained), ["success"])
            XCTAssertEqual(fixture.peripheral.writes.map { $0.0 }, [Data([2])])
        }
    }

    func testEngineDetachPreservesTheOtherClientsQueuedWrites() throws {
        let fixture = try WriteFixture()
        defer { fixture.close() }
        let peer = try fixture.addClient()
        var rejected: [Result<Void, Error>] = []
        var retained: [Result<Void, Error>] = []
        fixture.write(1) { rejected.append($0) }
        fixture.write(2, client: peer) { retained.append($0) }
        fixture.plugin.detachFromEngine(for: Registrar())
        XCTAssertEqual(codes(rejected), ["Disconnected"])
        fixture.ready()
        XCTAssertEqual(codes(retained), ["success"])
        XCTAssertEqual(fixture.peripheral.writes.map { $0.0 }, [Data([2])])
    }

    func testServiceInvalidationRejectsOnlyAffectedWrites() throws {
        let fixture = try WriteFixture()
        defer { fixture.close() }
        let service = CBService()
        service.uuid = CBUUID(string: "180f")
        let characteristic = CBCharacteristic()
        characteristic.uuid = CBUUID(string: "2a19")
        characteristic.properties = [.writeWithoutResponse]
        characteristic.service = service
        service.characteristics = [characteristic]
        fixture.peripheral.services?.append(service)
        var rejected: [Result<Void, Error>] = []
        var retained: [Result<Void, Error>] = []
        fixture.write(1) { rejected.append($0) }
        fixture.write(2, characteristic: characteristic) { retained.append($0) }
        fixture.peripheral.delegate?.peripheral(fixture.peripheral, didModifyServices: [fixture.service])
        XCTAssertEqual(codes(rejected), ["InvalidState"])
        XCTAssertTrue(retained.isEmpty)
        fixture.ready()
        XCTAssertEqual(codes(rejected), ["InvalidState"])
        XCTAssertEqual(codes(retained), ["success"])
        XCTAssertEqual(fixture.peripheral.writes.map { $0.0 }, [Data([2])])
    }

    func testRediscoveryCannotSubmitAnObsoleteCharacteristic() throws {
        let fixture = try WriteFixture()
        defer { fixture.close() }
        var results: [Result<Void, Error>] = []
        fixture.write(1) { results.append($0) }
        let replacement = CBCharacteristic()
        replacement.uuid = fixture.characteristic.uuid
        replacement.properties = fixture.characteristic.properties
        replacement.service = fixture.service
        fixture.service.characteristics = [replacement]
        fixture.write(2, characteristic: replacement) { results.append($0) }
        fixture.ready()
        XCTAssertEqual(codes(results), ["InvalidState", "success"])
        XCTAssertEqual(fixture.peripheral.writes.map { $0.0 }, [Data([2])])
        XCTAssertTrue(fixture.peripheral.characteristics[0] === replacement)
    }

    func testDisconnectedPeripheralRejectsNewWrites() throws {
        let fixture = try WriteFixture()
        defer { fixture.close() }
        fixture.peripheral.state = .disconnected
        var results: [Result<Void, Error>] = []
        fixture.write(1) { results.append($0) }
        fixture.ready()
        XCTAssertEqual(codes(results), ["Disconnected"])
        XCTAssertTrue(fixture.peripheral.writes.isEmpty)
    }
}

final class NativeBoundaryTests: XCTestCase {
    private let error = NSError(domain: "test", code: 42, userInfo: [NSLocalizedDescriptionKey: "radio failure"])

    func testManufacturerRange() throws {
        let f = try WriteFixture()
        defer { f.close() }
        func scan(_ id: Int64) throws {
            try f.plugin.startScan(
                serviceUuids: nil, manufacturerData: [id: FlutterStandardTypedData(bytes: Data())],
                rssi: nil, options: nil
            )
        }
        for id: Int64 in [-1, 65536] { XCTAssertThrowsError(try scan(id)) }
        for id: Int64 in [0, 65535] {
            try scan(id)
            try f.plugin.stopScan()
        }
    }

    func testPsmRange() throws {
        let f = try WriteFixture()
        defer { f.close() }
        for psm: Int64 in [0, 65535] {
            try f.plugin.openL2cap(deviceId: f.deviceId, psm: psm)
        }
        for psm: Int64 in [-1, 65536] {
            XCTAssertThrowsError(try f.plugin.openL2cap(deviceId: f.deviceId, psm: psm))
        }
    }

    func testMultipleManufacturersRejected() throws {
        let f = try WriteFixture()
        defer { f.close() }
        let payload = FlutterStandardTypedData(bytes: Data([1]))
        XCTAssertThrowsError(try f.plugin.startScan(
            serviceUuids: nil, manufacturerData: [1: payload, 2: payload], rssi: nil, options: nil
        ))
    }

    func testNoncanonicalIdRejected() throws {
        let f = try WriteFixture()
        defer { f.close() }
        let peripheral = CBPeripheral()
        let id = "abcdef00-0000-0000-0000-000000000000"
        peripheral.identifier = try XCTUnwrap(UUID(uuidString: id))
        CBCentralManager.testPeripherals.append(peripheral)
        defer { CBCentralManager.testPeripherals.removeAll { $0 === peripheral } }
        XCTAssertThrowsError(try f.plugin.connect(deviceId: id))
    }

    func testAsyncAccessoryRegistrationUsesEventQueue() async throws {
        let f = try WriteFixture()
        let key = DispatchSpecificKey<Bool>()
        DispatchQueue.main.setSpecific(key: key, value: true)
        defer {
            DispatchQueue.main.setSpecific(key: key, value: nil)
            ASAccessorySession.onActivate = nil
            f.close()
        }
        ASAccessorySession.onActivate = {
            XCTAssertEqual(DispatchQueue.getSpecific(key: key), true)
            let event = ASAccessoryEvent()
            event.eventType = .activated
            ASAccessorySession.testHandler?(event)
        }
        _ = try await f.plugin.getAppleAccessories()
    }

    func testInvalidationBeforeWaiterRegistrationFailsImmediately() throws {
        let f = try WriteFixture()
        defer {
            ASAccessorySession.onActivate = nil
            f.close()
        }
        ASAccessorySession.onActivate = {
            let event = ASAccessoryEvent()
            event.eventType = .invalidated
            ASAccessorySession.testHandler?(event)
        }
        var failed = false
        f.plugin.getAppleAccessories { result in
            if case .failure = result { failed = true }
        }
        XCTAssertTrue(failed)
    }

    func testInvalidatedSessionAllowsRetry() throws {
        let f = try WriteFixture()
        defer { f.close() }
        var results: [Bool] = []
        func request() {
            f.plugin.getAppleAccessories { result in results.append((try? result.get()) != nil) }
        }
        request()
        let event = ASAccessoryEvent()
        event.eventType = .invalidated
        let first = try XCTUnwrap(ASAccessorySession.testHandler)
        ASAccessorySession.testHandler = nil
        first(event)
        request()
        event.eventType = .activated
        try XCTUnwrap(ASAccessorySession.testHandler)(event)
        XCTAssertEqual(results, [false, true])
    }

    func testL2capOpenError() throws {
        let f = try WriteFixture()
        defer { f.close() }
        let registrar = Registrar()
        QuickBlueDarwinPlugin.register(with: registrar)
        let client = try XCTUnwrap(registrar.plugin)
        f.clients.append(client)
        try client.connect(deviceId: f.deviceId)
        let handler = try XCTUnwrap(registrar.channel.l2cap)
        var events: [PlatformL2CapSocketEvent] = []
        XCTAssertNil(handler.onListen(withArguments: nil) { event in
            if let event = event as? PlatformL2CapSocketEvent { events.append(event) }
        })
        try client.openL2cap(deviceId: f.deviceId, psm: 128)
        f.plugin.peripheral(f.peripheral, didOpen: nil, error: error)
        XCTAssertEqual(events.map(\.deviceId), [f.deviceId])
        XCTAssertEqual(events.first?.error, "radio failure")
        XCTAssertNoThrow(try client.closeL2cap(deviceId: f.deviceId))
    }

    func testCharacteristicCallbacksStayWithTheirService() throws {
        let f = try WriteFixture()
        defer { f.close() }
        let other = CBService()
        other.uuid = CBUUID(string: "180f")
        let b = CBCharacteristic()
        b.uuid = f.characteristic.uuid
        b.service = other
        b.value = Data([2])
        other.characteristics = [b]
        f.peripheral.services = [f.service, other]
        var reads: [Data?] = []
        f.plugin.readValue(deviceId: f.deviceId, service: f.service.uuid.uuidStr, characteristic: b.uuid.uuidStr) {
            reads.append(try? $0.get().data)
        }
        var writes = 0
        f.plugin.writeValue(
            deviceId: f.deviceId, service: f.service.uuid.uuidStr, characteristic: b.uuid.uuidStr,
            value: FlutterStandardTypedData(bytes: Data([1])), bleOutputProperty: .withResponse
        ) { _ in writes += 1 }
        f.plugin.peripheral(f.peripheral, didUpdateValueFor: b, error: nil)
        f.plugin.peripheral(f.peripheral, didWriteValueFor: b, error: nil)
        XCTAssertTrue(reads.isEmpty)
        XCTAssertEqual(writes, 0)
        f.characteristic.value = Data([1])
        f.plugin.peripheral(f.peripheral, didUpdateValueFor: f.characteristic, error: nil)
        f.plugin.peripheral(f.peripheral, didWriteValueFor: f.characteristic, error: nil)
        XCTAssertEqual(reads, [Data([1])])
        XCTAssertEqual(writes, 1)
    }

    func testDiscoveryErrors() throws {
        let f = try WriteFixture()
        defer { f.close() }
        for serviceError in [true, false] {
            let event = expectation(description: "discovery result")
            f.messenger.serviceMessage = event
            try f.plugin.discoverServices(deviceId: f.deviceId)
            f.plugin.peripheral(f.peripheral, didDiscoverServices: serviceError ? error : nil)
            if !serviceError {
                f.plugin.peripheral(f.peripheral, didDiscoverCharacteristicsFor: f.service, error: error)
            }
            wait(for: [event], timeout: 2)
            XCTAssertEqual(f.messenger.serviceMessages.map(\.0), ["onServiceDiscoveryFailed"])
            XCTAssertEqual(f.messenger.serviceMessages.first?.1 as? [String], [f.deviceId, "radio failure"])
            f.messenger.serviceMessages.removeAll()
        }
    }

    func testDuplicateServiceInstances() throws {
        let f = try WriteFixture()
        defer { f.close() }
        let second = CBService()
        second.uuid = f.service.uuid
        f.peripheral.services = [f.service, second]
        let events = expectation(description: "two services and one terminal result")
        events.expectedFulfillmentCount = 3
        f.messenger.serviceMessage = events
        try f.plugin.discoverServices(deviceId: f.deviceId)
        f.plugin.peripheral(f.peripheral, didDiscoverServices: nil)
        f.plugin.peripheral(f.peripheral, didDiscoverCharacteristicsFor: f.service, error: nil)
        f.plugin.peripheral(f.peripheral, didDiscoverCharacteristicsFor: second, error: nil)
        wait(for: [events], timeout: 2)
        XCTAssertEqual(f.messenger.serviceMessages.map(\.0), [
            "onServiceDiscovered", "onServiceDiscovered", "onServiceDiscoveryComplete",
        ])
    }
}
