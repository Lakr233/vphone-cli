import Foundation
import VPhoneCoreKit

/// Records what the backend sends and exposes the callbacks it was started with.
@MainActor
final class FakeUSBHCITransport: VPhoneUSBHCITransport {
    var commands: [Data] = []
    var acl: [Data] = []
    var received: (@MainActor (VPhoneUSBHCIEndpoint, Data) -> Void)?
    var failed: (@MainActor (String) -> Void)?
    var starts = 0
    var isClosed = false
    var startError: Error?

    func start(received: @escaping @MainActor (VPhoneUSBHCIEndpoint, Data) -> Void, failed: @escaping @MainActor (String) -> Void) throws {
        starts += 1
        if let startError { throw startError }
        self.received = received
        self.failed = failed
    }

    func sendCommand(_ command: Data) { commands.append(command) }
    func sendACL(_ acl: Data) { self.acl.append(acl) }
    func close() { isClosed = true }
}

struct FakeFailure: Error, CustomStringConvertible {
    let description: String
}

// MARK: - Output

/// stdout goes to a file, so the backend's printed lines can be checked.
let outputURL = FileManager.default.temporaryDirectory
    .appendingPathComponent("usb-hci-tests-\(getpid()).out")

func redirectOutput() {
    let fd = open(outputURL.path, O_WRONLY | O_CREAT | O_TRUNC, 0o600)
    precondition(fd >= 0 && dup2(fd, STDOUT_FILENO) >= 0)
    close(fd)
}

/// Lines printed since the last call.
@MainActor var outputOffset = 0
@MainActor func takeLines() -> [String] {
    fflush(stdout)
    let data = (try? Data(contentsOf: outputURL)) ?? Data()
    let text = String(decoding: data.dropFirst(outputOffset), as: UTF8.self)
    outputOffset = data.count
    return text.split(separator: "\n").map(String.init)
}

func log(_ text: String) {
    FileHandle.standardError.write(Data((text + "\n").utf8))
}

func fail(_ text: String) -> Never {
    log("FAIL \(text)")
    exit(1)
}

func expect(_ condition: Bool, _ name: String) {
    guard condition else { fail(name) }
    log("ok   \(name)")
}

// MARK: - Fixture

/// A backend on a fake, with every delivery and close it reports.
@MainActor
final class Fixture {
    var fakes: [FakeUSBHCITransport] = [FakeUSBHCITransport()]
    var reopens = 0
    var reopenError: Error?
    var delivered: [VPhoneH4Packet] = []
    var closedCalls = 0
    var backend: VPhoneUSBHCIBackend!

    init() {
        backend = VPhoneUSBHCIBackend(transport: fakes[0], reopen: { [unowned self] in
            reopens += 1
            if let reopenError { throw reopenError }
            let fake = FakeUSBHCITransport()
            fakes.append(fake)
            return fake
        })
    }

    var fake: FakeUSBHCITransport { fakes[fakes.count - 1] }

    func start() throws {
        try backend.start(
            deliver: { [unowned self] in delivered.append($0) },
            closed: { [unowned self] in closedCalls += 1 },
        )
    }
}

func packet(_ bytes: [UInt8]) -> VPhoneH4Packet {
    VPhoneH4Packet(Data(bytes))
}

// MARK: - Tests

@main
enum USBHCITests {
    @MainActor
    static func main() throws {
        redirectOutput()
        defer { try? FileManager.default.removeItem(at: outputURL) }

        try testSend()
        try testSCODrop()
        try testReassembly()
        try testRemovalAndReopen()
        try testReopenThrows()
        try testTransportStartThrows()
        try testStop()
        try testRepeatStart()
        log("all USB HCI backend tests passed")
    }

    @MainActor
    static func testSend() throws {
        let fixture = Fixture()
        try fixture.start()
        fixture.backend.send(packet([0x01, 0x03, 0x0c, 0x00]))
        fixture.backend.send(packet([0x02, 0x01, 0x00, 0x01, 0x00, 0xff]))
        fixture.backend.send(packet([0x04, 0x0e, 0x04, 0x01, 0x03, 0x0c, 0x00]))
        expect(fixture.fake.commands == [Data([0x03, 0x0c, 0x00])], "a command reaches the control queue without its indicator")
        expect(fixture.fake.acl == [Data([0x01, 0x00, 0x01, 0x00, 0xff])], "an ACL packet reaches bulk OUT without its indicator")
        expect(fixture.fake.commands.count + fixture.fake.acl.count == 2, "an event packet is dropped")
    }

    @MainActor
    static func testSCODrop() throws {
        let fixture = Fixture()
        let sco = packet([0x03, 0x01, 0x00, 0x01, 0xff])
        _ = takeLines()
        for _ in 0 ..< 2 {
            try fixture.start()
            fixture.backend.send(sco)
            fixture.backend.send(sco)
            expect(takeLines() == ["[bluetooth-hci] USB does not carry SCO; dropping audio packets"],
                   "USB logs the first discarded SCO packet once per guest stream")
            fixture.backend.stop()
        }
        expect(fixture.fake.commands.isEmpty && fixture.fake.acl.isEmpty && !fixture.fake.isClosed,
               "discarding SCO leaves the USB pipes empty and the dongle open")
    }

    @MainActor
    static func testRepeatStart() throws {
        let fixture = Fixture()
        try fixture.start()
        fixture.backend.stop()
        try fixture.start()
        try fixture.start()
        expect(fixture.fake.starts == 1 && fixture.reopens == 0,
               "repeat starts on one open transport start its reads once")
        let received = try require(fixture.fake.received)
        received(.interrupt, Data([0x0e, 0x04, 0x01, 0x03, 0x0c, 0x00]))
        expect(fixture.delivered.count == 1, "a repeat start delivers through the latest stream once")
    }

    @MainActor
    static func testReassembly() throws {
        let fixture = Fixture()
        try fixture.start()
        let received = try require(fixture.fake.received)
        received(.interrupt, Data([0x0e, 0x04, 0x01]))
        received(.interrupt, Data([0x03, 0x0c, 0x00]))
        expect(fixture.delivered == [packet([0x04, 0x0e, 0x04, 0x01, 0x03, 0x0c, 0x00])],
               "an event split over two interrupt transfers is delivered once")
        fixture.delivered = []
        received(.bulk, Data([0x01, 0x20, 0x01, 0x00, 0xaa, 0x01, 0x20, 0x02, 0x00, 0xbb, 0xcc]))
        expect(fixture.delivered == [packet([0x02, 0x01, 0x20, 0x01, 0x00, 0xaa]), packet([0x02, 0x01, 0x20, 0x02, 0x00, 0xbb, 0xcc])],
               "two ACL packets in one bulk transfer are delivered as two")
    }

    @MainActor
    static func testRemovalAndReopen() throws {
        let fixture = Fixture()
        try fixture.start()
        _ = takeLines()
        let first = fixture.fake
        try require(first.failed)("device terminated")
        let lines = takeLines()
        expect(lines == ["[bluetooth-hci] dongle removed: device terminated; Bluetooth stopped"], "a failure prints the removed line once")
        expect(first.isClosed && fixture.closedCalls == 1, "a failure closes the transport and calls closed once")
        fixture.backend.send(packet([0x01, 0x03, 0x0c, 0x00]))
        expect(first.commands.isEmpty, "a packet sent after the failure is dropped")

        try fixture.start()
        expect(fixture.reopens == 1 && takeLines() == ["[bluetooth-hci] dongle reopened"],
               "the next start reopens once and prints the reopened line")
        fixture.backend.send(packet([0x01, 0x03, 0x0c, 0x00]))
        expect(fixture.fake !== first && fixture.fake.commands == [Data([0x03, 0x0c, 0x00])], "the reopened dongle carries commands")
    }

    @MainActor
    static func testReopenThrows() throws {
        let fixture = Fixture()
        try fixture.start()
        try require(fixture.fake.failed)("IOReturn 0xe00002ed")
        fixture.reopenError = FakeFailure(description: "claimed by other-vm")
        var threw = false
        do { try fixture.start() } catch { threw = "\(error)" == "claimed by other-vm" }
        expect(threw && fixture.reopens == 1, "a reopen that throws makes start throw")
        _ = takeLines()
    }

    @MainActor
    static func testTransportStartThrows() throws {
        let fixture = Fixture()
        let first = fixture.fake
        first.startError = FakeFailure(description: "pipe failed")
        var threw = false
        do { try fixture.start() } catch { threw = true }
        expect(threw && first.isClosed, "a transport start that throws closes the transport and throws")
        try fixture.start()
        expect(fixture.reopens == 1 && fixture.fakes.count == 2 && fixture.fake.starts == 1,
               "the next start reopens once and starts the new transport once")
        _ = takeLines()
    }

    @MainActor
    static func testStop() throws {
        let fixture = Fixture()
        try fixture.start()
        let received = try require(fixture.fake.received)
        fixture.backend.stop()
        received(.interrupt, Data([0x0e, 0x04, 0x01, 0x03, 0x0c, 0x00]))
        expect(fixture.delivered.isEmpty, "after stop a delivery does not reach the old deliver")
    }

    static func require<T>(_ value: T?) throws -> T {
        guard let value else { fail("missing value") }
        return value
    }
}
