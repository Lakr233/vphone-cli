import CryptoKit
import Foundation
import VPhoneCoreKit

/// The server only names `connection.fileDescriptor` and `connection.close()`;
/// the real stream is a VSOCK connection, so a socketpair end stands in.
final class StandInConnection: @unchecked Sendable {
    let fileDescriptor: Int32

    init(fileDescriptor: Int32) {
        self.fileDescriptor = fileDescriptor
    }

    private var isClosed = false

    func close() {
        guard !isClosed else { fail("stream closed twice") }
        isClosed = true
        Darwin.close(fileDescriptor)
    }
}

struct VPhoneGuestStream: @unchecked Sendable {
    let connection: StandInConnection
}

/// The test's end of one stand-in stream, playing vphoned.
@MainActor
final class Peer {
    let fd: Int32
    var received = Data()

    init(fd: Int32) {
        self.fd = fd
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
    }

    /// Reads what is available; false once the server closed its end.
    @discardableResult
    func pump() -> Bool {
        var bytes = [UInt8](repeating: 0, count: 65536)
        while true {
            let count = read(fd, &bytes, bytes.count)
            if count > 0 {
                received.append(contentsOf: bytes[0 ..< count])
            } else if count == 0 {
                return false
            } else {
                return errno == EAGAIN || errno == EINTR
            }
        }
    }

    func write(_ data: Data) {
        let written = data.withUnsafeBytes { Darwin.write(fd, $0.baseAddress, $0.count) }
        precondition(written == data.count)
    }

    /// The 101 head answering the upgrade request the server sent.
    func upgradeReply() async -> Data {
        await waitFor("upgrade request") { [self] in
            pump()
            return received.range(of: Data("\r\n\r\n".utf8)) != nil
        }
        let request = String(decoding: received, as: UTF8.self)
        guard request.hasPrefix("GET /v1/bluetooth-hci HTTP/1.1\r\n"), request.contains("\r\nHost: vphoned\r\n"),
              let line = request.components(separatedBy: "\r\n").first(where: { $0.hasPrefix("Sec-WebSocket-Key: ") })
        else { fail("bad upgrade request \(request.debugDescription)") }
        let key = String(line.dropFirst("Sec-WebSocket-Key: ".count))
        let accept = Data(Insecure.SHA1.hash(data: Data((key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11").utf8)))
            .base64EncodedString()
        received = Data()
        return Data("""
        HTTP/1.1 101 Switching Protocols\r
        Upgrade: websocket\r
        Connection: Upgrade\r
        Sec-WebSocket-Accept: \(accept)\r
        \r

        """.utf8)
    }

    func waitForEOF() async {
        await waitFor("server to close the stream") { [self] in !pump() }
    }
}

/// The payloads of the masked client frames in `data`, each under 126 bytes; nil if any frame is
/// not a final binary frame.
func clientBinaryPayloads(_ data: Data) -> [Data]? {
    var bytes = [UInt8](data)
    var payloads: [Data] = []
    while !bytes.isEmpty {
        guard bytes.count >= 6, bytes[0] == 0x82, bytes[1] & 0x80 != 0, bytes[1] & 0x7F < 126 else { return nil }
        let count = Int(bytes[1] & 0x7F)
        guard bytes.count >= 6 + count else { return nil }
        let mask = Array(bytes[2 ..< 6])
        payloads.append(Data((0 ..< count).map { bytes[6 + $0] ^ mask[$0 % 4] }))
        bytes.removeFirst(6 + count)
    }
    return payloads
}

/// An unmasked server frame.
func serverFrame(opcode: UInt8, fin: Bool = true, _ payload: [UInt8]) -> Data {
    Data([(fin ? 0x80 : 0) | opcode, UInt8(payload.count)] + payload)
}

let hciReset: [UInt8] = [0x01, 0x03, 0x0C, 0x00]
/// Command Complete for Reset.
let resetComplete: [UInt8] = [0x04, 0x0E, 0x04, 0x01, 0x03, 0x0C, 0x00]

// MARK: - Backend

/// Records the packets the server sends, delivers packets on demand, and can throw from `start`.
@MainActor
final class FakeHCIBackend: VPhoneHCIBackend {
    var sent: [VPhoneH4Packet] = []
    var startError: Error?
    var closesDuringStart = false
    /// Packets delivered, on the main queue, for each sent packet: a successful Command Complete
    /// for each command.
    var replies: (VPhoneH4Packet) -> [VPhoneH4Packet] = { packet in
        let bytes = [UInt8](packet.bytes)
        guard packet.kind == .command, bytes.count >= 3 else { return [] }
        return [VPhoneH4Packet(Data([0x04, 0x0E, 0x04, 0x01, bytes[1], bytes[2], 0x00]))]
    }
    private var deliver: (@MainActor (VPhoneH4Packet) -> Void)?
    private var closed: (@MainActor () -> Void)?

    struct StartFailed: Error {}

    func start(deliver: @escaping @MainActor (VPhoneH4Packet) -> Void, closed: @escaping @MainActor () -> Void) throws {
        if let startError { throw startError }
        self.deliver = deliver
        self.closed = closed
        if closesDuringStart { closeNow() }
    }

    func send(_ packet: VPhoneH4Packet) {
        sent.append(packet)
        for reply in replies(packet) {
            DispatchQueue.main.async { MainActor.assumeIsolated { self.deliver?(reply) } }
        }
    }

    func stop() {
        deliver = nil
        closed = nil
    }

    func close() {
        stop()
    }

    func deliverNow(_ bytes: [UInt8]) {
        deliver?(VPhoneH4Packet(Data(bytes)))
    }

    func closeNow() {
        let closed = closed
        stop()
        closed?()
    }
}

// MARK: - Output

/// stdout goes to a file, so the server's printed lines can be checked.
let outputURL = FileManager.default.temporaryDirectory
    .appendingPathComponent("hci-server-tests-\(getpid()).out")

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

@MainActor
func waitFor(_ what: String, _ condition: () -> Bool) async {
    for _ in 0 ..< 300 {
        if condition() { return }
        try? await Task.sleep(for: .milliseconds(10))
    }
    fail("timed out waiting for \(what)")
}

/// Lets queued main-queue work run.
func settle() async {
    try? await Task.sleep(for: .milliseconds(100))
}

// MARK: - Fixture

@MainActor
final class Fixture {
    let directory: URL
    var peers: [Peer] = []
    var opened = 0
    var server: VPhoneBluetoothHCIServer!
    let backend = FakeHCIBackend()
    /// The lines creating the server printed.
    var startLines: [String] = []

    /// With `capture`, the test creates the writer, as boot selection does, and
    /// passes it to the server; otherwise the server gets `nil`.
    init(capture: Bool = true, configure: (FakeHCIBackend) -> Void = { _ in }) throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("hci-server-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        configure(backend)
        let writer = capture
            ? try VPhoneBTSnoopWriter(url: directory.appendingPathComponent(VPhoneBluetoothHCIServer.captureFileName))
            : nil
        _ = takeLines()
        server = VPhoneBluetoothHCIServer(capture: writer, openStream: { [unowned self] in
            self.open()
        }, backend: backend)
        startLines = takeLines()
    }

    var captureURL: URL {
        directory.appendingPathComponent(VPhoneBluetoothHCIServer.captureFileName)
    }

    private func open() -> VPhoneGuestStream {
        var pair: [Int32] = [0, 0]
        precondition(socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0)
        opened += 1
        peers.append(Peer(fd: pair[1]))
        return VPhoneGuestStream(connection: StandInConnection(fileDescriptor: pair[0]))
    }

    func peer(_ index: Int) async -> Peer {
        await waitFor("stream \(index + 1)") { peers.count > index }
        return peers[index]
    }

    var capture: Data {
        (try? Data(contentsOf: captureURL)) ?? Data()
    }

    func finish() {
        server.stop()
        for peer in peers { close(peer.fd) }
        try? FileManager.default.removeItem(at: directory)
    }
}

// MARK: - Tests

@main
enum HCIServerTests {
    @MainActor
    static func main() async throws {
        if CommandLine.arguments.dropFirst() == ["--list-serial"] {
            for port in VPhoneBluetoothSerialPort.present() { print(port.product, port.path, port.identity) }
            return
        }
        if CommandLine.arguments.count == 2 {
            try await testSerialController(path: CommandLine.arguments[1])
            return
        }
        redirectOutput()
        defer { try? FileManager.default.removeItem(at: outputURL) }

        testDecoder()
        testControllerPreference()
        expect((0 ... 4).map { VPhoneHCIReconnect.waitSeconds(attempt: $0) } == [1, 2, 4, 5, 5],
               "reconnect waits 1, 2, 4, 5, 5")
        try await testConnected(splitHead: false)
        try await testConnected(splitHead: true)
        try await testUpgradeThenClose()
        try await testOneStream()
        try await testRefusedUpgradeReconnects()
        try await testDropAfterConnectedReconnects()
        try await testPingAnswered()
        try await testWriteOverflowCloses()
        try await testCaptureOff()
        try await testControllerAddress()
        try await testBackendRoundTrip()
        try await testSplitACLAndRSSI()
        try await testAllFeaturesTranslated()
        try await testUnsupportedCommandAnswered()
        try await testEventMaskPage2Answered()
        try await testFlowControlRejectionTolerated()
        try await testBackendStartThrows()
        try await testBackendClosed()
        try await testClosedDuringStart()
        testTCPEndpoint()
        try await testTCPBackend()
        await testTCPRefused()
        await testTCPDisconnectWhileConnecting()
        await testTCPStopWhileConnecting()
        await testTCPConnectTimeout()
        try await testTCPSCORelay()
        log("all HCI server tests passed")
    }

    @MainActor
    static func testControllerPreference() {
        let suite = "vphone-test-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let first = VPhoneBluetoothPreference(machine: "first", defaults: defaults)
        let second = VPhoneBluetoothPreference(machine: "second", defaults: defaults)
        let port = VPhoneBluetoothSerialPort(path: "/dev/cu.usbserial-0001", product: "CP2102", identity: "bridge1")
        let other = VPhoneBluetoothSerialPort(path: port.path, product: port.product, identity: "bridge2")
        expect(first.resolve(in: [port]) == nil, "a lone USB UART is never opened by default")
        first.save(port)
        let nextBoot = VPhoneBluetoothPreference(machine: "first", defaults: defaults)
        expect(nextBoot.resolve(in: [other, port]) == port && second.selected == nil, "serial choice persists for just one VM")
        expect(nextBoot.resolve(in: [other]) == nil && nextBoot.resolve(in: []) == nil, "a missing bridge is not replaced by a reused device path")
        nextBoot.save(nil)
        expect(first.selected == nil, "USB automatic clears the serial choice")
    }

    /// Optional hardware test. Play the guest over a socketpair and use the
    /// production server, packet stage and serial backend with the real board.
    @MainActor
    static func testSerialController(path: String) async throws {
        let backend = try VPhoneSerialHCIBackend(path: path)
        var peers: [Peer] = []
        let server = VPhoneBluetoothHCIServer(capture: nil, openStream: {
            var pair: [Int32] = [0, 0]
            precondition(socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0)
            peers.append(Peer(fd: pair[1]))
            return VPhoneGuestStream(connection: StandInConnection(fileDescriptor: pair[0]))
        }, backend: backend)
        defer {
            server.stop()
            for peer in peers { close(peer.fd) }
        }
        for index in 0 ..< 2 {
            server.guestDidConnect()
            await waitFor("guest stream") { peers.count > index }
            let peer = peers[index]
            peer.write(await peer.upgradeReply())
            // Exercise the compatibility stage with the documented guest LE
            // mask, buffer negotiation and optional commands as well as reads.
            let commands: [(UInt16, [UInt8])] = [
                (0x0c03, []), (0x1001, []), (0x1002, []), (0x1003, []), (0x2003, []),
                (0x0c63, Array(repeating: 0, count: 8)),
                (0x2001, [0x7f, 0xfa, 0x86, 0x3f, 0xff, 0xfb, 0x8f, 0x80]),
                (0x2002, []), (0x201c, []), (0x200f, []), (0x1005, []),
                (0x0c33, [0xfd, 0x03, 0, 10, 0, 0, 0]), (0x0c31, [1]), (0x0c5b, [1]),
                (0x0c03, []),
            ]
            for (opcode, parameters) in commands {
                let low = UInt8(truncatingIfNeeded: opcode), high = UInt8(opcode >> 8)
                let name = String(format: "HCI 0x%04x", opcode)
                peer.write(serverFrame(opcode: 2, [1, low, high, UInt8(parameters.count)] + parameters))
                await waitFor(name) {
                    peer.pump()
                    return clientBinaryPayloads(peer.received)?.isEmpty == false
                }
                let reply = clientBinaryPayloads(peer.received)![0]
                expect(reply.count >= 7 && reply[0] == 4 && reply[1] == 14 &&
                    reply[4] == low && reply[5] == high && reply[6] == 0, "\(name) Command Complete")
                if opcode == 0x1003 {
                    expect(reply.count == 15 && reply[11] & 0x60 == 0x40, "BR/EDR and LE supported")
                }
                peer.received.removeAll()
            }
            server.guestDidDisconnect()
            await peer.waitForEOF()
        }
    }

    static func testDecoder() {
        var decoder = VPhoneGuestWebSocketDecoder()
        let first = try? decoder.feed(serverFrame(opcode: 0x2, fin: false, [0x01, 0x03]))
        let second = try? decoder.feed(serverFrame(opcode: 0x0, [0x0C, 0x00]).prefix(3))
        let third = try? decoder.feed(serverFrame(opcode: 0x0, [0x0C, 0x00]).dropFirst(3))
        expect(first == [] && second == [] && third == [.binary(Data(hciReset))],
               "decoder reassembles a fragmented binary message")

        var ping = VPhoneGuestWebSocketDecoder()
        expect((try? ping.feed(serverFrame(opcode: 0x9, [0xAB, 0xCD]))) == [.pong(Data([0xAB, 0xCD]))],
               "a ping frame yields an event carrying its payload")

        var text = VPhoneGuestWebSocketDecoder()
        expect((try? text.feed(serverFrame(opcode: 0x1, Array("hi".utf8)))) == nil, "a text frame throws")

        var reserved = VPhoneGuestWebSocketDecoder()
        expect(throwsFailure(&reserved, Data([0xC2, 0x00]), .reservedBits), "reserved bits throw")

        var large = VPhoneGuestWebSocketDecoder()
        let tooBig = UInt64(VPhoneGuestWebSocketDecoder.maximumMessage + 1)
        let head = Data([0x82, 127] + (0 ..< 8).map { UInt8(truncatingIfNeeded: tooBig >> UInt64(56 - 8 * $0)) })
        expect(throwsFailure(&large, head, .messageTooLarge), "a message over 1 MiB throws")
    }

    static func throwsFailure(
        _ decoder: inout VPhoneGuestWebSocketDecoder, _ bytes: Data, _ expected: VPhoneGuestWebSocketDecoder.Failure,
    ) -> Bool {
        do { _ = try decoder.feed(bytes) } catch { return (error as? VPhoneGuestWebSocketDecoder.Failure) == expected }
        return false
    }

    @MainActor
    static func testConnected(splitHead: Bool) async throws {
        let fixture = try Fixture()
        fixture.server.guestDidConnect()
        let peer = await fixture.peer(0)
        let head = await peer.upgradeReply()
        let frame = serverFrame(opcode: 0x2, hciReset)
        if splitHead {
            peer.write(head.prefix(10))
            await settle()
            peer.write(head.dropFirst(10) + frame)
        } else {
            peer.write(head + frame)
        }
        await waitFor("connected line") { takeLines().contains("[bluetooth-hci] guest connected") }
        await waitFor("reply frame") { peer.pump(); return peer.received.count > 0 }
        let capture = fixture.capture
        // Command Complete for Reset: the controller's reply record.
        let resetReply = Data(resetComplete)
        expect(capture.count > 16 && capture.range(of: Data(hciReset)) != nil && capture.range(of: resetReply) != nil,
               splitHead ? "head split over two writes connects and records" : "101 and a frame in one write connects and records")
        fixture.finish()
    }

    @MainActor
    static func testCaptureOff() async throws {
        let fixture = try Fixture(capture: false)
        expect(!FileManager.default.fileExists(atPath: fixture.captureURL.path)
            && !fixture.startLines.contains { $0.hasPrefix("[bluetooth-hci] capture") },
            "capture off: no capture file and no capture line")
        fixture.finish()
    }

    @MainActor
    static func testControllerAddress() async throws {
        let fixture = try Fixture(capture: false)
        var addresses = [Data]()
        fixture.server.onControllerAddress = { addresses.append($0) }
        fixture.server.guestDidConnect()
        let peer = await fixture.peer(0)
        peer.write(await peer.upgradeReply())
        await settle()
        let first: [UInt8] = [4, 14, 10, 1, 9, 16, 0, 6, 5, 4, 3, 2, 1]
        let next = Array(first.dropLast()) + [9]
        for packet in [first, first, next] { fixture.backend.deliverNow(packet) }
        await waitFor("three BD_ADDR replies") {
            peer.pump()
            return clientBinaryPayloads(peer.received)?.count == 3
        }
        expect(addresses == [Data([1, 2, 3, 4, 5, 6]), Data([9, 2, 3, 4, 5, 6])]
            && clientBinaryPayloads(peer.received) == [Data(first), Data(first), Data(next)],
            "notify only on address changes and forward every Read BD_ADDR reply unchanged")
        fixture.finish()
    }

    @MainActor
    static func testBackendRoundTrip() async throws {
        let fixture = try Fixture { $0.replies = { _ in [] } }
        fixture.server.guestDidConnect()
        let peer = await fixture.peer(0)
        peer.write(await peer.upgradeReply() + serverFrame(opcode: 0x2, hciReset))
        await waitFor("sent reset") { fixture.backend.sent.count == 1 }
        let sent = fixture.backend.sent == [VPhoneH4Packet(Data(hciReset))]
        fixture.backend.deliverNow(resetComplete)
        await waitFor("reply frame") { peer.pump(); return peer.received.count >= 13 }
        await settle()
        peer.pump()
        expect(sent && clientBinaryPayloads(peer.received) == [Data(resetComplete)],
               "a guest reset reaches the backend and a delivered reply reaches the peer as one binary frame")
        fixture.finish()
    }

    /// The bridge can exhaust its credit partway through a masked ACL frame.
    /// A guest command must still reach the controller, and its reply must
    /// follow the rest of the ACL on the same stream.
    @MainActor
    static func testSplitACLAndRSSI() async throws {
        let fixture = try Fixture(capture: false) { $0.replies = { _ in [] } }
        defer { fixture.finish() }
        fixture.server.guestDidConnect()
        let peer = await fixture.peer(0)
        peer.write(await peer.upgradeReply() + serverFrame(opcode: 0x2, hciReset))
        await waitFor("sent reset") { fixture.backend.sent.count == 1 }

        let acl: [UInt8] = [0x02, 0x01, 0x20, 76, 0] + Array(repeating: 7, count: 76)
        fixture.backend.deliverNow(acl)
        var prefix = [UInt8](repeating: 0, count: 50)
        guard read(peer.fd, &prefix, 50) == 50 else { fail("missing ACL prefix") }
        let rssi: [UInt8] = [0x01, 0x05, 0x14, 2, 1, 2]
        peer.write(serverFrame(opcode: 0x2, rssi))
        await waitFor("Read RSSI during partial read") { fixture.backend.sent.last?.bytes == Data(rssi) }
        let complete: [UInt8] = [0x04, 0x0E, 7, 1, 0x05, 0x14, 0, 1, 2, 0xD0]
        fixture.backend.deliverNow(complete)
        await waitFor("ACL tail and RSSI reply") { peer.pump(); return peer.received.count >= 53 }
        expect(fixture.opened == 1 && clientBinaryPayloads(Data(prefix) + peer.received) == [Data(acl), Data(complete)],
               "a partial ACL read preserves the ACL tail and Read RSSI completion in order")
    }

    @MainActor
    static func testAllFeaturesTranslated() async throws {
        let fixture = try Fixture { $0.replies = { _ in [] } }
        fixture.server.guestDidConnect()
        let peer = await fixture.peer(0)
        peer.write(await peer.upgradeReply() + serverFrame(opcode: 0x2, [0x01, 0x87, 0x20, 0x00]))
        await waitFor("sent command") { fixture.backend.sent.count == 1 }
        expect(fixture.backend.sent == [VPhoneH4Packet(Data([0x01, 0x03, 0x20, 0x00]))],
               "a guest 0x2087 reaches the backend as 0x2003")
        fixture.finish()
    }

    @MainActor
    static func testUnsupportedCommandAnswered() async throws {
        let fixture = try Fixture { $0.replies = { _ in [] } }
        fixture.server.guestDidConnect()
        let peer = await fixture.peer(0)
        peer.write(await peer.upgradeReply())
        // Read Local Supported Commands with octet 18 = 0x83: bit 3 (0x0c5b) clear; octet 22 bit 2 (0x0c63) set.
        let commandsReply = [0x04, 0x0e, 0x44, 0x01, 0x02, 0x10, 0x00] + [UInt8](repeating: 0, count: 18) + [0x83]
            + [UInt8](repeating: 0, count: 3) + [0x04] + [UInt8](repeating: 0, count: 41)
        await settle()
        fixture.backend.deliverNow(commandsReply)
        await waitFor("0x1002 reply frame") { peer.pump(); return clientBinaryPayloads(peer.received)?.count == 1 }
        peer.write(serverFrame(opcode: 0x2, [0x01, 0x5b, 0x0c, 0x01, 0x00]))
        let answer: [UInt8] = [0x04, 0x0e, 0x04, 0x01, 0x5b, 0x0c, 0x00]
        var advertised = commandsReply
        advertised[25] = 0x8b
        await waitFor("answer frame") { peer.pump(); return clientBinaryPayloads(peer.received)?.count == 2 }
        await settle()
        peer.pump()
        expect(clientBinaryPayloads(peer.received) == [Data(advertised), Data(answer)] && fixture.backend.sent.isEmpty,
               "an unsupported 0x0c5b is answered to the peer after the 0x1002 reply and never reaches the backend")
        fixture.finish()
    }

    @MainActor
    static func testEventMaskPage2Answered() async throws {
        let fixture = try Fixture { $0.replies = { _ in [] } }
        fixture.server.guestDidConnect()
        let peer = await fixture.peer(0)
        peer.write(await peer.upgradeReply())
        // Read Local Supported Commands with octet 18 = 0x8b (0x0c5b set) and octet 22 = 0: bit 2 (0x0c63) clear.
        let commandsReply = [0x04, 0x0e, 0x44, 0x01, 0x02, 0x10, 0x00] + [UInt8](repeating: 0, count: 18) + [0x8b]
            + [UInt8](repeating: 0, count: 45)
        await settle()
        fixture.backend.deliverNow(commandsReply)
        await waitFor("0x1002 reply frame") { peer.pump(); return clientBinaryPayloads(peer.received)?.count == 1 }
        peer.write(serverFrame(opcode: 0x2, [0x01, 0x63, 0x0c, 0x08] + [UInt8](repeating: 0, count: 8)))
        let answer: [UInt8] = [0x04, 0x0e, 0x04, 0x01, 0x63, 0x0c, 0x00]
        var advertised = commandsReply
        advertised[29] = 0x04
        await waitFor("answer frame") { peer.pump(); return clientBinaryPayloads(peer.received)?.count == 2 }
        await settle()
        peer.pump()
        expect(clientBinaryPayloads(peer.received) == [Data(advertised), Data(answer)] && fixture.backend.sent.isEmpty,
               "an unsupported 0x0c63 is advertised, then answered to the peer, and never reaches the backend")
        fixture.finish()
    }

    @MainActor
    static func testFlowControlRejectionTolerated() async throws {
        let fixture = try Fixture { $0.replies = { _ in [] } }
        fixture.server.guestDidConnect()
        let peer = await fixture.peer(0)
        peer.write(await peer.upgradeReply())
        await settle()
        fixture.backend.deliverNow([0x04, 0x0f, 0x04, 0x01, 0x05, 0x31, 0x0c])
        await waitFor("tolerated frame") { peer.pump(); return clientBinaryPayloads(peer.received)?.count == 1 }
        expect(clientBinaryPayloads(peer.received) == [Data([0x04, 0x0e, 0x04, 0x05, 0x31, 0x0c, 0x00])],
               "a rejected 0x0c31 reaches the peer as Command Complete success with its ncmd kept")
        fixture.finish()
    }

    @MainActor
    static func testBackendStartThrows() async throws {
        let fixture = try Fixture { $0.startError = FakeHCIBackend.StartFailed() }
        fixture.server.guestDidConnect()
        let peer = await fixture.peer(0)
        await peer.waitForEOF()
        await settle()
        expect(peer.received.isEmpty && !takeLines().contains("[bluetooth-hci] guest connected"),
               "a backend whose start throws closes the stream with no connected line")
        fixture.finish()
    }

    @MainActor
    static func testBackendClosed() async throws {
        let fixture = try Fixture()
        fixture.server.guestDidConnect()
        let peer = await fixture.peer(0)
        peer.write(await peer.upgradeReply() + serverFrame(opcode: 0x2, hciReset))
        await waitFor("connected line") { takeLines().contains("[bluetooth-hci] guest connected") }
        fixture.backend.closeNow()
        await peer.waitForEOF()
        await waitFor("disconnected line") { takeLines().contains("[bluetooth-hci] guest disconnected") }
        expect(!peer.pump(), "a backend closed() call closes the stream")
        fixture.finish()
    }

    @MainActor
    static func testUpgradeThenClose() async throws {
        let fixture = try Fixture()
        fixture.server.guestDidConnect()
        let peer = await fixture.peer(0)
        peer.write(await peer.upgradeReply() + serverFrame(opcode: 0x8, [0x03, 0xF3]))
        await peer.waitForEOF()
        await settle()
        let lines = takeLines()
        expect(!lines.contains("[bluetooth-hci] guest connected") && !lines.contains("[bluetooth-hci] guest disconnected"),
               "101 then a 1011 close prints no connected line")
        let second = await fixture.peer(1)
        _ = await second.upgradeReply()
        expect(fixture.opened == 2, "a 1011 close reconnects")
        fixture.finish()
    }

    @MainActor
    static func testOneStream() async throws {
        let fixture = try Fixture()
        fixture.server.guestDidConnect()
        fixture.server.guestDidConnect()
        let first = await fixture.peer(0)
        _ = await first.upgradeReply()
        fixture.server.guestDidDisconnect()
        await first.waitForEOF()
        fixture.server.guestDidConnect()
        let second = await fixture.peer(1)
        second.write(await second.upgradeReply() + serverFrame(opcode: 0x2, hciReset))
        await waitFor("reply frame") { second.pump(); return second.received.count > 0 }
        await settle()
        let connected = takeLines().filter { $0 == "[bluetooth-hci] guest connected" }.count
        expect(fixture.opened == 2 && connected == 1,
               "connect twice, disconnect, connect: two streams, first reads EOF, one connected line")
        fixture.finish()
    }
}

extension HCIServerTests {
    @MainActor
    static func testRefusedUpgradeReconnects() async throws {
        let fixture = try Fixture()
        fixture.server.guestDidConnect()
        let first = await fixture.peer(0)
        _ = await first.upgradeReply()
        first.write(Data("HTTP/1.1 400 Bad Request\r\n\r\n".utf8))
        await first.waitForEOF()
        let second = await fixture.peer(1)
        _ = await second.upgradeReply()
        let lines = takeLines()
        expect(!lines.contains("[bluetooth-hci] guest connected") && !lines.contains("[bluetooth-hci] guest disconnected"),
               "a non-101 upgrade closes the stream, prints no lines and reconnects")
        fixture.finish()
    }

    @MainActor
    static func testDropAfterConnectedReconnects() async throws {
        let fixture = try Fixture()
        fixture.server.guestDidConnect()
        let first = await fixture.peer(0)
        first.write(await first.upgradeReply() + serverFrame(opcode: 0x2, hciReset))
        await waitFor("connected line") { takeLines().contains("[bluetooth-hci] guest connected") }
        shutdown(first.fd, SHUT_RDWR)
        await waitFor("disconnected line") { takeLines().contains("[bluetooth-hci] guest disconnected") }
        let second = await fixture.peer(1)
        _ = await second.upgradeReply()
        expect(fixture.opened == 2, "a drop after connected prints the disconnect line and reconnects")
        fixture.finish()
    }

    @MainActor
    static func testPingAnswered() async throws {
        let fixture = try Fixture()
        fixture.server.guestDidConnect()
        let peer = await fixture.peer(0)
        peer.write(await peer.upgradeReply() + serverFrame(opcode: 0x9, [0xAB, 0xCD]))
        await waitFor("pong frame") { peer.pump(); return peer.received.count >= 8 }
        let bytes = [UInt8](peer.received)
        let mask = Array(bytes[2 ..< 6])
        expect(bytes[0] == 0x8A && bytes[1] == 0x82 && [bytes[6] ^ mask[0], bytes[7] ^ mask[1]] == [0xAB, 0xCD],
               "a ping is answered with a masked pong carrying the same payload")
        fixture.finish()
    }

    @MainActor
    static func testWriteOverflowCloses() async throws {
        let fixture = try Fixture()
        fixture.server.guestDidConnect()
        let peer = await fixture.peer(0)
        // 1000 Read Local Supported Commands requests per frame; the peer never reads the replies.
        let commands = Data((0 ..< 1000).flatMap { _ in [UInt8]([0x01, 0x02, 0x10, 0x00]) })
        let frame = Data([0x82, 126, UInt8(commands.count >> 8), UInt8(commands.count & 0xFF)]) + commands
        peer.write(await peer.upgradeReply() + frame)
        await waitFor("connected line") { takeLines().contains("[bluetooth-hci] guest connected") }
        var closed = false
        for _ in 0 ..< 200 where !closed {
            let written = frame.withUnsafeBytes { Darwin.write(peer.fd, $0.baseAddress, $0.count) }
            if written != frame.count { closed = true }
            try? await Task.sleep(for: .milliseconds(5))
            if takeLines().contains("[bluetooth-hci] guest disconnected") { closed = true }
        }
        expect(closed, "pending output above 64 KiB closes the connection")
        await peer.waitForEOF()
        fixture.finish()
    }

    @MainActor
    static func testTCPBackend() async throws {
        let listenFD = socket(AF_INET, SOCK_STREAM, 0)
        expect(listenFD >= 0, "TCP listener socket created")
        var reuse: Int32 = 1
        setsockopt(listenFD, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))
        _ = fcntl(listenFD, F_SETFL, fcntl(listenFD, F_GETFL) | O_NONBLOCK)
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = 0
        address.sin_addr = in_addr(s_addr: UInt32(INADDR_LOOPBACK).bigEndian)
        let bindResult = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(listenFD, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        expect(bindResult == 0 && listen(listenFD, 2) == 0, "TCP listener bound on loopback")
        var bound = sockaddr_in()
        var boundLength = socklen_t(MemoryLayout<sockaddr_in>.size)
        let nameResult = withUnsafeMutablePointer(to: &bound) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getsockname(listenFD, $0, &boundLength)
            }
        }
        expect(nameResult == 0, "TCP listener port read")
        let port = UInt16(bigEndian: bound.sin_port)
        expect(port != 0, "TCP listener assigned nonzero port")

        var controllerFDs: [Int32] = []
        var peers: [Peer] = []
        let backend = VPhoneTCPHCIBackend(host: "127.0.0.1", port: port)
        let server = VPhoneBluetoothHCIServer(capture: nil, openStream: {
            var pair: [Int32] = [0, 0]
            precondition(socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0)
            peers.append(Peer(fd: pair[1]))
            return VPhoneGuestStream(connection: StandInConnection(fileDescriptor: pair[0]))
        }, backend: backend)
        defer {
            server.stop()
            backend.close()
            for fd in controllerFDs where fd >= 0 { Darwin.close(fd) }
            for peer in peers { Darwin.close(peer.fd) }
            Darwin.close(listenFD)
        }

        func acceptController() -> Int32? {
            let fd = Darwin.accept(listenFD, nil, nil)
            guard fd >= 0 else { return nil }
            _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
            var noSigPipe: Int32 = 1
            setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
            controllerFDs.append(fd)
            return fd
        }

        func readAvailable(_ fd: Int32, into buffer: inout [UInt8]) {
            var chunk = [UInt8](repeating: 0, count: 256)
            while true {
                let count = Darwin.read(fd, &chunk, chunk.count)
                if count > 0 {
                    buffer.append(contentsOf: chunk[0 ..< count])
                } else {
                    return
                }
            }
        }

        func exchange(
            guest: Peer, controllerFD: Int32,
            command: [UInt8], reply: [UInt8], label: String,
        ) async {
            var fromGuest: [UInt8] = []
            guest.received.removeAll()
            guest.write(serverFrame(opcode: 0x2, command))
            await waitFor("\(label) forwarded to TCP") {
                readAvailable(controllerFD, into: &fromGuest)
                return fromGuest.count >= command.count
            }
            expect(fromGuest == command, "\(label) forwarded verbatim")
            let written = reply.withUnsafeBytes { Darwin.write(controllerFD, $0.baseAddress, $0.count) }
            expect(written == reply.count, "\(label) reply written")
            await waitFor("\(label) reply delivered to guest") {
                guest.pump()
                return clientBinaryPayloads(guest.received)?.isEmpty == false
            }
            expect(clientBinaryPayloads(guest.received) == [Data(reply)], "\(label) reply delivered verbatim")
            guest.received.removeAll()
        }

        server.guestDidConnect()
        await waitFor("first guest stream") { peers.count == 1 }
        let first = peers[0]
        first.write(await first.upgradeReply())
        var firstController: Int32 = -1
        await waitFor("first TCP controller connection") {
            if let fd = acceptController() { firstController = fd; return true }
            return false
        }

        // 1. Commands and replies pass through verbatim (including 0x0c28 and 0x1001).
        let resetCommand: [UInt8] = [0x01, 0x03, 0x0c, 0x00]
        let resetReply: [UInt8] = [0x04, 0x0e, 0x04, 0x01, 0x03, 0x0c, 0x00]
        let flushCommand: [UInt8] = [0x01, 0x28, 0x0c, 0x04, 0x02, 0x00, 0x20, 0x00]
        let flushReply: [UInt8] = [0x04, 0x0e, 0x06, 0x01, 0x28, 0x0c, 0x00, 0x02, 0x00]
        let versionCommand: [UInt8] = [0x01, 0x01, 0x10, 0x00]
        let versionReply: [UInt8] = [0x04, 0x0e, 0x0c, 0x01, 0x01, 0x10, 0x00, 0x0c, 0x00, 0x00, 0x0c, 0xe0, 0x00, 0x00, 0x00]
        await exchange(guest: first, controllerFD: firstController, command: resetCommand, reply: resetReply, label: "TCP 0x0c03")
        await exchange(guest: first, controllerFD: firstController, command: flushCommand, reply: flushReply, label: "TCP 0x0c28")
        await exchange(guest: first, controllerFD: firstController, command: versionCommand, reply: versionReply, label: "TCP 0x1001")

        // 2. Guest disconnect calls stop() without dropping the TCP controller connection.
        server.guestDidDisconnect()
        await first.waitForEOF()
        server.guestDidConnect()
        await waitFor("second guest stream") { peers.count == 2 }
        let second = peers[1]
        second.write(await second.upgradeReply())
        await settle()
        expect(acceptController() == nil, "guest reconnect reuses the existing TCP connection")
        await exchange(guest: second, controllerFD: firstController, command: resetCommand, reply: resetReply, label: "reused TCP 0x0c03")

        // 3. Closing the TCP peer drops the guest stream and reconnects with a fresh TCP exchange.
        Darwin.close(firstController)
        controllerFDs[0] = -1
        await second.waitForEOF()
        await waitFor("third guest stream") { peers.count == 3 }
        let third = peers[2]
        third.write(await third.upgradeReply())
        var secondController: Int32 = -1
        await waitFor("second TCP controller connection") {
            if let fd = acceptController() { secondController = fd; return true }
            return false
        }
        await exchange(guest: third, controllerFD: secondController, command: resetCommand, reply: resetReply, label: "reconnected TCP 0x0c03")
    }

    static func boundLoopback() -> (fd: Int32, port: UInt16) {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr = in_addr(s_addr: UInt32(INADDR_LOOPBACK).bigEndian)
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let ok = withUnsafeMutablePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, length) == 0 && getsockname(fd, $0, &length) == 0
            }
        }
        precondition(fd >= 0 && ok)
        return (fd, UInt16(bigEndian: address.sin_port))
    }

    @MainActor
    static func tcpServer(_ port: UInt16, _ peers: @escaping (Peer) -> Void) -> VPhoneBluetoothHCIServer {
        VPhoneBluetoothHCIServer(capture: nil, openStream: {
            var pair: [Int32] = [0, 0]
            precondition(socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0)
            peers(Peer(fd: pair[1]))
            return VPhoneGuestStream(connection: StandInConnection(fileDescriptor: pair[0]))
        }, backend: VPhoneTCPHCIBackend(host: "127.0.0.1", port: port))
    }

    static func testTCPEndpoint() {
        let ipv4 = VPhoneBluetoothTCPEndpoint.parse("127.0.0.1:6402")
        expect(ipv4 == .init(host: "127.0.0.1", port: 6402) && ipv4?.displayAddress == "127.0.0.1:6402" && ipv4?.isLoopback == true,
               "endpoint parses IPv4 loopback")
        expect(VPhoneBluetoothTCPEndpoint.parse("[::1]:6402") == .init(host: "::1", port: 6402)
            && VPhoneBluetoothTCPEndpoint.parse("[::1]:6402")?.displayAddress == "[::1]:6402"
            && VPhoneBluetoothTCPEndpoint.parse("[::1]:6402")?.isLoopback == true,
               "endpoint parses bracketed IPv6 loopback")
        expect(VPhoneBluetoothTCPEndpoint.parse("[fe80::1%25en0]:6402") == .init(host: "fe80::1%en0", port: 6402)
            && VPhoneBluetoothTCPEndpoint.parse("[fe80::1%en0]:6402")?.isLoopback == false,
               "endpoint normalizes RFC 6874 IPv6 zone ID")
        for good in ["localhost:1", "localhost.:1", "LOCALHOST.:1", "LOCALHOST:06402", "127.0.0.1:1", "[::1]:1"] {
            expect(VPhoneBluetoothTCPEndpoint.parse(good)?.isLoopback == true, "endpoint loopback \(good)")
        }
        for good in ["hci.example.com:1", "hci.example.com.:1", "3com.com:1", "a-b.c:1", "192.0.2.1:1", "1.2.3.a:1"] {
            expect(VPhoneBluetoothTCPEndpoint.parse(good)?.isLoopback == false, "endpoint accepts \(good)")
        }
        let overlongHost = (0 ..< 5).map { _ in String(repeating: "a", count: 51) }.joined(separator: ".") + ":6402"
        for bad in [
            "", "6402", ":6402", "127.0.0.1", "127.0.0.1:0", "127.0.0.1:65536",
            "localhost:+6402", "user@127.0.0.1:6402", "127.0.0.1:6402/x", "tcp://127.0.0.1:6402",
            " 127.0.0.1:6402", "bad%20host:6402", "bad%2Fhost:6402", "[not-an-ip]:6402",
            "[]:6402", "[fe80::1%]:6402", "::1:6402", "...:1", "-foo:1", "foo-:1",
            "a..b:1", ".a:1", "a..:1", ".:1", "999.999.999.999:1", "1.2.3:1", "1:1",
            "127.0.0.1.:1", "1.2.3.4.5:1", String(repeating: "a", count: 64) + ":1",
            overlongHost, "a_b:1",
        ] {
            expect(VPhoneBluetoothTCPEndpoint.parse(bad) == nil, "endpoint rejects \(bad.prefix(24))")
        }
    }

    @MainActor
    static func testTCPRefused() async {
        let (fd, port) = boundLoopback()
        Darwin.close(fd)
        var peers: [Peer] = []
        let server = tcpServer(port) { peers.append($0) }
        defer {
            server.stop()
            for peer in peers { Darwin.close(peer.fd) }
        }
        _ = takeLines()
        let began = ContinuousClock.now
        server.guestDidConnect()
        await waitFor("first stream") { peers.count == 1 }
        await peers[0].waitForEOF()
        expect(peers[0].received.isEmpty, "refused TCP: no upgrade request")
        await waitFor("second stream") { peers.count == 2 }
        await peers[1].waitForEOF()
        await waitFor("third stream") { peers.count == 3 }
        expect(ContinuousClock.now - began >= .milliseconds(2900), "refused TCP backs off 1 s then 2 s")
        await peers[2].waitForEOF()
        expect(peers.allSatisfy(\.received.isEmpty) && !takeLines().contains("[bluetooth-hci] guest connected"),
               "refused TCP: no upgrade on any stream, no connected line")
    }

    @MainActor
    static func testTCPDisconnectWhileConnecting() async {
        let (fd, port) = boundLoopback()
        var peers: [Peer] = []
        let server = tcpServer(port) { peers.append($0) }
        defer {
            server.stop()
            for peer in peers { Darwin.close(peer.fd) }
            Darwin.close(fd)
        }
        _ = takeLines()
        server.guestDidConnect()
        await waitFor("first stream") { peers.count == 1 }
        await settle()
        expect(peers[0].pump() && peers[0].received.isEmpty, "connecting TCP: stream open, no upgrade")
        server.guestDidDisconnect()
        server.guestDidConnect()
        await peers[0].waitForEOF()
        await waitFor("second stream") { peers.count == 2 }
        // Only now does the port listen; the second connection must be a fresh one.
        precondition(listen(fd, 4) == 0)
        await waitFor("second upgrade") { peers[1].pump(); return !peers[1].received.isEmpty }
        expect(peers[0].received.isEmpty, "cancelled stream never upgraded; the next one did")
        _ = fcntl(fd, F_SETFL, O_NONBLOCK)
        var accepted = 0
        while case let client = accept(fd, nil, nil), client >= 0 {
            accepted += 1
            Darwin.close(client)
        }
        expect(accepted == 1, "the cancelled connection never reached the listener")
    }

    @MainActor
    static func testTCPStopWhileConnecting() async {
        let (fd, port) = boundLoopback()
        var peers: [Peer] = []
        let server = tcpServer(port) { peers.append($0) }
        defer {
            server.stop()
            for peer in peers { Darwin.close(peer.fd) }
            Darwin.close(fd)
        }
        server.guestDidConnect()
        await waitFor("stream") { peers.count == 1 }
        await settle()
        server.stop()
        await peers[0].waitForEOF()
        try? await Task.sleep(for: .milliseconds(1300))
        expect(peers.count == 1 && peers[0].received.isEmpty, "stop while connecting ends the task without a retry")
    }

    @MainActor
    static func testTCPConnectTimeout() async {
        let (fd, port) = boundLoopback()
        defer { Darwin.close(fd) }
        let backend = VPhoneTCPHCIBackend(host: "127.0.0.1", port: port)
        let began = ContinuousClock.now
        var threw = false
        var closedCalls = 0
        do { try await backend.start(deliver: { _ in }, closed: { closedCalls += 1 }) } catch { threw = true }
        let took = ContinuousClock.now - began
        expect(threw && closedCalls == 0 && took < .seconds(8), "an unanswered connect throws in bounded time")
    }

    @MainActor
    static func testTCPSCORelay() async throws {
        let (fd, port) = boundLoopback()
        precondition(listen(fd, 4) == 0)
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
        var peers: [Peer] = []
        var client: Int32 = -1
        let server = tcpServer(port) { peers.append($0) }
        defer {
            server.stop()
            if client >= 0 { Darwin.close(client) }
            for peer in peers { Darwin.close(peer.fd) }
            Darwin.close(fd)
        }
        server.guestDidConnect()
        await waitFor("sco stream") { peers.count == 1 }
        let peer = peers[0]
        peer.write(await peer.upgradeReply())
        await waitFor("controller accept") {
            let accepted = Darwin.accept(fd, nil, nil)
            guard accepted >= 0 else { return false }
            _ = fcntl(accepted, F_SETFL, fcntl(accepted, F_GETFL) | O_NONBLOCK)
            var noSigPipe: Int32 = 1
            setsockopt(accepted, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
            client = accepted
            return true
        }
        let scoTx: [UInt8] = [0x03, 0x00, 0x01, 0x03, 0x11, 0x22, 0x33]
        let scoRx: [UInt8] = [0x03, 0x00, 0x01, 0x03, 0x44, 0x55, 0x66]
        peer.write(serverFrame(opcode: 0x02, scoTx))
        var receivedFromGuest: [UInt8] = []
        await waitFor("guest SCO TX") {
            var chunk = [UInt8](repeating: 0, count: 64)
            while true {
                let n = Darwin.read(client, &chunk, chunk.count)
                if n > 0 {
                    receivedFromGuest.append(contentsOf: chunk[0 ..< n])
                } else {
                    break
                }
            }
            return receivedFromGuest.count >= scoTx.count
        }
        expect(receivedFromGuest == scoTx, "TCP relay forwards guest SCO packet intact")
        let sent = scoRx.withUnsafeBytes { Darwin.write(client, $0.baseAddress, $0.count) }
        expect(sent == scoRx.count, "controller SCO RX written")
        await waitFor("guest SCO RX") {
            peer.pump()
            guard let payloads = clientBinaryPayloads(peer.received) else { return false }
            return payloads.contains(Data(scoRx))
        }
    }

    /// The controller goes away after start succeeded but before the server resumed.
    @MainActor
    static func testClosedDuringStart() async throws {
        let fixture = try Fixture { $0.closesDuringStart = true }
        defer { fixture.finish() }
        fixture.server.guestDidConnect()
        let peer = await fixture.peer(0)
        await peer.waitForEOF()
        expect(peer.received.isEmpty, "closed() during start closes the stream without an upgrade")
        let second = await fixture.peer(1)
        await second.waitForEOF()
        await settle()
        expect(second.received.isEmpty, "the retry is closed the same way, each stream once")
    }
}
