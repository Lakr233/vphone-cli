import Foundation

typealias Connections = VPhoneLaunchpadUSBConnections
typealias Service = VPhoneLaunchpadUSBService
typealias MachinePath = VPhoneLaunchpadMachinePath

/// The fake client, signed ad hoc. macOS kills an ad hoc signed program with an
/// entitlement it does not know, so one it allows stands in.
nonisolated extension Identity {
    static let fake = Identity(
        requirement: "identifier \"fake\"",
        imageRequirement: "identifier \"image\"",
        entitlements: ["com.apple.security.get-task-allow"],
        controllerEntitlement: "com.apple.security.get-task-allow",
    )
}

/// What a killed Launchpad leaves: this process starts a client and waits to
/// be killed.
nonisolated func crashingLaunchpad(app: String, port: String, log: String) throws -> Never {
    let process = try VPhoneLaunchpadUSBClientProcess(
        app: URL(fileURLWithPath: app, isDirectory: true),
        identity: .fake,
        endpoint: .init(port: Int(port)!, busID: "1-1"),
        log: URL(fileURLWithPath: log),
    )
    while true {
        pause()
        _ = process.isRunning
    }
}

/// `vphone-hv` as far as Launchpad sees it: `vphone.sock`, and the server a
/// client connects to.
nonisolated final class FakeMachine: @unchecked Sendable {
    enum Mode: Equatable {
        case normal
        case unsupported
        case unavailable(String)
        /// Listens, but no client ever gets the device.
        case neverAttaches
        /// Says a port where nothing listens.
        case wrongPort
    }

    let path: MachinePath
    private let lock = NSLock()
    private var control: Int32 = -1
    private var listener: Int32 = -1
    private var client: Int32 = -1
    private var port = 0
    private var currentMode = Mode.normal
    private var isUp = true
    private var states: [String] = []

    init(_ path: MachinePath) throws {
        self.path = path
        try FileManager.default.createDirectory(at: path.url, withIntermediateDirectories: true)
        var address = sockaddr_un()
        precondition(VPhoneLaunchpadControl.address(path.url.appendingPathComponent("vphone.sock").path, into: &address))
        control = socket(AF_UNIX, SOCK_STREAM, 0)
        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(control, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        precondition(result == 0 && listen(control, 8) == 0)
        Thread.detachNewThread { [self] in serve() }
    }

    var mode: Mode {
        get { lock.withLock { currentMode } }
        set { lock.withLock { currentMode = newValue } }
    }

    var isRunning: Bool {
        lock.withLock { isUp }
    }

    /// Every `state` that was asked for.
    var requests: [String] {
        lock.withLock { states }
    }

    var isAttached: Bool {
        lock.withLock { client >= 0 }
    }

    func start() {
        lock.withLock { isUp = true }
    }

    func stop() {
        beginStopping()
        drop()
    }

    /// Launchpad no longer counts it as running, and its device is still there.
    func beginStopping() {
        lock.withLock { isUp = false }
    }

    /// The device goes away, as it does when the guest restarts.
    func drop() {
        lock.withLock {
            if client >= 0 {
                shutdown(client, SHUT_RDWR)
            }
            if listener >= 0 {
                close(listener)
                listener = -1
            }
        }
    }

    private func serve() {
        while true {
            let peer = accept(control, nil, nil)
            guard peer >= 0 else { continue }
            var line = Data()
            var byte: UInt8 = 0
            while read(peer, &byte, 1) == 1, byte != 0x0A {
                line.append(byte)
            }
            let request = (try? JSONSerialization.jsonObject(with: line)) as? [String: String] ?? [:]
            let reply = try! JSONSerialization.data(withJSONObject: answer(request))
            VPhoneLaunchpadControl.write(reply + Data([0x0A]), to: peer)
            close(peer)
        }
    }

    private func answer(_ request: [String: String]) -> [String: Any] {
        guard request["t"] == "usbip", mode != .unsupported else {
            return ["ok": false, "error": "unknown command: \(request["t"] ?? "")"]
        }
        if let state = request["state"] {
            lock.withLock { states.append(state) }
            if state == "on" {
                if case .unavailable = mode {
                    return ["ok": false, "error": "not now"]
                }
                open()
            } else {
                drop()
                while isAttached {
                    usleep(1000)
                }
            }
        }
        return lock.withLock {
            var result: [String: Any] = [
                "available": true, "listening": listener >= 0, "bus_id": "1-1",
                "attached": client >= 0 && currentMode != .neverAttaches,
            ]
            if listener >= 0 {
                result["port"] = currentMode == .wrongPort ? 1 : port
            }
            if case let .unavailable(reason) = currentMode {
                result["available"] = false
                result["reason"] = reason
                result["message"] = "not now"
            }
            return ["ok": true, "result": result]
        }
    }

    private func open() {
        let (descriptor, port) = listenOnFreePort()
        lock.withLock {
            listener = descriptor
            self.port = port
        }
        Thread.detachNewThread { [self] in
            let peer = accept(descriptor, nil, nil)
            guard peer >= 0 else { return }
            lock.withLock {
                client = peer
                close(descriptor)
                listener = -1
            }
            var byte: UInt8 = 0
            while read(peer, &byte, 1) > 0 {}
            lock.withLock {
                close(peer)
                client = -1
            }
        }
    }
}

/// A listener on 127.0.0.1 and its port.
nonisolated func listenOnFreePort() -> (Int32, Int) {
    var address = sockaddr_in()
    address.sin_family = sa_family_t(AF_INET)
    address.sin_addr.s_addr = inet_addr("127.0.0.1")
    let descriptor = socket(AF_INET, SOCK_STREAM, 0)
    var length = socklen_t(MemoryLayout<sockaddr_in>.size)
    let result = withUnsafeMutablePointer(to: &address) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            bind(descriptor, $0, length) == 0 && listen(descriptor, 1) == 0 && getsockname(descriptor, $0, &length) == 0
        }
    }
    precondition(result)
    return (descriptor, Int(UInt16(bigEndian: address.sin_port)))
}

/// Connecting and disconnecting, with the fake client and fake machines.
@MainActor
final class ConnectionSuite {
    let image: URL
    let work: URL
    var installer = Installer()
    let machines: [FakeMachine]
    var reports: [VPhoneLaunchpadError] = []
    /// Of a Launchpad that runs on this Mac.
    var earlierWatchdogs: [pid_t] = []
    let files = FileManager.default

    init(fakeClient: URL, image: URL, work: URL) throws {
        self.image = image
        self.work = work
        machines = try ["one", "two"].map {
            try FakeMachine(MachinePath(libraryRoot: work.appendingPathComponent("m").path, name: $0))
        }
        installer.folder = work.appendingPathComponent("用户 client", isDirectory: true)
        installer.otherFolders = []
        installer.identity = .fake
        let contents = installer.ownApp.appendingPathComponent("Contents", isDirectory: true)
        try files.createDirectory(at: contents.appendingPathComponent("MacOS"), withIntermediateDirectories: true)
        try files.copyItem(at: fakeClient, to: contents.appendingPathComponent("MacOS/fake-client"))
        try PropertyListSerialization.data(fromPropertyList: [
            "CFBundleExecutable": "fake-client", "CFBundleIdentifier": "fake", "CFBundlePackageType": "APPL",
            "CFBundleShortVersionString": installer.release.version, "LSMinimumSystemVersion": "10.15",
        ], format: .xml, options: 0).write(to: contents.appendingPathComponent("Info.plist"))
        try USBClientSupport.sign(installer.ownApp, identifier: "fake", entitlements: Identity.fake.entitlements)
        earlierWatchdogs = try processes("vphone-usb-watchdog")
    }

    private func connections(_ installer: Installer? = nil, attachTimeout: Duration = .seconds(10)) -> Connections {
        Connections(
            installer: installer ?? self.installer,
            machines: .init(
                running: { [machines] in machines.filter(\.isRunning).map(\.path) },
                service: { Service(machine: $0.url) },
                log: { [work] in work.appendingPathComponent("\($0.name)-usb.log") },
                report: { [weak self] in self?.reports.append($0) },
            ),
            pollInterval: .milliseconds(100),
            attachTimeout: attachTimeout,
        )
    }

    /// Running processes whose command line has `text` in it.
    private func processes(_ text: String) throws -> [pid_t] {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/ps")
        process.arguments = ["-axww", "-o", "pid=,command="]
        // ps escapes other characters than ASCII without it.
        process.environment = ["LC_ALL": "en_US.UTF-8"]
        let output = Pipe()
        process.standardOutput = output
        try process.run()
        let lines = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self).split(separator: "\n")
        process.waitUntilExit()
        return lines.filter { $0.contains(text) }.compactMap { pid_t($0.split(separator: " ")[0]) }
    }

    /// Clients, and the watchdogs this test has started.
    private func clients() throws -> Int {
        try processes(installer.ownApp.path).count + watchdogs().count
    }

    private func watchdogs() throws -> [pid_t] {
        try processes("vphone-usb-watchdog").filter { !earlierWatchdogs.contains($0) }
    }

    private func eventually(_ what: String, line: UInt = #line, _ condition: () throws -> Bool) async throws {
        for _ in 0 ..< 100 {
            if try condition() {
                return check(true, what, line: line)
            }
            try await Task.sleep(for: .milliseconds(100))
        }
        check(false, what, line: line)
    }

    func run() async throws {
        try replies()
        try await connect()
        try await endings()
        try await failures()
        try await quitting()
        try await crash()
        try await install()
        try await releasedClient()
    }

    // MARK: - Replies

    private func replies() throws {
        func status(_ result: String) -> Service.Status? {
            try? Service.status(Data(#"{"ok":true,"result":\#(result)}"#.utf8))
        }
        check(
            status(#"{"available":true,"listening":true,"attached":false,"bus_id":"1-1","port":51234}"#)
                == .init(endpoint: .init(port: 51234, busID: "1-1")), "Listening",
        )
        check(status(#"{"available":true,"listening":false,"attached":true,"bus_id":"1-1"}"#) == .init(isAttached: true), "Attached")
        check(
            status(#"{"available":false,"reason":"paused","message":"m","listening":false,"attached":false,"bus_id":"1-1"}"#)
                == .init(isAvailable: false, obstacle: .paused), "Not available, with its reason",
        )
        check(
            status(#"{"available":false,"reason":"new","listening":false,"attached":false}"#)
                == .init(isAvailable: false), "Not available, for a reason of a later version",
        )
        for bad in [
            #"{"available":true,"listening":true,"attached":false,"bus_id":"1-1"}"#,
            #"{"available":true,"listening":true,"attached":false,"bus_id":"1-1","port":0}"#,
            #"{"available":true,"listening":true,"attached":false,"bus_id":"1-1","port":65536}"#,
            #"{"available":true,"listening":true,"attached":false,"bus_id":"--help","port":5}"#,
            #"{"available":true,"listening":true,"attached":false,"bus_id":"1-1 --x","port":5}"#,
            #"{"available":true,"listening":true,"attached":false,"port":5}"#,
            #"[]"#,
        ] {
            check(status(bad) == nil, "Refused reply: \(bad)")
        }
    }

    // MARK: - Connect

    private func connect() async throws {
        let usb = connections()
        let (one, two) = (machines[0], machines[1])
        check(usb.state(of: one.path) == .unavailable(nil), "Not offered before the machine was asked")
        await usb.refresh()
        check(usb.state(of: one.path) == .disconnected, "Offered once the guest has started")

        for (reason, obstacle) in [("dfu", Service.Obstacle.dfu), ("paused", .paused), ("starting", .starting)] {
            one.mode = .unavailable(reason)
            await usb.refresh()
            check(usb.state(of: one.path) == .unavailable(obstacle), "Not offered: \(reason)")
            _ = await usb.connect(one.path)
            check(!one.requests.contains("on"), "Not asked to listen: \(reason)")
        }
        one.mode = .unsupported
        await usb.refresh()
        check(usb.state(of: one.path) == .unsupported, "An older Core Bundle")
        one.mode = .normal
        await usb.refresh()
        check(usb.state(of: one.path) == .disconnected && reports.isEmpty, "Offered again")

        var missing = installer
        missing.folder = work.appendingPathComponent("nothing", isDirectory: true)
        let withoutClient = connections(missing)
        await withoutClient.refresh()
        let outcome = await withoutClient.connect(one.path)
        check(outcome == .needsClient && withoutClient.state(of: one.path) == .disconnected, "The client is missing")
        check(!one.requests.contains("on"), "Nothing listens without a client")

        async let first = usb.connect(one.path)
        async let second = usb.connect(two.path)
        _ = await (first, second)
        check(usb.state(of: one.path) == .connected && usb.state(of: two.path) == .connected, "Two machines at once")
        check(try clients() == 4, "One client and one watchdog each")
        check(!usb.canRemoveClient, "The client cannot be removed while in use")
        await usb.removeClient()
        check(installer.hasOwnApp, "It is still there")
        await usb.refresh()
        check(usb.state(of: one.path) == .connected, "Still connected after a look")

        let start = ContinuousClock.now
        await usb.disconnect(one.path)
        check(usb.state(of: one.path) == .disconnected && !one.isAttached, "Disconnected")
        check(ContinuousClock.now - start < .seconds(2), "The client ended when asked, not by force")
        check(one.requests.last == "off", "The server was told")
        check(usb.state(of: two.path) == .connected && two.isAttached, "The other one stays")
        await usb.disconnect(two.path)
        try await eventually("No client is left") { try clients() == 0 }
        check(reports.isEmpty, "Nothing to report")
    }

    // MARK: - Endings

    private func endings() async throws {
        let (one, two) = (machines[0], machines[1])
        let usb = connections()
        usb.startMonitoring()
        try await eventually("Offered") { usb.state(of: one.path) == .disconnected && usb.state(of: two.path) == .disconnected }

        _ = await usb.connect(one.path)
        _ = await usb.connect(two.path)
        let asked = one.requests.count
        one.beginStopping()
        check(one.isAttached && usb.state(of: one.path) == .disconnecting, "Attached while it stops")
        one.stop()
        try await eventually("The machine stopped") { usb.state(of: one.path) == .unavailable(nil) }
        check(usb.state(of: two.path) == .connected, "The other one stays")
        one.start()
        try await eventually("Offered when it runs again") { usb.state(of: one.path) == .disconnected }
        try await Task.sleep(for: .seconds(1))
        check(!one.requests.dropFirst(asked).contains("on") && usb.state(of: one.path) == .disconnected, "Not connected by itself")

        _ = await usb.connect(one.path)
        check(usb.state(of: one.path) == .connected, "Connected again")
        one.mode = .unavailable("starting")
        one.drop()
        try await eventually("The guest restarted") { usb.state(of: one.path) == .unavailable(.starting) }
        one.mode = .normal
        try await eventually("Offered when it has started again") { usb.state(of: one.path) == .disconnected }
        try await Task.sleep(for: .seconds(1))
        check(usb.state(of: one.path) == .disconnected && reports.isEmpty, "No news, and not connected by itself")

        // vphone-cli vm usbip --state off.
        _ = await usb.connect(one.path)
        one.drop()
        try await eventually("The machine took its device back") { usb.state(of: one.path) == .disconnected }
        try await Task.sleep(for: .seconds(1))
        check(reports.isEmpty, "That is no error either")

        // Only the client went away.
        let earlier = try Set(processes(installer.ownApp.path))
        _ = await usb.connect(one.path)
        for pid in try processes(installer.ownApp.path) where !earlier.contains(pid) {
            kill(pid, SIGKILL)
        }
        try await eventually("A client that crashes is reported") { reports.count == 1 }
        check(usb.state(of: one.path) == .disconnected, "And shown")
        reports = []

        // The server drops the device while the user disconnects.
        await usb.disconnect(two.path)
        try await eventually("No client is left") { try clients() == 0 }
        await usb.disconnectAll()
    }

    // MARK: - Failures

    private func failures() async throws {
        let one = machines[0]
        one.mode = .neverAttaches
        var usb = connections(attachTimeout: .seconds(1))
        await usb.refresh()
        _ = await usb.connect(one.path)
        check(usb.state(of: one.path) == .disconnected && reports.count == 1, "Not attached in time")
        check(one.requests.last == "off", "The server was closed")
        try await eventually("No client is left") { try clients() == 0 }

        one.mode = .wrongPort
        reports = []
        usb = connections()
        await usb.refresh()
        _ = await usb.connect(one.path)
        check(reports.count == 1 && reports[0].detail?.contains("connection refused") == true, "The client's reason is shown")
        check(usb.state(of: one.path) == .disconnected, "Not connected")

        // vphoned went away after the last look.
        one.mode = .unavailable("starting")
        reports = []
        let asked = one.requests.count
        _ = await usb.connect(one.path)
        check(reports.count == 1 && !one.requests.dropFirst(asked).contains("on"), "No vphoned, nothing is started")
        check(reports[0].detail == Service.Obstacle.starting.message, "And the reason is shown")
        one.mode = .normal
        reports = []

        // The app changes after it was found: every start checks it.
        let app = work.appendingPathComponent("swapped/usbip.app", isDirectory: true)
        try files.createDirectory(at: app.deletingLastPathComponent(), withIntermediateDirectories: true)
        try files.copyItem(at: installer.ownApp, to: app)
        try Data("x".utf8).write(to: app.appendingPathComponent("Contents/extra"))
        do {
            _ = try VPhoneLaunchpadUSBClientProcess(
                app: app, identity: .fake, endpoint: .init(port: 1, busID: "1-1"), log: work.appendingPathComponent("swapped.log"),
            )
            check(false, "A changed client is not started")
        } catch let problem as Problem {
            check(problem.presented.message.contains("signature"), "A changed client is not started")
        }
        check(!files.fileExists(atPath: work.appendingPathComponent("swapped.log").path), "Not even for a moment")

        // The app is as it should be, but its process is something else, as
        // after a swap between the two checks. This one is a script, so the
        // process is a shell.
        let script = work.appendingPathComponent("script/usbip.app", isDirectory: true)
        let marker = work.appendingPathComponent("script-ran")
        try files.createDirectory(at: script.deletingLastPathComponent(), withIntermediateDirectories: true)
        try files.copyItem(at: installer.ownApp, to: script)
        let program = script.appendingPathComponent("Contents/MacOS/fake-client")
        try Data("#!/bin/sh\n/usr/bin/touch '\(marker.path)'\nsleep 30\n".utf8).write(to: program)
        try files.setAttributes([.posixPermissions: 0o755], ofItemAtPath: program.path)
        try USBClientSupport.sign(script, identifier: "fake", entitlements: nil)
        var anyProcess = Identity.fake
        anyProcess.entitlements = []
        anyProcess.controllerEntitlement = nil
        check((try? Check.app(script, anyProcess)) != nil, "The script passes as an app")
        do {
            _ = try VPhoneLaunchpadUSBClientProcess(
                app: script, identity: anyProcess, endpoint: .init(port: 1, busID: "1-1"), log: work.appendingPathComponent("script.log"),
            )
            check(false, "The process is checked too")
        } catch {
            check(error is Problem, "The process is checked too")
        }
        try await Task.sleep(for: .milliseconds(500))
        check(!files.fileExists(atPath: marker.path), "It is refused before it runs")
        check(try clients() == 0, "Nothing of it is left")

        // macOS kills an ad hoc signed program with an entitlement it does not
        // know.
        var refused = installer
        refused.folder = work.appendingPathComponent("refused", isDirectory: true)
        refused.identity.entitlements = ["test.usb"]
        refused.identity.controllerEntitlement = "test.usb"
        try files.createDirectory(at: refused.folder, withIntermediateDirectories: true)
        try files.copyItem(at: installer.ownApp, to: refused.ownApp)
        try USBClientSupport.sign(refused.ownApp, identifier: "fake", entitlements: ["test.usb"])
        let refusing = connections(refused)
        await refusing.refresh()
        _ = await refusing.connect(one.path)
        check(reports.count == 1 && reports[0].detail?.contains("Privacy") == true, "macOS does not let the client run")
        reports = []

        // A process that is not the client.
        let other = Process()
        other.executableURL = URL(fileURLWithPath: "/bin/sleep")
        other.arguments = ["30"]
        try other.run()
        do {
            try Check.process(other.processIdentifier, .fake)
            check(false, "Another program's process")
        } catch {
            check(error is Problem, "Another program's process")
        }
        other.terminate()
    }

    // MARK: - Quit

    private func quitting() async throws {
        let usb = connections()
        await usb.refresh()
        _ = await usb.connect(machines[0].path)
        _ = await usb.connect(machines[1].path)
        check(usb.isBusy, "Quitting has to wait")
        let start = ContinuousClock.now
        await usb.disconnectAll()
        check(ContinuousClock.now - start < .seconds(3), "Quitting takes a moment")
        check(try clients() == 0, "No client is left after quitting")
        check(!usb.isBusy && reports.isEmpty, "Nothing to wait for or report")
        try await eventually("The machines have their devices back") { !machines[0].isAttached && !machines[1].isAttached }

        // Quitting while one is being connected.
        machines[0].mode = .neverAttaches
        let connecting = connections()
        await connecting.refresh()
        let task = Task { await connecting.connect(machines[0].path) }
        try await eventually("A client is on its way") { try clients() == 2 }
        check(connecting.isBusy, "Quitting has to wait for it")
        await connecting.disconnectAll()
        check(try clients() == 0 && !connecting.isBusy, "It has ended")
        _ = await task.value
        check(reports.isEmpty, "Nothing to report")
        machines[0].mode = .normal
    }

    private func crash() async throws {
        let (listener, port) = listenOnFreePort()
        defer { close(listener) }
        let launchpad = Process()
        launchpad.executableURL = Bundle.main.executableURL
        launchpad.arguments = ["crash", installer.ownApp.path, "\(port)", work.appendingPathComponent("crash.log").path]
        try launchpad.run()
        // It has the path in its arguments too.
        try await eventually("A second Launchpad has a client") { try clients() == 3 }
        try await Task.sleep(for: .milliseconds(500))
        kill(launchpad.processIdentifier, SIGKILL)
        launchpad.waitUntilExit()
        try await eventually("Its client ends when it is killed") { try clients() == 1 || clients() == 0 }
        try await eventually("And so does the watchdog") { try clients() == 0 }
    }

    // MARK: - Client

    private func install() async throws {
        var installer = Installer()
        installer.folder = work.appendingPathComponent("from the model", isDirectory: true)
        installer.otherFolders = []
        let usb = connections(installer)
        ReleaseServer.answer = .failure(.notConnectedToInternet)
        var isInstalled = await usb.installClient()
        check(!isInstalled && usb.installation.error != nil && usb.installation.step == .download, "Offline is shown")
        usb.forgetInstallation()
        check(usb.installation.error == nil && !usb.isBusy, "And forgotten")

        ReleaseServer.answer = .silent
        let canceled = Task { await usb.installClient() }
        try await eventually("Installing") { usb.installation.isRunning }
        usb.cancelInstall()
        // The user presses Install again before the first one is gone.
        ReleaseServer.answer = try .file(Data(contentsOf: image))
        isInstalled = await usb.installClient()
        let first = await canceled.value
        check(isInstalled && usb.hasOwnClient, "Installed after a cancel")
        check(!first, "The canceled one was")
        check(!usb.installation.isRunning && usb.installation.error == nil, "Nothing left to show")
        check(usb.canRemoveClient, "It can be removed")
        await usb.removeClient()
        check(!usb.hasOwnClient && !installer.hasOwnApp, "Removed")
    }

    /// The released client against a server that never says a word: it asks
    /// for the device list and waits, so nothing is attached to this Mac.
    private func releasedClient() async throws {
        ReleaseServer.answer = try .file(Data(contentsOf: image))
        var installer = Installer()
        installer.folder = work.appendingPathComponent("released client", isDirectory: true)
        let app = try await installer.install().app
        let (listener, port) = listenOnFreePort()
        defer { close(listener) }
        let client = try VPhoneLaunchpadUSBClientProcess(
            app: app, identity: .current, endpoint: .init(port: port, busID: "1-1"), log: work.appendingPathComponent("released.log"),
        )
        check(client.isRunning, "The released client runs and its process passes the check")
        try await Task.sleep(for: .seconds(1))
        check(client.isRunning, "It waits for the server: \(client.lastLine ?? "no output")")
        let start = ContinuousClock.now
        await client.stop()
        check(!client.isRunning && ContinuousClock.now - start < .seconds(3), "It ends when asked")
        try await eventually("Nothing of it is left") { try processes(app.path).isEmpty }
        try await installer.remove()
    }
}
