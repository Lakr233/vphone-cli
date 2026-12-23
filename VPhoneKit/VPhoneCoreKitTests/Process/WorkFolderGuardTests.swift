import Darwin
import Foundation
import Testing
@testable import VPhoneCoreKit

/// What happens to the images and folders of a run that ended before its own
/// clean-up. The images are real ones, attached with `diskutil`.
@Suite(.serialized) struct WorkFolderGuardTests {
    private typealias Guard = VPhoneWorkFolderGuard
    private typealias Place = VPhoneWorkFolderGuard.Place
    private typealias Image = VPhoneWorkFolderGuard.AttachedImage

    /// Without the symbolic link in `/var`, as `realpath` gives it.
    private func makeFolder() throws -> URL {
        let path = try #require(Place.resolved(FileManager.default.temporaryDirectory.path))
        let folder = URL(fileURLWithPath: path).appendingPathComponent("guard-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    private func makeImage(in folder: URL, _ name: String = "disk.dmg") throws -> URL {
        let image = folder.appendingPathComponent(name)
        try diskutil("image", "create", "blank", "--format", "RAW", "--size", "20m", "--volumeName", "guard", image.path)
        return image
    }

    private func attach(_ image: URL) throws {
        try diskutil("image", "attach", "-noMount", image.path)
        #expect(isAttached(image))
    }

    private func diskutil(_ arguments: String...) throws {
        let result = try VPhoneProcessRunner.runCapturing(URL(fileURLWithPath: "/usr/sbin/diskutil"), arguments)
        try #require(result.succeeded, "\(arguments.joined(separator: " ")): \(result.stdout)\(result.stderr)")
    }

    private func isAttached(_ image: URL) -> Bool {
        Image.all().contains { $0.path == image.path }
    }

    private func exists(_ url: URL) -> Bool {
        Guard.exists(url.path)
    }

    private func ejectImages(at place: URL) {
        for image in Image.all() where Place.is(image.path, at: place.path) {
            image.eject()
        }
    }

    private func ejectAll(below folder: URL) {
        ejectImages(at: folder)
        try? FileManager.default.removeItem(at: folder)
    }

    // MARK: - Clean-up

    @Test func `a temporary folder goes with its image, mounted or not`() throws {
        let folder = try makeFolder()
        defer { ejectAll(below: folder) }
        let work = folder.appendingPathComponent("work")
        let mount = work.appendingPathComponent("mnt")
        try FileManager.default.createDirectory(at: mount, withIntermediateDirectories: true)
        let plain = try makeImage(in: work)
        let mounted = try makeImage(in: work, "mounted.dmg")
        let place = try #require(Place(work, deleting: true))
        try attach(plain)
        try diskutil("image", "attach", "-nobrowse", "-mountPoint", mount.path, mounted.path)

        Guard.cleanUp([place])
        #expect(!isAttached(plain))
        #expect(!isAttached(mounted))
        #expect(!exists(work))
        #expect(exists(folder))
    }

    @Test func `an image whose file is deleted is ejected`() throws {
        let folder = try makeFolder()
        defer { ejectAll(below: folder) }
        let place = try #require(Place(folder, deleting: true))
        let image = try makeImage(in: folder)
        try attach(image)
        try FileManager.default.removeItem(at: folder)

        Guard.cleanUp([place])
        #expect(!isAttached(image))
    }

    @Test func `a machine's folder stays, and so does an image attached before`() throws {
        let folder = try makeFolder()
        defer { ejectAll(below: folder) }
        let before = try makeImage(in: folder, "before.dmg")
        let ours = try makeImage(in: folder, "ours.dmg")
        try attach(before)
        let place = try #require(Place(folder, deleting: false))
        #expect(place.attachedBefore == [before.path])
        try attach(ours)

        Guard.cleanUp([place])
        #expect(!isAttached(ours))
        #expect(isAttached(before))
        #expect(exists(ours) && exists(before))
    }

    @Test func `tools of the ended run end, others with the same path go on`() throws {
        let folder = try makeFolder()
        defer { ejectAll(below: folder) }
        let place = try #require(Place(folder, deleting: true))
        let input = folder.appendingPathComponent("input").path

        // The shell ends at once, so its sleep has no parent left.
        let shell = try VPhoneProcessRunner.runCapturing(
            URL(fileURLWithPath: "/bin/sh"),
            ["-c", #"/bin/sh -c 'sleep 60; exit 0' "$0" > /dev/null 2>&1 & echo $!"#, input],
        )
        let orphan = try #require(pid_t(shell.stdout.trimmingCharacters(in: .whitespacesAndNewlines)))
        let child = Process()
        child.executableURL = URL(fileURLWithPath: "/bin/sh")
        child.arguments = ["-c", "sleep 60; exit 0", input]
        try child.run()
        defer { child.terminate() }
        #expect(kill(orphan, 0) == 0)

        Guard.cleanUp([place])
        #expect(kill(orphan, 0) != 0)
        #expect(child.isRunning)
        #expect(!exists(folder))
    }

    @Test func `a place with an image that is still attached stays watched`() throws {
        let folder = try makeFolder()
        defer { ejectAll(below: folder) }
        let image = try makeImage(in: folder)
        let log = folder.appendingPathComponent("log")
        let guardian = Guard()
        guardian.use(executable: URL(fileURLWithPath: "/bin/sh"), arguments: ["-c", "cat > /dev/null; echo end > '\(log.path)'"])
        guardian.watch(image)
        try attach(image)

        guardian.release(image)
        usleep(500_000)
        #expect(!exists(log))
        ejectImages(at: image)
        guardian.release(image)
        for _ in 0 ..< 100 where !exists(log) {
            usleep(50000)
        }
        #expect(exists(log))
    }

    // MARK: - Pipe

    @Test func `what was released is not cleaned up`() throws {
        let folder = try makeFolder()
        defer { ejectAll(below: folder) }
        let released = try #require(Place(folder, deleting: false))
        let kept = folder.appendingPathComponent("line\nbreak")
        try FileManager.default.createDirectory(at: kept, withIntermediateDirectories: true)
        let watched = try #require(Place(kept, deleting: true))

        let pipe = Pipe()
        for message in [Guard.Message(watch: released), .init(watch: watched), .init(release: released.path)] {
            try pipe.fileHandleForWriting.write(contentsOf: JSONEncoder().encode(message) + Data([0x0A]))
        }
        try pipe.fileHandleForWriting.close()
        #expect(Guard.places(from: pipe.fileHandleForReading) == [watched])
    }

    @Test func `the guard runs until nothing is watched`() throws {
        let folder = try makeFolder()
        defer { ejectAll(below: folder) }
        // Stands in for `vphone-cli guard-work-folders`: it writes what it reads.
        let log = folder.appendingPathComponent("log")
        let work = folder.appendingPathComponent("work")
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        let guardian = Guard()
        guardian.watch(work, deleting: true)
        guardian.use(executable: URL(fileURLWithPath: "/bin/sh"), arguments: ["-c", "cat > '\(log.path)'; echo end >> '\(log.path)'"])
        guardian.watch(work, deleting: true)
        guardian.watch(folder)

        // Still there, so still watched.
        guardian.release(work)
        try FileManager.default.removeItem(at: work)
        guardian.release(work)
        guardian.release(folder)

        var lines: [String] = []
        for _ in 0 ..< 100 where lines.last != "end" {
            usleep(50000)
            lines = ((try? String(contentsOf: log, encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
        }
        #expect(lines.count == 4)
        #expect(lines.last == "end")
    }

    // MARK: - hdiutil

    @Test func `the disk of the image comes before its container`() {
        let plist = """
        <?xml version="1.0" encoding="UTF-8"?><plist version="1.0"><dict><key>images</key><array>
        <dict><key>image-path</key><string>/a/disk.dmg</string><key>system-entities</key><array>
        <dict><key>dev-entry</key><string>/dev/disk15</string><key>content-hint</key><string>EF57347C-0000-11AA-AA11-00306543ECAC</string></dict>
        <dict><key>dev-entry</key><string>/dev/disk15s1</string></dict>
        <dict><key>dev-entry</key><string>/dev/disk14</string><key>content-hint</key><string>GUID_partition_scheme</string></dict>
        </array></dict><dict><key>image-path</key><string>/b.dmg</string></dict></array></dict></plist>
        """
        #expect(Image.parse(Data(plist.utf8)) == [
            Image(path: "/a/disk.dmg", disks: ["/dev/disk14", "/dev/disk15"]),
            Image(path: "/b.dmg", disks: []),
        ])
        #expect(Image.parse(Data()).isEmpty)
    }
}
