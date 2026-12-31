import Darwin
import Foundation
import Testing
@testable import VPhoneCoreKit

struct VPhoneOTARangeDiskTests {
    private let marker = "VPHONE-OTA-RANGE-1\n1049088\nop01\nota-journal1\n"

    @Test func `only well-formed aligned OTA descriptors are accepted`() throws {
        let disk = try #require(VPhoneOTARangeDisk(marker))
        #expect(disk.size == 1049088)
        #expect(disk.operation == "op01")
        #expect(disk.snapshot == "ota-journal1")
        for (original, bad) in [
            ("1049088", "+512"), ("1049088", "0"), ("1049088", "513"), ("1049088", "-512"),
            ("1049088", "1099511628288"), ("1049088", "9223372036854775808"),
            ("op01", ""), ("op01", "a/b"), ("op01", String(repeating: "z", count: 65)),
            ("ota-journal1", "ota-../escape"), ("ota-journal1", "other"),
        ] {
            #expect(VPhoneOTARangeDisk(marker.replacingOccurrences(of: original, with: bad)) == nil)
        }
        #expect(VPhoneOTARangeDisk(marker + "http://localhost/") == nil)
    }

    @Test func `the external checkpoint must match the exact operation and phase`() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let bundle = try VPhoneBundleOperations.create(
            .init(name: "test", cpuCount: 2, memoryMB: 4096, diskSizeGB: 1),
            in: VPhoneLibrary(root: root), resources: .romFixture(in: root))
        let dir = try VPhoneConfinedDirectory(root: bundle.url.path)
        #expect(try VPhoneOTARangeDisk.staged(in: dir, disk: dir.openRegularFile("Disk.img"), phase: .prepared) == nil)
        try Data(marker.utf8).write(to: bundle.url.appendingPathComponent("Disk.img"))
        var record = VPhoneOTAUpdate.Record(bundle: bundle, build: "24A446", version: "27.0.1", source: Data())
        record.operationID = "op01"
        record.snapshot = "ota-journal1"
        record.phase = .quiesced
        record.externalSnapshot = true
        record.networkIsolated = true
        record.hostFiles = ["config.plist"]
        try VPhoneOTAUpdate.withLock(of: bundle) {
            let backup = VPhoneOTAUpdate.directory(of: bundle).appendingPathComponent("host")
            try FileManager.default.createDirectory(at: backup, withIntermediateDirectories: true)
            let saved = backup.appendingPathComponent("config.plist")
            let remote = bundle.manifest.updating(
                diskImage: "nbd://192.0.2.1:10809/test", remoteDisk: .init(reconnectTimeoutSeconds: 90),
                nvramStorage: "MachineState/nvram.bin", sepStorage: "MachineState/SEPStorage"
            )
            try remote.write(to: saved)
            try VPhoneOTAUpdate.write(record, of: bundle)
            let offline = bundle.manifest.updating(networkConfig: .init(mode: .off, macAddress: ""))
            try offline.write(to: bundle.configURL)
            let staged = try VPhoneBundle.load(at: bundle.url)
            try VPhoneOTAUpdate.beginPreparation(of: staged)
            record = try VPhoneOTAUpdate.read(of: staged)
            #expect(record.phase == .preparing)
            let file = try dir.openRegularFile("Disk.img")
            try bundle.manifest.write(to: saved)
            #expect(throws: VPhoneOTAUpdate.Failure.self) {
                try VPhoneOTARangeDisk.staged(in: dir, disk: file, phase: .preparing)
            }
            try remote.write(to: saved)
            try offline.updating(networkConfig: .init(mode: .nat, macAddress: "")).write(to: bundle.configURL)
            #expect(throws: VPhoneOTAUpdate.Failure.self) {
                try VPhoneOTARangeDisk.staged(in: dir, disk: file, phase: .preparing)
            }
            try offline.updating(machineIdentifier: Data([1, 2, 3])).write(to: bundle.configURL)
            #expect(throws: VPhoneOTAUpdate.Failure.self) {
                try VPhoneOTARangeDisk.staged(in: dir, disk: file, phase: .preparing)
            }
            try offline.write(to: bundle.configURL)
            #expect(try VPhoneOTARangeDisk.staged(in: dir, disk: file, phase: .preparing)?.snapshot == record.snapshot)
            for field in ["phase", "snapshot", "operation", "local", "online"] {
                var mismatch = record
                switch field {
                case "phase": mismatch.phase = .prepared
                case "snapshot": mismatch.snapshot = "ota-other"
                case "operation": mismatch.operationID = "other"
                case "local": mismatch.externalSnapshot = false
                default: mismatch.networkIsolated = false
                }
                try VPhoneOTAUpdate.write(mismatch, of: bundle)
                #expect(throws: VPhoneOTAUpdate.Failure.self) {
                    try VPhoneOTARangeDisk.staged(in: dir, disk: file, phase: .preparing)
                }
            }
        }
    }

    @Test func `detached preparation accepts a complete local disk only with a local snapshot and matching wrapper`() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let bundle = try VPhoneBundleOperations.create(
            .init(name: "test", cpuCount: 2, memoryMB: 4096, diskSizeGB: 1),
            in: VPhoneLibrary(root: root), resources: .romFixture(in: root))
        for name in ["SEPStorage", "nvram.bin"] {
            try Data(repeating: 0, count: 512).write(to: bundle.url.appendingPathComponent(name))
        }
        try Data(repeating: 0x11, count: 4096).write(to: bundle.url.appendingPathComponent("Disk.img"))
        var record = VPhoneOTAUpdate.Record(bundle: bundle, build: "24A446", version: "27.0.1", source: Data())
        record.operationID = "op01"
        record.snapshot = "ota-journal1"
        record.phase = .quiesced
        record.externalSnapshot = true
        record.networkIsolated = true
        record.hostFiles = ["config.plist"]
        try VPhoneOTAUpdate.withLock(of: bundle, operationID: "op01") {
            let backup = VPhoneOTAUpdate.directory(of: bundle).appendingPathComponent("host")
            try FileManager.default.createDirectory(at: backup, withIntermediateDirectories: true)
            let saved = backup.appendingPathComponent("config.plist")
            let remote = bundle.manifest.updating(
                diskImage: "nbd://192.0.2.1:10809/test", remoteDisk: .init(reconnectTimeoutSeconds: 90),
                nvramStorage: "MachineState/nvram.bin", sepStorage: "MachineState/SEPStorage"
            )
            try remote.write(to: saved)
            try VPhoneOTAUpdate.write(record, of: bundle)
            let offline = bundle.manifest.updating(networkConfig: .init(mode: .off, macAddress: ""))
            try offline.write(to: bundle.configURL)
            let staged = try VPhoneBundle.load(at: bundle.url)

            // A full local Disk.img without a local snapshot is refused.
            #expect(throws: VPhoneOTAUpdate.Failure.self) {
                try VPhoneOTAUpdate.beginPreparation(of: staged)
            }

            // Once the coordinator takes a local snapshot of the pulled base, preparation succeeds.
            try VPhoneMachineSnapshots.create("ota-local", note: "local OTA base", of: staged)
            try VPhoneOTAUpdate.beginPreparation(of: staged)
            #expect(try VPhoneOTAUpdate.read(of: staged).phase == .preparing)

            // Online networking or mismatched machineIdentifier still fails on retry.
            try offline.updating(networkConfig: .init(mode: .nat, macAddress: "")).write(to: bundle.configURL)
            #expect(throws: VPhoneOTAUpdate.Failure.self) {
                try VPhoneOTAUpdate.beginPreparation(of: try VPhoneBundle.load(at: bundle.url))
            }
            try offline.updating(machineIdentifier: Data([9, 8, 7])).write(to: bundle.configURL)
            #expect(throws: VPhoneOTAUpdate.Failure.self) {
                try VPhoneOTAUpdate.beginPreparation(of: try VPhoneBundle.load(at: bundle.url))
            }
        }
    }
}
