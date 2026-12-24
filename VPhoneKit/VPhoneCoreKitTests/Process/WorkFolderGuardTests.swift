import Darwin
import Foundation
import Testing
@testable import VPhoneCoreKit

/// What the guard does with the images, folders and processes of a run that
/// ended before its own clean-up, and above all what it leaves alone. Images
/// and processes are real ones.
@Suite(.serialized) struct WorkFolderGuardTests {
    private typealias Guard = VPhoneWorkFolderGuard
    private typealias Attached = VPhoneWorkFolderGuard.AttachedImage

    /// A folder for one test. What is attached from it is ejected at the end.
    private final class Fixture {
        let root: URL
        private var runs: [FakeRun] = []

        init() throws {
            let path = try #require(Guard.resolved(FileManager.default.temporaryDirectory.path))
            root = URL(fileURLWithPath: path).appendingPathComponent("guard-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        }

        deinit {
            runs.forEach { $0.end() }
            for image in Attached.seen() ?? [] where image.path.hasPrefix(root.path) {
                image.eject()
            }
            try? FileManager.default.removeItem(at: root)
        }

        func folder(_ name: String) throws -> URL {
            let folder = root.appendingPathComponent(name)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            return folder
        }

        func image(_ name: String) throws -> URL {
            let image = root.appendingPathComponent(name)
            try FileManager.default.createDirectory(at: image.deletingLastPathComponent(), withIntermediateDirectories: true)
            try diskutil("image", "create", "blank", "--format", "RAW", "--size", "20m", "--volumeName", "guard", image.path)
            return image
        }

        func attach(_ image: URL) throws -> Attached {
            try diskutil("image", "attach", "-noMount", image.path)
            return try #require(Attached.seen()?.first { $0.path == image.path })
        }

        func run() throws -> FakeRun {
            let run = try FakeRun()
            runs.append(run)
            return run
        }

        func diskutil(_ arguments: String...) throws {
            let result = try VPhoneProcessRunner.runCapturing(URL(fileURLWithPath: "/usr/sbin/diskutil"), arguments)
            try #require(result.succeeded, "\(arguments.joined(separator: " ")): \(result.stdout)\(result.stderr)")
        }
    }

    /// Stands in for `vphone-cli`: a shell with a tool it has started. Not a
    /// `Process`, whose `waitUntilExit` once never returned after a `SIGKILL`.
    private final class FakeRun {
        private let pid: pid_t
        private var hasEnded = false
        let record: Guard.Run
        let tool: VPhoneProcessIdentity
        /// The only argument of the tool, which no other process has.
        let argument = "300.\(UInt32.random(in: 1 ... .max))"

        init() throws {
            // In the session of the tests, like every other run here, and with
            // none of their descriptors: a reader would wait for the tool.
            var attributes: posix_spawnattr_t?
            posix_spawnattr_init(&attributes)
            defer { posix_spawnattr_destroy(&attributes) }
            posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_CLOEXEC_DEFAULT))
            let arguments = ["/bin/sh", "-c", "sleep \(argument) & wait"].map { (word: String) in strdup(word) } + [nil]
            defer { arguments.forEach { free($0) } }
            var shell: pid_t = 0
            let failure = posix_spawn(&shell, "/bin/sh", nil, &attributes, arguments, environ)
            try #require(failure == 0)
            pid = shell
            record = Guard.Run(pid: shell)
            // Before it is `sleep`, it is still a copy of the shell.
            var found: VPhoneProcessIdentity?
            let deadline = Date().addingTimeInterval(30)
            while found == nil, Date() < deadline {
                usleep(1000)
                found = VPhoneProcessIdentity.descendants(of: record.uniqueID, session: record.session)
                    .first { [argument] in VPhoneGuestProcesses.arguments(of: $0.pid)?.last == argument }
            }
            tool = try #require(found)
        }

        /// As `kill -9` does: the tool stays behind until ``endTool()``.
        func kill(andTool: Bool = true) {
            if !hasEnded {
                Darwin.kill(pid, SIGKILL)
                while waitpid(pid, nil, 0) == -1, errno == EINTR {}
                hasEnded = true
            }
            if andTool { endTool() }
        }

        func endTool() {
            if toolIsRunning { Darwin.kill(tool.pid, SIGKILL) }
            while toolIsRunning {
                usleep(10000)
            }
        }

        func end() {
            kill()
        }

        var isRunning: Bool {
            // Once it is collected, its number can belong to another process.
            if !hasEnded, waitpid(pid, nil, WNOHANG) != 0 { hasEnded = true }
            return !hasEnded
        }

        var toolIsRunning: Bool {
            VPhoneProcessIdentity(pid: tool.pid) == tool
        }
    }

    private func exists(_ url: URL) -> Bool {
        var info = stat()
        return lstat(url.path, &info) == 0
    }

    // MARK: - Processes

    @Test func `no process is ended, and a folder waits for the tools of its run`() async throws {
        let fixture = try Fixture()
        let run = try fixture.run()
        let other = try fixture.run()
        let work = try fixture.folder("work")
        let record = try Guard.Record(run: run.record, folders: [#require(Guard.Folder(work))])
        run.kill(andTool: false)

        Guard.cleanUp(record, patience: 0.5)
        #expect(run.toolIsRunning)
        #expect(exists(work))

        // The tools of another run do not count.
        async let cleaned: Void = Task.detached { Guard.cleanUp(record, patience: 30) }.value
        try await Task.sleep(for: .milliseconds(300))
        #expect(exists(work))
        run.endTool()
        await cleaned
        #expect(!exists(work))
        #expect(other.toolIsRunning && other.isRunning)
    }

    @Test func `a run as root deletes its folder at once, and ends no tool either`() throws {
        let fixture = try Fixture()
        let run = try fixture.run()
        let work = try fixture.folder("work")
        run.kill(andTool: false)
        try Guard.cleanUp(.init(run: run.record, folders: [#require(Guard.Folder(work))]), toolsMayGoOn: true)
        #expect(!exists(work))
        #expect(run.toolIsRunning)
    }

    @Test func `a process in a session of its own is not the run's any more`() throws {
        let child = Process()
        child.executableURL = URL(fileURLWithPath: "/bin/sleep")
        child.arguments = ["60"]
        try child.run()
        let detached = try VPhoneDetachedProcess.spawn(
            executable: URL(fileURLWithPath: "/bin/sleep"), arguments: ["60"],
            logFile: URL(fileURLWithPath: "/dev/null"), disclaim: false,
        )
        defer {
            child.terminate()
            kill(detached, SIGKILL)
        }
        let me = Guard.Run(pid: getpid())
        let found = VPhoneProcessIdentity.descendants(of: me.uniqueID, session: me.session).map(\.pid)
        #expect(found.contains(child.processIdentifier))
        #expect(!found.contains(detached))
        #expect(VPhoneProcessIdentity.descendants(of: 0, session: me.session).isEmpty)
    }

    @Test func `an attach waits for the guard of a run that has ended, and for no other`() throws {
        // The tool stands in for the guard.
        let fixture = try Fixture()
        let run = try fixture.run()
        #expect(Guard.waitForOthers([run.argument], atMost: 10) < 10)
        run.kill(andTool: false)
        #expect(Guard.waitForOthers([run.argument], atMost: 1) >= 1)
        run.endTool()
        #expect(Guard.waitForOthers([run.argument], atMost: 10) < 10)
    }

    // MARK: - Images

    @Test func `images of the run are ejected, also mounted ones and deleted files`() throws {
        let fixture = try Fixture()
        let run = try fixture.run()
        let mounted = try fixture.image("work/mounted.dmg")
        let deleted = try fixture.image("work/deleted.dmg")
        let mount = try fixture.folder("work/mnt")
        var images: [Guard.Image] = []
        for url in [mounted, deleted] {
            images.append(.init(url, attached: try #require(Attached.seen())))
        }
        try fixture.diskutil("image", "attach", "-nobrowse", "-mountPoint", mount.path, mounted.path)
        // The run ended before it could record the device of the second one.
        let first = try #require(Attached.seen()?.first { $0.path == mounted.path })
        images[0].disk = first.disk
        let second = try fixture.attach(deleted)
        try FileManager.default.removeItem(at: deleted)
        let folder = try #require(Guard.Folder(fixture.root.appendingPathComponent("work")))
        run.kill()

        Guard.cleanUp(.init(run: run.record, folders: [folder], images: images))
        #expect(!first.isAttached && !second.isAttached)
        #expect(!folder.exists)
        #expect(exists(fixture.root))
    }

    @Test func `an image that comes only after the end of the run is ejected too`() async throws {
        let fixture = try Fixture()
        let run = try fixture.run()
        let url = try fixture.image("late.dmg")
        let record = try Guard.Record(run: run.record, images: [Guard.Image(url, attached: #require(Attached.seen()))])
        run.kill()
        async let cleaned: Void = Task.detached { Guard.cleanUp(record) }.value
        try await Task.sleep(for: .milliseconds(300))
        try fixture.diskutil("image", "attach", "-noMount", url.path)
        await cleaned
        #expect(Attached.seen()?.contains { $0.path == url.path } == false)
    }

    @Test func `a device that belongs to another image now is not ejected`() throws {
        let fixture = try Fixture()
        let run = try fixture.run()
        let ours = try fixture.image("ours.dmg")
        let other = try fixture.attach(fixture.image("other.dmg"))
        var image = Guard.Image(ours, attached: [])
        image.disk = other.disk
        run.kill()

        Guard.cleanUp(.init(run: run.record, images: [image]))
        #expect(other.isAttached)
    }

    /// As `hdiutil` does now and then while other images come and go.
    @Test func `a list that leaves an image out is no proof that it is gone`() throws {
        let fixture = try Fixture()
        let image = try fixture.attach(fixture.image("disk.dmg"))
        var answers: [[Attached]?] = [[], nil, [image]]
        #expect(Attached.holding(image.disk) { answers.removeFirst() } == image)
        #expect(answers.isEmpty)

        let other = Attached(path: "/other.dmg", disk: image.disk)
        #expect(Attached.holding(image.disk) { [other] } == other)
        // The disk of this Mac: a device, but not of an image.
        #expect(Attached.holding("/dev/disk0") { [image] } == nil)
        #expect(Attached.holding("/dev/disk99999") {
            Issue.record("no list is needed for a device that is gone")
            return [image]
        } == nil)
    }

    @Test func `an image that was attached before the run stays`() throws {
        let fixture = try Fixture()
        let run = try fixture.run()
        let url = try fixture.image("before.dmg")
        let before = try fixture.attach(url)
        // Attaching it again gives the same device.
        let image = try Guard.Image(url, attached: #require(Attached.seen()))
        #expect(try fixture.attach(url) == before)
        run.kill()

        Guard.cleanUp(.init(run: run.record, images: [image]))
        #expect(before.isAttached)
        #expect(exists(url))
    }

    @Test func `the disk of the image counts, not its container`() {
        let plist = """
        <?xml version="1.0" encoding="UTF-8"?><plist version="1.0"><dict><key>images</key><array>
        <dict><key>image-path</key><string>/a/disk.dmg</string><key>system-entities</key><array>
        <dict><key>dev-entry</key><string>/dev/disk15</string><key>content-hint</key><string>EF57347C-0000-11AA-AA11-00306543ECAC</string></dict>
        <dict><key>dev-entry</key><string>/dev/disk14s1</string></dict>
        <dict><key>dev-entry</key><string>/dev/disk14</string><key>content-hint</key><string>GUID_partition_scheme</string></dict>
        </array></dict><dict><key>image-path</key><string>/b.dmg</string><key>system-entities</key><array>
        <dict><key>dev-entry</key><string>/dev/disk7</string><key>content-hint</key><string></string></dict>
        <dict><key>dev-entry</key><string>/dev/disk8</string><key>content-hint</key><string>EF57347C-0000-11AA-AA11-00306543ECAC</string></dict>
        </array></dict></array></dict></plist>
        """
        #expect(Attached.parse(Data(plist.utf8)) == [
            Attached(path: "/a/disk.dmg", disk: "/dev/disk14"), Attached(path: "/b.dmg", disk: "/dev/disk7"),
        ])
        #expect(Attached.parse(Data()) == nil)
    }

    // MARK: - Folders

    @Test func `only the very folder is deleted, and no link is followed`() throws {
        let fixture = try Fixture()
        let run = try fixture.run()
        let outside = try fixture.folder("outside")
        try Data([1]).write(to: outside.appendingPathComponent("file"))
        let sibling = try fixture.folder("work-2")

        let plain = try fixture.folder("work")
        try FileManager.default.createSymbolicLink(at: plain.appendingPathComponent("link"), withDestinationURL: outside)
        let replaced = try fixture.folder("replaced")
        let linked = try fixture.folder("linked")
        let folders = try [plain, replaced, linked].map { try #require(Guard.Folder($0)) }
        // Moved away, so the new folder cannot get the same inode.
        for url in [replaced, linked] {
            try FileManager.default.moveItem(at: url, to: url.appendingPathExtension("old"))
        }
        _ = try fixture.folder("replaced/content")
        try FileManager.default.createSymbolicLink(at: linked, withDestinationURL: outside)
        run.kill()

        Guard.cleanUp(.init(run: run.record, folders: folders))
        #expect(!exists(plain))
        #expect(exists(outside.appendingPathComponent("file")))
        #expect(exists(sibling))
        #expect(exists(replaced.appendingPathComponent("content")))
        #expect(exists(linked))
        #expect(exists(linked.appendingPathExtension("old")))
        // A link is no folder of the run, and neither is a file.
        #expect(Guard.Folder(linked) == nil)
        #expect(Guard.Folder(outside.appendingPathComponent("file")) == nil)
    }

    @Test func `a folder whose image is still attached stays`() throws {
        let fixture = try Fixture()
        let run = try fixture.run()
        let image = try fixture.attach(fixture.image("work/disk.dmg"))
        let folder = try #require(Guard.Folder(fixture.root.appendingPathComponent("work")))
        run.kill()

        // Not on the record as an image, so it is not ejected either.
        Guard.cleanUp(.init(run: run.record, folders: [folder]))
        #expect(image.isAttached)
        #expect(exists(URL(fileURLWithPath: image.path)))
    }

    // MARK: - Two runs

    @Test func `two runs at the same time do not disturb each other`() async throws {
        let fixture = try Fixture()
        var records: [Guard.Record] = []
        var attached: [Attached] = []
        let runs = try [fixture.run(), fixture.run(), fixture.run()]
        for (index, run) in runs.enumerated() {
            let url = try fixture.image("run-\(index)/disk.dmg")
            var image = try Guard.Image(url, attached: #require(Attached.seen()))
            try attached.append(fixture.attach(url))
            image.disk = attached[index].disk
            try records.append(.init(run: run.record, folders: [#require(Guard.Folder(url.deletingLastPathComponent()))], images: [image]))
        }
        runs[0].kill()
        runs[1].kill()

        // The first two are cleaned up at once, the third goes on.
        await withTaskGroup(of: Void.self) { group in
            for record in records.prefix(2) {
                group.addTask { Guard.cleanUp(record) }
            }
        }
        #expect(attached.map(\.isAttached) == [false, false, true])
        #expect(records.map { $0.folders[0].exists } == [false, false, true])
        #expect(runs[2].toolIsRunning)
    }

    // MARK: - The end of the guard

    /// A command in place of `vphone-cli guard-work-folders`.
    private func makeGuard(_ script: String) -> Guard {
        let guardian = Guard()
        guardian.use(executable: URL(fileURLWithPath: "/bin/sh"), arguments: ["-c", script])
        return guardian
    }

    @Test func `after a normal run the guard has nothing to do and ends`() throws {
        let fixture = try Fixture()
        let log = fixture.root.appendingPathComponent("log")
        let work = try fixture.folder("work")
        let url = try fixture.image("disk.dmg")
        let guardian = makeGuard("cat > '\(log.path)'; echo end >> '\(log.path)'")
        guardian.made(work)
        let image = try guardian.attaching(url) { try fixture.attach(url) }

        // Neither is cleaned up yet, so both stay on the record.
        guardian.cleanedUp()
        var lines = try waitForLines(3, in: log)
        #expect(lines.last?.folders.map(\.path) == [work.path])
        #expect(lines.last?.images.map(\.disk) == [image.disk])

        image.eject()
        try FileManager.default.removeItem(at: work)
        guardian.cleanedUp()
        lines = try waitForLines(5, in: log)
        #expect(lines.last?.isEmpty == true)
        #expect(try String(contentsOf: log, encoding: .utf8).hasSuffix("end\n"))
    }

    @Test func `a folder with a volume on it stays on the record and is not emptied`() throws {
        let fixture = try Fixture()
        let run = try fixture.run()
        let log = fixture.root.appendingPathComponent("log")
        let mount = try fixture.folder("mnt")
        let folder = try #require(Guard.Folder(mount))
        let guardian = makeGuard("cat > '\(log.path)'")
        guardian.made(mount)
        try fixture.diskutil("image", "attach", "-nobrowse", "-mountPoint", mount.path, fixture.image("disk.dmg").path)
        let content = mount.appendingPathComponent("file")
        try Data([1]).write(to: content)

        guardian.cleanedUp()
        #expect(try waitForLines(2, in: log).last?.folders == [folder])
        run.kill()
        // The image is not on this record, so the volume is still there.
        Guard.cleanUp(.init(run: run.record, folders: [folder]))
        #expect(exists(content))
    }

    private func waitForLines(_ count: Int, in log: URL) throws -> [Guard.Record] {
        for _ in 0 ..< 200 {
            let text = (try? String(contentsOf: log, encoding: .utf8)) ?? ""
            let lines = text.split(separator: "\n")
            if lines.count >= count, text.hasSuffix("end\n") || count < 5 {
                return lines.compactMap { try? JSONDecoder().decode(Guard.Record.self, from: Data($0.utf8)) }
            }
            usleep(20000)
        }
        Issue.record("the guard did not get \(count) lines")
        return []
    }

    /// `vm launch` goes on with the machine it starts.
    @Test func `what is forgotten is on no record though it is still there`() throws {
        let fixture = try Fixture()
        let log = fixture.root.appendingPathComponent("log")
        let work = try fixture.folder("work")
        let url = try fixture.image("disk.dmg")
        let guardian = makeGuard("cat > '\(log.path)'; echo end >> '\(log.path)'")
        guardian.made(work)
        let image = try guardian.attaching(url) { try fixture.attach(url) }
        guardian.forget(work, url)
        #expect(try waitForLines(5, in: log).last?.isEmpty == true)
        #expect(image.isAttached && exists(work))
    }

    /// What a signal does then was checked with a program of its own; here it
    /// would replace the tests.
    @Test func `a run as root starts no guard and catches signals only while something is recorded`() throws {
        let fixture = try Fixture()
        let work = try fixture.folder("work")
        let log = fixture.root.appendingPathComponent("log")
        func isCaught(_ number: Int32) -> Bool {
            var action = sigaction()
            sigaction(number, nil, &action)
            return unsafeBitCast(action.__sigaction_u.__sa_handler, to: Int.self) != unsafeBitCast(SIG_DFL, to: Int.self)
        }
        let signals = [SIGHUP, SIGINT, SIGTERM]
        let before = signals.map(isCaught)
        let guardian = Guard()
        guardian.use(executable: URL(fileURLWithPath: "/usr/bin/touch"), arguments: [log.path], isRoot: true)
        #expect(signals.map(isCaught) == before)
        guardian.made(work)
        #expect(signals.map(isCaught) == [true, true, true])
        try FileManager.default.removeItem(at: work)
        guardian.cleanedUp()
        #expect(signals.map(isCaught) == before)
        #expect(!exists(log))
    }

    @Test func `an attach that fails is not on the record, and its error arrives`() throws {
        let fixture = try Fixture()
        let log = fixture.root.appendingPathComponent("log")
        let work = try fixture.folder("work")
        let guardian = makeGuard("cat > '\(log.path)'")
        guardian.made(work)
        #expect(throws: POSIXError.self) {
            try guardian.attaching(work.appendingPathComponent("none.dmg")) { throw POSIXError(.EIO) }
        }
        #expect(try waitForLines(3, in: log).map(\.images.count) == [0, 1, 0])
    }

    @Test func `a guard that does not read or does not start holds nothing up`() throws {
        let fixture = try Fixture()
        let work = try fixture.folder("work")
        let began = Date()
        let deaf = makeGuard("exec sleep 20")
        for _ in 0 ..< 300 {
            deaf.made(work)
        }
        let missing = Guard()
        missing.use(executable: fixture.root.appendingPathComponent("none"), arguments: [])
        missing.made(work)
        #expect(missing.attaching(work) { 7 } == 7)
        #expect(Date().timeIntervalSince(began) < 5)
    }

    @Test func `nothing is cleaned up while the run goes on`() throws {
        let fixture = try Fixture()
        let work = try fixture.folder("work")
        // For the guard code called here the run is the parent of the tests.
        for run in [Guard.Run(pid: getppid()), Guard.Run(pid: getpid())] {
            let pipe = Pipe()
            let record = try Guard.Record(run: run, folders: [#require(Guard.Folder(work))])
            try pipe.fileHandleForWriting.write(contentsOf: JSONEncoder().encode(record) + Data([0x0A]))
            try pipe.fileHandleForWriting.close()
            Guard.serve(pipe.fileHandleForReading, patience: 0.2)
            #expect(exists(work))
        }
    }
}
