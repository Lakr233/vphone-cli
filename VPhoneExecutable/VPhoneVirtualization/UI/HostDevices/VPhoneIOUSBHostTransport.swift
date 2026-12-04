import Foundation
import IOKit
import IOUSBHost

/// A USB Bluetooth dongle opened plainly with IOUSBHost: never captured or seized, so a dongle
/// another process or driver holds stays theirs.
@MainActor final class VPhoneIOUSBHostTransport: VPhoneUSBHCITransport {
    // MARK: - Constants

    /// `kIOMessageServiceIsTerminated`: `iokit_common_msg(0x010)`.
    private static let serviceIsTerminated: UInt32 = 0xe000_0010
    private static let interruptBufferSize = 1024
    private static let bulkBufferSize = 4096

    // MARK: - State

    private let device: IOUSBHostDevice
    private let interface: IOUSBHostInterface
    private let interruptIn: IOUSBHostPipe
    private let bulkIn: IOUSBHostPipe
    private let bulkOut: IOUSBHostPipe
    private var received: (@MainActor (VPhoneUSBHCIEndpoint, Data) -> Void)?
    private var failed: (@MainActor (String) -> Void)?
    /// The first failure, kept until `start` can report it.
    private var failure: String?
    private var isClosed = false

    /// Opens `service`, an `IOUSBHostDevice`, and its interface 0 with its interrupt IN, bulk IN
    /// and bulk OUT pipes.
    init(service: io_service_t) throws {
        let terminated = Self.interestHandler()
        let device = try IOUSBHostDevice(__ioService: service, options: [], queue: .main, interestHandler: terminated.handler)
        do {
            if device.configurationDescriptor == nil {
                do {
                    try device.__configure(withValue: 1, matchInterfaces: false)
                } catch {
                    throw VPhoneUSBDongleError(description: "no HCI interface")
                }
            }
            let interface = try Self.openInterfaceZero(of: service, handler: terminated.handler)
            do {
                let pipes = try Self.pipes(of: interface)
                self.device = device
                self.interface = interface
                interruptIn = pipes.interruptIn
                bulkIn = pipes.bulkIn
                bulkOut = pipes.bulkOut
            } catch {
                interface.destroy()
                throw error
            }
        } catch {
            device.destroy()
            throw error
        }
        terminated.target.transport = self
    }

    // MARK: - VPhoneUSBHCITransport

    func start(received: @escaping @MainActor (VPhoneUSBHCIEndpoint, Data) -> Void, failed: @escaping @MainActor (String) -> Void) throws {
        if let failure { throw VPhoneUSBDongleError(description: failure) }
        self.received = received
        self.failed = failed
        try read(.interrupt)
        try read(.bulk)
    }

    func sendCommand(_ command: Data) {
        guard !isClosed else { return }
        let request = IOUSBDeviceRequest(bmRequestType: 0x20, bRequest: 0, wValue: 0, wIndex: 0, wLength: UInt16(command.count))
        do {
            try device.__enqueue(request, data: NSMutableData(data: command), completionTimeout: 1) { status, _ in
                _ = MainActor.assumeIsolated { [weak self] in self?.completed(status) }
            }
        } catch {
            fail(Self.describe(error))
        }
    }

    func sendACL(_ acl: Data) {
        guard !isClosed else { return }
        do {
            try bulkOut.enqueueIORequest(with: NSMutableData(data: acl), completionTimeout: 1) { status, _ in
                _ = MainActor.assumeIsolated { [weak self] in self?.completed(status) }
            }
        } catch {
            fail(Self.describe(error))
        }
    }

    func close() {
        guard !isClosed else { return }
        isClosed = true
        received = nil
        failed = nil
        for pipe in [interruptIn, bulkIn, bulkOut] {
            try? pipe.__abort(with: .synchronous)
        }
        interface.destroy()
        device.destroy()
    }

    // MARK: - Reads

    /// Keeps one read outstanding on `pipe`, handing each transfer to `received`.
    private func read(_ endpoint: VPhoneUSBHCIEndpoint) throws {
        let (pipe, size) = switch endpoint {
        case .interrupt: (interruptIn, Self.interruptBufferSize)
        case .bulk: (bulkIn, Self.bulkBufferSize)
        }
        guard !isClosed, let buffer = NSMutableData(length: size) else { return }
        nonisolated(unsafe) let data = buffer
        try pipe.enqueueIORequest(with: data, completionTimeout: 0) { status, transferred in
            MainActor.assumeIsolated { [weak self] in
                guard let self, self.completed(status) else { return }
                self.received?(endpoint, Data(bytes: data.bytes, count: transferred))
                do {
                    try self.read(endpoint)
                } catch {
                    self.fail(Self.describe(error))
                }
            }
        }
    }

    // MARK: - Failure

    /// True for a successful transfer; any other status fails the dongle, except an abort after
    /// `close()`.
    @discardableResult
    private func completed(_ status: IOReturn) -> Bool {
        if status == kIOReturnSuccess { return !isClosed }
        if isClosed, status == kIOReturnAborted { return false }
        fail("IOReturn 0x\(String(UInt32(bitPattern: status), radix: 16))")
        return false
    }

    /// Reports the first failure once.
    private func fail(_ reason: String) {
        guard failure == nil, !isClosed else { return }
        failure = reason
        let failed = failed
        self.failed = nil
        failed?(reason)
    }

    private static func describe(_ error: Error) -> String {
        "IOReturn 0x\(String(UInt32(truncatingIfNeeded: (error as NSError).code), radix: 16))"
    }

    // MARK: - Opening

    /// The transport a termination notice goes to, set once the transport exists.
    private final class Target: @unchecked Sendable {
        weak var transport: VPhoneIOUSBHostTransport?
    }

    /// A handler that fails the transport with `device terminated` on `kIOMessageServiceIsTerminated`.
    /// IOUSBHost calls it on its own queue, so it hops to the main queue.
    private static func interestHandler() -> (target: Target, handler: IOUSBHostInterestHandler) {
        let target = Target()
        let handler: IOUSBHostInterestHandler = { _, messageType, _ in
            guard messageType == serviceIsTerminated else { return }
            DispatchQueue.main.async {
                MainActor.assumeIsolated { target.transport?.fail("device terminated") }
            }
        }
        return (target, handler)
    }

    /// Opens the interface child whose `bInterfaceNumber` is 0.
    private static func openInterfaceZero(of device: io_service_t, handler: @escaping IOUSBHostInterestHandler) throws -> IOUSBHostInterface {
        var service: io_service_t = IO_OBJECT_NULL
        VPhoneUSBBluetoothDongles.forEachChild(of: device) { child in
            guard service == IO_OBJECT_NULL, VPhoneUSBBluetoothDongles.isInterface(child),
                  VPhoneUSBBluetoothDongles.integer(child, "bInterfaceNumber") == 0 else { return }
            IOObjectRetain(child)
            service = child
        }
        guard service != IO_OBJECT_NULL else { throw VPhoneUSBDongleError(description: "no HCI interface") }
        defer { IOObjectRelease(service) }
        return try IOUSBHostInterface(__ioService: service, options: [], queue: .main, interestHandler: handler)
    }

    /// The first interrupt IN, bulk IN and bulk OUT endpoints of `interface`.
    private static func pipes(of interface: IOUSBHostInterface) throws -> (interruptIn: IOUSBHostPipe, bulkIn: IOUSBHostPipe, bulkOut: IOUSBHostPipe) {
        let configuration = interface.configurationDescriptor
        let descriptor = interface.interfaceDescriptor
        var interruptIn: UInt8?, bulkIn: UInt8?, bulkOut: UInt8?
        var previous = UnsafeRawPointer(descriptor).assumingMemoryBound(to: IOUSBDescriptorHeader.self)
        while let endpoint = IOUSBGetNextEndpointDescriptor(configuration, descriptor, previous) {
            let type = IOUSBGetEndpointType(endpoint)
            let isIn = IOUSBGetEndpointDirection(endpoint) == UInt8(kIOUSBEndpointDirectionIn.rawValue)
            let address = IOUSBGetEndpointAddress(endpoint)
            if type == UInt8(kIOUSBEndpointTypeInterrupt.rawValue), isIn, interruptIn == nil { interruptIn = address }
            if type == UInt8(kIOUSBEndpointTypeBulk.rawValue), isIn, bulkIn == nil { bulkIn = address }
            if type == UInt8(kIOUSBEndpointTypeBulk.rawValue), !isIn, bulkOut == nil { bulkOut = address }
            previous = UnsafeRawPointer(endpoint).assumingMemoryBound(to: IOUSBDescriptorHeader.self)
        }
        guard let interruptIn, let bulkIn, let bulkOut else {
            throw VPhoneUSBDongleError(description: "no HCI endpoints")
        }
        return try (
            interface.copyPipe(withAddress: Int(interruptIn)),
            interface.copyPipe(withAddress: Int(bulkIn)),
            interface.copyPipe(withAddress: Int(bulkOut)),
        )
    }
}
