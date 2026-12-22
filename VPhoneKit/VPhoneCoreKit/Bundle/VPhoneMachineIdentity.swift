import Darwin
import Foundation

// MARK: - Machine identity

/// `MachineState/identity.plist`: the identity of a machine with a remote
/// disk, kept with its state so that it survives the machine folder. A Mac
/// that takes the machine over adopts it (`vm create --keep-identity`).
///
/// These two values are all a machine generates for itself; the guest derives
/// its UDID, serial number and radio addresses from the ECID. The record is
/// always on disk before `config.plist` has the same values and before the
/// guest runs, so a start interrupted at any point is finished by the next one
/// with the same identity. No record means that no guest ever ran.
public struct VPhoneMachineIdentity: Codable, Equatable, Sendable {
    public static let fileName = "identity.plist"
    static let currentFormat = 1

    let format: Int
    /// `config.plist`'s `machineIdentifier`, a property list with the ECID.
    public let machineIdentifier: Data
    public let macAddress: String

    init(machineIdentifier: Data, macAddress: String) {
        format = Self.currentFormat
        self.machineIdentifier = machineIdentifier
        self.macAddress = macAddress
    }

    // MARK: ECID

    public static func ecid(from machineIdentifier: Data) -> UInt64? {
        guard !machineIdentifier.isEmpty,
              let plist = try? PropertyListSerialization.propertyList(from: machineIdentifier, format: nil) as? [String: Any],
              let number = plist["ECID"] as? NSNumber
        else { return nil }
        return number.uint64Value
    }

    public static func machineIdentifier(ecid: UInt64) throws -> Data {
        try PropertyListSerialization.data(fromPropertyList: ["ECID": NSNumber(value: ecid)], format: .binary, options: 0)
    }

    // MARK: Record

    static func url(in machine: URL) -> URL {
        VPhoneMachineState.directory(in: machine).appendingPathComponent(fileName)
    }

    /// The machine's record, or nil when there is none. A record that cannot
    /// be used is an error, never "none": that would give the machine another
    /// identity.
    public static func load(in machine: URL) throws -> VPhoneMachineIdentity? {
        let url = url(in: machine)
        switch VPhoneVirtualMachineManifest.fileKind(at: url) {
        case .missing: return nil
        case .other: throw VPhoneRemoteDiskError.malformedIdentity(path: url.path)
        case .regularFile: break
        }
        let data = try Data(contentsOf: url)
        guard let record = try? PropertyListDecoder().decode(Self.self, from: data),
              record.format == currentFormat,
              let ecid = ecid(from: record.machineIdentifier), ecid != 0,
              let mac = VPhoneMACAddress(string: record.macAddress), mac.isUnicast, !mac.isZero
        else {
            throw VPhoneRemoteDiskError.malformedIdentity(path: url.path)
        }
        return record
    }

    /// Replaces the record in one step that survives a power loss.
    func write(in machine: URL) throws {
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .xml
        let data = try encoder.encode(self)
        let state = VPhoneMachineState.directory(in: machine)
        // One name, so an interrupted write leaves nothing that piles up.
        let staged = state.appendingPathComponent(".\(Self.fileName).tmp")
        let descriptor = open(staged.path, O_WRONLY | O_CREAT | O_TRUNC | O_NOFOLLOW | O_CLOEXEC, 0o644)
        guard descriptor >= 0 else { throw VPhoneHostFilePermissions.currentError() }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: false)
        do {
            defer { close(descriptor) }
            try handle.write(contentsOf: data)
            _ = fchmod(descriptor, 0o777)
            try Self.sync(descriptor)
        }
        guard rename(staged.path, Self.url(in: machine).path) == 0 else { throw VPhoneHostFilePermissions.currentError() }
        try Self.syncDirectory(state)
    }

    /// Moves a record out of the way for good, before the machine that must
    /// not adopt it exists. Returns where it went, or nil when there was none.
    static func setAside(in machine: URL) throws -> URL? {
        let state = VPhoneMachineState.directory(in: machine)
        let aside = state.appendingPathComponent(".\(fileName).discarded")
        guard rename(url(in: machine).path, aside.path) == 0 else {
            guard errno == ENOENT else { throw VPhoneHostFilePermissions.currentError() }
            return nil
        }
        try syncDirectory(state)
        return aside
    }

    private static func syncDirectory(_ url: URL) throws {
        let directory = open(url.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard directory >= 0 else { throw VPhoneHostFilePermissions.currentError() }
        defer { close(directory) }
        try sync(directory)
    }

    /// `fsync` alone leaves the data in the drive's cache; network file
    /// systems only know `fsync`.
    private static func sync(_ descriptor: Int32) throws {
        guard fcntl(descriptor, F_FULLFSYNC) == 0 || fsync(descriptor) == 0 else {
            throw VPhoneHostFilePermissions.currentError()
        }
    }

    // MARK: Agreement with config.plist

    /// Throws when `config.plist` names another machine than the record. A
    /// value `config.plist` lacks is no disagreement: a first start was
    /// interrupted before it got there.
    static func requireAgreement(_ record: VPhoneMachineIdentity, with bundle: VPhoneBundle) throws {
        let manifest = bundle.manifest
        let mac = manifest.networkConfig.macAddress
        guard manifest.machineIdentifier.isEmpty || ecid(from: manifest.machineIdentifier) == ecid(from: record.machineIdentifier),
              mac.isEmpty || VPhoneMACAddress(string: mac) == VPhoneMACAddress(string: record.macAddress)
        else {
            throw VPhoneRemoteDiskError.identityMismatch(machine: bundle.name, path: url(in: bundle.url).path)
        }
    }

    /// Gives a machine with a remote disk its one identity before its guest
    /// runs: the record's, else what `config.plist` has, else a new one. The
    /// record is written first.
    public static func settle(_ bundle: VPhoneBundle) throws -> VPhoneBundle {
        let manifest = bundle.manifest
        let identity: VPhoneMachineIdentity
        if let record = try load(in: bundle.url) {
            try requireAgreement(record, with: bundle)
            identity = record
        } else {
            let hasECID = ecid(from: manifest.machineIdentifier).map { $0 != 0 } ?? false
            let mac = manifest.networkConfig.macAddress
            identity = try VPhoneMachineIdentity(
                machineIdentifier: hasECID ? manifest.machineIdentifier : machineIdentifier(ecid: .random(in: 1 ... .max)),
                macAddress: mac.isEmpty
                    ? VPhoneMACAddress.randomLocallyAdministered().description
                    : VPhoneNetworking.normalizeMACAddress(mac),
            )
            try identity.write(in: bundle.url)
        }
        return try identity.adopt(into: bundle)
    }

    /// Writes the identity into `config.plist` unless it is there already.
    func adopt(into bundle: VPhoneBundle) throws -> VPhoneBundle {
        let network = bundle.manifest.networkConfig
        guard bundle.manifest.machineIdentifier != machineIdentifier || network.macAddress != macAddress else { return bundle }
        let updated = bundle.manifest.updating(
            machineIdentifier: machineIdentifier,
            networkConfig: network.with(macAddress: macAddress),
        )
        try updated.write(to: bundle.configURL)
        try VPhoneHostFilePermissions.makeAccessible(at: bundle.configURL)
        return VPhoneBundle(url: bundle.url, manifest: updated)
    }
}
