import Darwin
import Foundation
import Testing
@testable import VPhoneCoreKit

@Suite("Guest Disk Mount", .serialized)
struct GuestDiskMountTests {
    @Test
    func `read-write mount reconciles ownership, invalidates hv-fw, and passes fsck_apfs`() throws {
        let fixture = try makeFixtureBundle()
        defer { try? FileManager.default.removeItem(at: fixture.root) }

        let session = try VPhoneGuestDiskMount.mount(bundle: fixture.bundle, readOnly: false)
        var unmounted = false
        defer {
            if !unmounted {
                try? session.unmount()
            }
        }

        let roles = session.volumes.map(\.role)
        #expect(roles == ["System", "Preboot"])

        // While mounted, the launch lock is held and a second mount is refused.
        #expect(VPhoneMachineLaunchLock.isHeld(directory: fixture.bundle.url))
        #expect(throws: Error.self) {
            _ = try VPhoneGuestDiskMount.mount(bundle: fixture.bundle, readOnly: true)
        }

        let systemRoot = try #require(session.volumes.first(where: { $0.role == "System" })?.mountPoint)
        let existingRoot = systemRoot.appendingPathComponent("existing-root")
        let existingAdmin = systemRoot.appendingPathComponent("existing-admin")
        let newFile = systemRoot.appendingPathComponent("new-file")
        let newBin = systemRoot.appendingPathComponent("new-bin")

        try Data("brand-new\n".utf8).write(to: newFile)
        try Data("#!/bin/sh\necho ok\n".utf8).write(to: newBin)
        #expect(chmod(newBin.path, 0o755) == 0)

        // In-place append preserves existing inode and its original 0:80 owner.
        let handle = try FileHandle(forUpdating: existingAdmin)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data("appended\n".utf8))
        try handle.close()

        // Atomic replacement allocates a new inode; reconcile must set it to 0:0.
        let tempReplace = systemRoot.appendingPathComponent(".tmp-replace")
        try Data("replaced\n".utf8).write(to: tempReplace)
        #expect(rename(tempReplace.path, existingRoot.path) == 0)

        let inoRootAfter = try inodeNumber(of: existingRoot)
        let inoAdminAfter = try inodeNumber(of: existingAdmin)
        let inoNew = try inodeNumber(of: newFile)
        let inoBin = try inodeNumber(of: newBin)

        try session.unmount()
        unmounted = true

        // Preboot was mounted read-write, so staged hv-fw must be cleared.
        #expect(!FileManager.default.fileExists(atPath: fixture.hvFW.path))

        let inodes = try VPhoneAPFSInodeTable.readVolumeInodes(
            imageAt: fixture.diskURL,
            volume: .role(VPhoneAPFSInodeTable.roleSystem),
        )
        #expect(inodes[inoRootAfter]?.uid == 0 && inodes[inoRootAfter]?.gid == 0)
        #expect(inodes[inoAdminAfter]?.uid == 0 && inodes[inoAdminAfter]?.gid == 80)
        #expect(inodes[inoAdminAfter]?.permissionBits == 0o640)
        #expect(inodes[inoNew]?.uid == 0 && inodes[inoNew]?.gid == 0)
        #expect(inodes[inoBin]?.uid == 0 && inodes[inoBin]?.gid == 0)
        #expect(inodes[inoBin]?.permissionBits == 0o755)

        try verifyContainerClean(fixture.diskURL)
    }

    @Test
    func `read-only mount preserves hv-fw and refuses writes`() throws {
        let fixture = try makeFixtureBundle()
        defer { try? FileManager.default.removeItem(at: fixture.root) }

        let customMount = fixture.root.appendingPathComponent("custom-mount", isDirectory: true)
        let session = try VPhoneGuestDiskMount.mount(
            bundle: fixture.bundle,
            readOnly: true,
            mountPoint: customMount,
        )
        var unmounted = false
        defer {
            if !unmounted {
                try? session.unmount()
            }
        }

        let expectedRoot = realpath(customMount.path, nil).map { ptr -> URL in
            defer { free(ptr) }
            return URL(fileURLWithPath: String(cString: ptr), isDirectory: true)
        } ?? customMount.standardizedFileURL
        #expect(session.mountRoot == expectedRoot)
        let systemRoot = try #require(session.volumes.first(where: { $0.role == "System" })?.mountPoint)
        #expect(FileManager.default.fileExists(atPath: systemRoot.appendingPathComponent("existing-root").path))
        #expect(throws: Error.self) {
            try Data("nope".utf8).write(to: systemRoot.appendingPathComponent("should-fail"))
        }

        try session.unmount()
        unmounted = true

        // Caller-supplied mount directory stays; empty role subdirs were removed.
        #expect(FileManager.default.fileExists(atPath: customMount.path))
        #expect(!FileManager.default.fileExists(atPath: customMount.appendingPathComponent("System").path))
        // Read-only mount must not invalidate staged hv-fw.
        #expect(FileManager.default.fileExists(atPath: fixture.hvFW.path))
    }

    @Test
    func `busy volume unmount leaves image untouched and retry succeeds`() throws {
        let fixture = try makeFixtureBundle()
        defer { try? FileManager.default.removeItem(at: fixture.root) }

        let session = try VPhoneGuestDiskMount.mount(bundle: fixture.bundle, readOnly: false)
        var unmounted = false
        defer {
            if !unmounted {
                try? session.unmount(force: true)
            }
        }

        let systemRoot = try #require(session.volumes.first(where: { $0.role == "System" })?.mountPoint)
        let newFile = systemRoot.appendingPathComponent("busy-new-file")
        try Data("busy-edit\n".utf8).write(to: newFile)
        let inoNew = try inodeNumber(of: newFile)

        // Hold System busy via a child process whose working directory is on the volume.
        let holder = Process()
        holder.executableURL = URL(fileURLWithPath: "/bin/sleep")
        holder.arguments = ["30"]
        holder.currentDirectoryURL = systemRoot
        try holder.run()
        defer {
            if holder.isRunning {
                holder.terminate()
                holder.waitUntilExit()
            }
        }

        #expect(throws: VPhoneGuestDiskMountError.self) {
            try session.unmount()
        }
        // Failed unmount must keep the lock held and leave hv-fw untouched so retry is safe.
        #expect(VPhoneMachineLaunchLock.isHeld(directory: fixture.bundle.url))
        #expect(FileManager.default.fileExists(atPath: fixture.hvFW.path))

        holder.terminate()
        holder.waitUntilExit()

        try session.unmount()
        unmounted = true

        #expect(!VPhoneMachineLaunchLock.isHeld(directory: fixture.bundle.url))
        #expect(!FileManager.default.fileExists(atPath: fixture.hvFW.path))

        let inodes = try VPhoneAPFSInodeTable.readVolumeInodes(
            imageAt: fixture.diskURL,
            volume: .role(VPhoneAPFSInodeTable.roleSystem),
        )
        #expect(inodes[inoNew]?.uid == 0 && inodes[inoNew]?.gid == 0)
        try verifyContainerClean(fixture.diskURL)
    }

    @Test
    func `failed eject refuses raw Disk.img rewrite and retry succeeds`() throws {
        let fixture = try makeFixtureBundle()
        defer { try? FileManager.default.removeItem(at: fixture.root) }

        let session = try VPhoneGuestDiskMount.mount(bundle: fixture.bundle, readOnly: false)
        var unmounted = false
        defer {
            if !unmounted {
                session.testEjectOverride = nil
                try? session.unmount(force: true)
            }
        }

        let systemRoot = try #require(session.volumes.first(where: { $0.role == "System" })?.mountPoint)
        let newFile = systemRoot.appendingPathComponent("eject-fail-file")
        try Data("eject-fail\n".utf8).write(to: newFile)
        let inoNew = try inodeNumber(of: newFile)

        session.testEjectOverride = { _, _ in
            throw VPhoneGuestDiskMountError.commandFailed("simulated eject failure")
        }

        #expect(throws: VPhoneGuestDiskMountError.self) {
            try session.unmount()
        }
        // Lock and hv-fw stay intact and raw Disk.img has not been rewritten while attached.
        #expect(VPhoneMachineLaunchLock.isHeld(directory: fixture.bundle.url))
        #expect(FileManager.default.fileExists(atPath: fixture.hvFW.path))
        let inodesWhileAttached = try VPhoneAPFSInodeTable.readVolumeInodes(
            imageAt: fixture.diskURL,
            volume: .role(VPhoneAPFSInodeTable.roleSystem),
        )
        #expect(inodesWhileAttached[inoNew]?.uid == 99 && inodesWhileAttached[inoNew]?.gid == 99)

        // Clearing the failure allows retry to eject, reconcile ownership, and release the lock.
        session.testEjectOverride = nil
        try session.unmount()
        unmounted = true

        #expect(!VPhoneMachineLaunchLock.isHeld(directory: fixture.bundle.url))
        #expect(!FileManager.default.fileExists(atPath: fixture.hvFW.path))
        let inodesAfterRetry = try VPhoneAPFSInodeTable.readVolumeInodes(
            imageAt: fixture.diskURL,
            volume: .role(VPhoneAPFSInodeTable.roleSystem),
        )
        #expect(inodesAfterRetry[inoNew]?.uid == 0 && inodesAfterRetry[inoNew]?.gid == 0)
        try verifyContainerClean(fixture.diskURL)
    }

    @Test
    func `post-detach failure keeps lock held and retry finishes`() throws {
        let fixture = try makeFixtureBundle()
        defer {
            _ = chmod(fixture.hvFW.path, 0o755)
            try? FileManager.default.removeItem(at: fixture.root)
        }

        let session = try VPhoneGuestDiskMount.mount(bundle: fixture.bundle, readOnly: false)
        var unmounted = false
        defer {
            _ = chmod(fixture.hvFW.path, 0o755)
            if !unmounted {
                try? session.unmount(force: true)
            }
        }

        let systemRoot = try #require(session.volumes.first(where: { $0.role == "System" })?.mountPoint)
        let newFile = systemRoot.appendingPathComponent("post-detach-retry-file")
        try Data("post-detach\n".utf8).write(to: newFile)
        let inoNew = try inodeNumber(of: newFile)

        // Make hv-fw unwritable so removing hv-fw/kernelcache fails after Disk.img detaches.
        #expect(chmod(fixture.hvFW.path, 0o500) == 0)

        #expect(throws: Error.self) {
            try session.unmount()
        }
        // Forced fallback must NOT return success while post-detach cleanup is still failing.
        #expect(throws: Error.self) {
            try session.unmount(force: true)
        }
        #expect(VPhoneMachineLaunchLock.isHeld(directory: fixture.bundle.url))
        #expect(FileManager.default.fileExists(atPath: fixture.hvFW.path))

        #expect(chmod(fixture.hvFW.path, 0o755) == 0)
        try session.unmount()
        unmounted = true

        #expect(!VPhoneMachineLaunchLock.isHeld(directory: fixture.bundle.url))
        #expect(!FileManager.default.fileExists(atPath: fixture.hvFW.path))
        let inodes = try VPhoneAPFSInodeTable.readVolumeInodes(
            imageAt: fixture.diskURL,
            volume: .role(VPhoneAPFSInodeTable.roleSystem),
        )
        #expect(inodes[inoNew]?.uid == 0 && inodes[inoNew]?.gid == 0)
        try verifyContainerClean(fixture.diskURL)
    }

    @Test
    func `retrying unmount after external eject does not eject an unrelated disk sharing the device number`() throws {
        let fixture = try makeFixtureBundle()
        defer { try? FileManager.default.removeItem(at: fixture.root) }

        let otherDiskURL = fixture.root.appendingPathComponent("Other.img")
        _ = try APFSInodeTableTests.run("/usr/sbin/diskutil", [
            "image", "create", "blank",
            "--format", "RAW",
            "--size", "64m",
            "--fs", "APFS",
            "--volumeName", "OtherVol",
            otherDiskURL.path,
        ])

        let session = try VPhoneGuestDiskMount.mount(bundle: fixture.bundle, readOnly: false)
        var unmounted = false
        defer {
            if !unmounted {
                try? session.unmount(force: true)
            }
        }

        let systemRoot = try #require(session.volumes.first(where: { $0.role == "System" })?.mountPoint)
        let newFile = systemRoot.appendingPathComponent("external-eject-file")
        try Data("external-eject\n".utf8).write(to: newFile)
        let inoNew = try inodeNumber(of: newFile)

        // Simulate the user manually ejecting the guest disk externally.
        for volume in session.volumes.reversed() {
            _ = try APFSInodeTableTests.run("/usr/sbin/diskutil", ["unmount", volume.mountPoint.path])
        }
        _ = try APFSInodeTableTests.run("/usr/sbin/diskutil", ["eject", session.wholeDisk])

        // Attach an unrelated disk image and guarantee device-number collision with session.wholeDisk.
        let otherAttached = try APFSInodeTableTests.attachNoMount(otherDiskURL)
        defer { APFSInodeTableTests.unmountAndEject(wholeDisk: otherAttached.wholeDisk) }
        session.wholeDisk = otherAttached.wholeDisk

        // Forced unmount must leave the unrelated disk attached while still finishing ownership restore.
        try session.unmount(force: true)
        unmounted = true

        let otherDevPath = otherAttached.wholeDisk.hasPrefix("/dev/")
            ? otherAttached.wholeDisk
            : "/dev/\(otherAttached.wholeDisk)"
        #expect(access(otherDevPath, F_OK) == 0)
        #expect(VPhoneWorkFolderGuard.AttachedImage.holding(otherDevPath) != nil)
        #expect(!VPhoneMachineLaunchLock.isHeld(directory: fixture.bundle.url))
        #expect(!FileManager.default.fileExists(atPath: fixture.hvFW.path))

        let inodes = try VPhoneAPFSInodeTable.readVolumeInodes(
            imageAt: fixture.diskURL,
            volume: .role(VPhoneAPFSInodeTable.roleSystem),
        )
        #expect(inodes[inoNew]?.uid == 0 && inodes[inoNew]?.gid == 0)
        try verifyContainerClean(fixture.diskURL)
    }

    // MARK: - Fixture

    private struct Fixture {
        let root: URL
        let bundle: VPhoneBundle
        let diskURL: URL
        let hvFW: URL
    }

    private func makeFixtureBundle() throws -> Fixture {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("vphone-guest-mount-tests-\(UUID().uuidString)", isDirectory: true)
        let bundleURL = root.appendingPathComponent("test-vm", isDirectory: true)
        try FileManager.default.createDirectory(at: bundleURL, withIntermediateDirectories: true)

        let manifest = VPhoneVirtualMachineManifest.newVM(cpuCount: 4, memoryMB: 4096)
        try manifest.write(to: bundleURL.appendingPathComponent("config.plist"))

        let hvFW = bundleURL.appendingPathComponent(VPhoneHypervisorBootPlanner.firmwareDirectoryName, isDirectory: true)
        try FileManager.default.createDirectory(at: hvFW, withIntermediateDirectories: true)
        try Data("staged".utf8).write(to: hvFW.appendingPathComponent("kernelcache"))

        let diskURL = bundleURL.appendingPathComponent(manifest.diskImage)
        _ = try APFSInodeTableTests.run("/usr/sbin/diskutil", [
            "image", "create", "blank",
            "--format", "RAW",
            "--size", "2g",
            "--fs", "APFS",
            "--volumeName", "BaseVol",
            diskURL.path,
        ])

        let attached = try APFSInodeTableTests.attachNoMount(diskURL)
        var ejected = false
        let seedMount = root.appendingPathComponent("seed-mnt", isDirectory: true)
        defer {
            if !ejected {
                APFSInodeTableTests.unmountAndEject(mountPoints: [seedMount], wholeDisk: attached.wholeDisk)
            }
        }

        let initialVols = try APFSInodeTableTests.listVolumes(inContainer: attached.containerRef)
        #expect(initialVols.count == 1)
        _ = try APFSInodeTableTests.run("/usr/sbin/diskutil", ["apfs", "deleteVolume", initialVols[0].deviceIdentifier])
        _ = try APFSInodeTableTests.run("/usr/sbin/diskutil", [
            "apfs", "addVolume", attached.containerRef, "APFS", "System", "-role", "S", "-nomount",
        ])
        _ = try APFSInodeTableTests.run("/usr/sbin/diskutil", [
            "apfs", "addVolume", attached.containerRef, "APFS", "Preboot", "-role", "B", "-nomount",
        ])

        let vols = try APFSInodeTableTests.listVolumes(inContainer: attached.containerRef)
        let sysVol = try #require(vols.first { $0.name == "System" })
        try APFSInodeTableTests.mountNoOwners(deviceIdentifier: sysVol.deviceIdentifier, mountPoint: seedMount)
        let existingRoot = seedMount.appendingPathComponent("existing-root")
        let existingAdmin = seedMount.appendingPathComponent("existing-admin")
        try Data("orig-root\n".utf8).write(to: existingRoot)
        try Data("orig-admin\n".utf8).write(to: existingAdmin)
        let inoRoot = try inodeNumber(of: existingRoot)
        let inoAdmin = try inodeNumber(of: existingAdmin)

        _ = try APFSInodeTableTests.run("/usr/sbin/diskutil", ["unmount", seedMount.path])
        _ = try APFSInodeTableTests.run("/usr/sbin/diskutil", ["eject", attached.wholeDisk])
        ejected = true

        try VPhoneAPFSInodeTable.applyOwnership(
            imageAt: diskURL,
            volume: .role(VPhoneAPFSInodeTable.roleSystem),
            updates: [
                inoRoot: VPhoneAPFSInodeAttributes(uid: 0, gid: 0, mode: 0o644),
                inoAdmin: VPhoneAPFSInodeAttributes(uid: 0, gid: 80, mode: 0o640),
            ],
            defaultForUnknownOwner: (0, 0),
        )

        let bundle = try VPhoneBundle.load(at: bundleURL)
        return Fixture(root: root, bundle: bundle, diskURL: diskURL, hvFW: hvFW)
    }

    private func inodeNumber(of url: URL) throws -> UInt64 {
        var st = stat()
        guard lstat(url.path, &st) == 0 else {
            throw POSIXError(.init(rawValue: errno) ?? .EIO)
        }
        return UInt64(st.st_ino)
    }

    private func verifyContainerClean(_ diskURL: URL) throws {
        let attached = try APFSInodeTableTests.attachNoMount(diskURL)
        defer { APFSInodeTableTests.unmountAndEject(wholeDisk: attached.wholeDisk) }
        _ = try APFSInodeTableTests.run("/sbin/fsck_apfs", ["-n", "-q", "/dev/\(attached.containerRef)"])
    }
}
