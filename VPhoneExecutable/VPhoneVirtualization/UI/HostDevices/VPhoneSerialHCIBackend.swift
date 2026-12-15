import Foundation
import IOKit
import VPhoneCoreKit

/// A USB UART is not identifiable as a Bluetooth controller. List ports
/// without opening them, and remember only an explicit choice on this Mac.
struct VPhoneBluetoothSerialPort: Equatable {
    let path: String
    let product: String
    let identity: String

    static func present() -> [Self] {
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOSerialBSDClient"), &iterator) == KERN_SUCCESS
        else { return [] }
        defer { IOObjectRelease(iterator) }
        var ports = [Self]()
        while case let client = IOIteratorNext(iterator), client != 0 {
            defer { IOObjectRelease(client) }
            if let port = port(for: client) { ports.append(port) }
        }
        return ports.sorted { $0.path < $1.path }
    }

    private static func port(for client: io_service_t) -> Self? {
        func property(_ entry: io_registry_entry_t, _ key: String) -> Any? {
            IORegistryEntryCreateCFProperty(entry, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue()
        }
        guard let path = property(client, "IOCalloutDevice") as? String, path.hasPrefix("/dev/cu.") else { return nil }
        var parents: io_iterator_t = 0
        let options = IOOptionBits(kIORegistryIterateRecursively | kIORegistryIterateParents)
        guard IORegistryEntryCreateIterator(client, kIOServicePlane, options, &parents) == KERN_SUCCESS else { return nil }
        defer { IOObjectRelease(parents) }
        while case let device = IOIteratorNext(parents), device != 0 {
            defer { IOObjectRelease(device) }
            guard IOObjectConformsTo(device, "IOUSBHostDevice") != 0 else { continue }
            guard let vendor = property(device, "idVendor") as? Int,
                  let productID = property(device, "idProduct") as? Int,
                  let location = property(device, "locationID") as? UInt32 else { return nil }
            // Cheap bridges often share a serial number. Require the chosen
            // USB location and callout too, even when a serial is present.
            let serial = property(device, "USB Serial Number") as? String ?? ""
            let product = property(device, "USB Product Name") as? String ?? "USB Serial"
            return Self(path: path, product: product, identity: "\(vendor):\(productID):\(location):\(serial):\(path)")
        }
        return nil
    }
}

struct VPhoneBluetoothPreference {
    private let key: String
    private let defaults: UserDefaults

    init(machine: String, defaults: UserDefaults = UserDefaults(suiteName: "com.vphone.vm.bluetooth") ?? .standard) {
        key = "serial-\(machine)"
        self.defaults = defaults
    }

    var selected: String? { defaults.string(forKey: key) }

    func save(_ port: VPhoneBluetoothSerialPort?) {
        defaults.set(port?.identity, forKey: key)
    }

    func resolve(in ports: [VPhoneBluetoothSerialPort]) -> VPhoneBluetoothSerialPort? {
        guard let selected else { return nil }
        return ports.first { $0.identity == selected }
    }
}

/// ESP32 H4 on the development board's USB-to-UART bridge. The controller can
/// reset when the port opens. Synchronize on Reset Complete before forwarding
/// any queued guest commands, so ROM boot messages never become H4 input.
@MainActor final class VPhoneSerialHCIBackend: VPhoneHCIBackend {
    private let path: String
    /// A choice in the boot picker is remembered only once the UART has
    /// answered HCI Reset. Opening the serial device alone proves nothing.
    var onFirstReset: (() -> Void)?
    private var port: FileHandle?
    private var reader: DispatchSourceRead?
    private var resetTask: Task<Void, Never>?
    private var writeRetry: Task<Void, Never>?
    private var pending = Data()
    private var framer = VPhoneH4Framer(direction: .fromController)
    private var syncBytes = Data()
    private var deliver: (@MainActor (VPhoneH4Packet) -> Void)?
    private var closed: (@MainActor () -> Void)?

    struct PortError: Error, CustomStringConvertible {
        let description: String
    }

    init(path: String) throws {
        self.path = path
        try openPort()
    }

    private func openPort() throws {
        guard path.hasPrefix("/dev/cu."), !path.dropFirst(8).contains("/") else {
            throw PortError(description: "Expected a serial callout device such as /dev/cu.usbserial-0001")
        }
        let fd = Darwin.open(path, O_RDWR | O_NONBLOCK | O_NOCTTY | O_CLOEXEC | O_NOFOLLOW)
        func failure() -> PortError {
            PortError(description: "Cannot open or configure \(path) for H4 at 921600 baud: \(String(cString: strerror(errno)))")
        }
        guard fd >= 0 else { throw failure() }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var settings = termios()
        guard ioctl(fd, TIOCEXCL) == 0, tcgetattr(fd, &settings) == 0 else { throw failure() }
        cfmakeraw(&settings)
        settings.c_cflag = tcflag_t(CLOCAL | CREAD | CS8)
        // IOSSIOSPEED = _IOW('T', 2, speed_t) is unavailable to Swift.
        var baud: speed_t = 921600
        let setSpeed: UInt = 0x80085402
        var lines = TIOCM_DTR | TIOCM_RTS
        guard cfsetspeed(&settings, 115200) == 0,
              tcsetattr(fd, TCSANOW, &settings) == 0,
              ioctl(fd, TIOCMBIC, &lines) == 0,
              ioctl(fd, setSpeed, &baud) == 0,
              tcflush(fd, TCIOFLUSH) == 0 else { throw failure() }
        port = handle
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: .main)
        source.setEventHandler { [weak self] in
            MainActor.assumeIsolated { self?.readPackets() }
        }
        source.setCancelHandler { try? handle.close() }
        reader = source
        source.resume()
        syncBytes.removeAll()
        resetTask = Task { [weak self] in
            let reset: [UInt8] = [1, 3, 12, 0]
            for _ in 0 ..< 6 {
                do { try await Task.sleep(for: .milliseconds(350)) } catch { return }
                guard let self, !Task.isCancelled else { return }
                if Darwin.write(fd, reset, reset.count) != reset.count {
                    self.fail("cannot send HCI Reset")
                    return
                }
            }
            do { try await Task.sleep(for: .milliseconds(350)) } catch { return }
            self?.fail("no HCI Reset Complete at 921600 baud")
        }
    }

    func start(deliver: @escaping @MainActor (VPhoneH4Packet) -> Void, closed: @escaping @MainActor () -> Void) throws {
        if port == nil { try openPort() }
        self.deliver = deliver
        self.closed = closed
    }

    func stop() {
        deliver = nil
        closed = nil
        pending.removeAll()
        writeRetry?.cancel()
        writeRetry = nil
    }

    func close() {
        stop()
        resetTask?.cancel()
        resetTask = nil
        reader?.cancel()
        reader = nil
        port = nil
        framer = VPhoneH4Framer(direction: .fromController)
    }

    private func fail(_ reason: String) {
        print("[bluetooth-hci] \(path): \(reason)")
        let notify = closed
        close()
        notify?()
    }

    // MARK: - Nonblocking serial I/O

    func send(_ packet: VPhoneH4Packet) {
        guard port != nil, deliver != nil else { return }
        pending.append(packet.bytes)
        guard pending.count <= VPhoneHCIWriteBuffer.limit else { return fail("serial output overflow") }
        flush()
    }

    private func flush() {
        guard resetTask == nil, writeRetry == nil, let port else { return }
        while !pending.isEmpty {
            let n = pending.withUnsafeBytes { Darwin.write(port.fileDescriptor, $0.baseAddress, $0.count) }
            if n > 0 {
                pending.removeFirst(n)
            } else if n < 0, errno == EINTR {
                continue
            } else if n < 0, errno == EAGAIN {
                writeRetry = Task { [weak self] in
                    do { try await Task.sleep(for: .milliseconds(2)) } catch { return }
                    self?.writeRetry = nil
                    self?.flush()
                }
                return
            } else {
                return fail("serial write failed")
            }
        }
    }

    private func readPackets() {
        guard let port else { return }
        var buffer = [UInt8](repeating: 0, count: 4096)
        let n = Darwin.read(port.fileDescriptor, &buffer, buffer.count)
        if n < 0, errno == EAGAIN || errno == EINTR { return }
        guard n > 0 else { return fail("serial controller disconnected") }
        let data = Data(buffer.prefix(n))
        if let resetTask {
            // Command Complete includes a variable command credit byte. The
            // ESP32 reports five credits, whereas many USB controllers report one.
            syncBytes.append(data)
            guard syncBytes.dropLast(6).indices.contains(where: { i in
                syncBytes[i ..< i + 3].elementsEqual([4, 14, 4]) &&
                    syncBytes[i + 4 ..< i + 7].elementsEqual([3, 12, 0])
            }) else {
                syncBytes = syncBytes.suffix(6)
                return
            }
            resetTask.cancel()
            self.resetTask = nil
            onFirstReset?()
            onFirstReset = nil
            print("[bluetooth-hci] \(path) ready at 921600 baud")
            flush()
            return
        }
        do {
            for packet in try framer.append(data) { deliver?(packet) }
        } catch {
            fail("invalid H4 stream: \(error)")
        }
    }
}
