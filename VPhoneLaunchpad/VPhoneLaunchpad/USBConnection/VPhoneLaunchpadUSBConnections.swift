import Foundation
import Observation

/// The machines connected to this Mac over USB, where Finder and Xcode see
/// them like an iPhone on a cable, and the client that connects them.
///
/// Only a guest that has started normally can be connected: vphoned has to
/// answer first. DFU mode, a restore and the other work on a stopped machine
/// never come here. A connection ends when the guest stops or restarts, and
/// is not made again without being asked for.
@MainActor
@Observable
final class VPhoneLaunchpadUSBConnections {
    typealias Path = VPhoneLaunchpadMachinePath

    enum State: Equatable {
        /// Not running, or not able to be connected as it is now.
        case unavailable(VPhoneLaunchpadUSBService.Obstacle?)
        /// The machine's Core Bundle has no USB over IP server.
        case unsupported
        case disconnected
        case connecting
        case connected
        case disconnecting
    }

    enum Outcome {
        case finished
        /// No usable client is installed.
        case needsClient
    }

    /// What this needs to know about the machines.
    struct Machines {
        /// Those running, without the ones Launchpad is working on.
        var running: () -> [Path]
        /// The guest's current boot, by launchd's start time; nil while
        /// vphoned does not answer.
        var guestBoot: (Path) async -> Double?
        var service: (Path) -> VPhoneLaunchpadUSBService
        var log: (Path) -> URL
        var report: (VPhoneLaunchpadError) -> Void
    }

    /// The client's install as its sheet shows it.
    struct Installation {
        var step: VPhoneLaunchpadUSBClientInstaller.Step?
        var received: Int64 = 0
        var error: VPhoneLaunchpadError?

        var isRunning: Bool {
            step != nil && error == nil
        }
    }

    private struct Connection {
        let client: VPhoneLaunchpadUSBClientProcess
        let boot: Double
    }

    private var states: [Path: State] = [:]
    private(set) var installation = Installation()
    /// Whether Launchpad's own copy of the client is installed.
    private(set) var hasOwnClient: Bool

    let installer: VPhoneLaunchpadUSBClientInstaller
    private let machines: Machines
    private let pollInterval: Duration
    private let attachTimeout: Duration
    private let exitGrace: Duration
    @ObservationIgnored private var connections: [Path: Connection] = [:]
    @ObservationIgnored private var installTask: Task<Bool, Never>?
    @ObservationIgnored private var monitor: Task<Void, Never>?
    /// Set once Launchpad is quitting.
    @ObservationIgnored private var isClosing = false

    init(
        installer: VPhoneLaunchpadUSBClientInstaller = VPhoneLaunchpadUSBClientInstaller(),
        machines: Machines,
        pollInterval: Duration = .seconds(5),
        attachTimeout: Duration = .seconds(30),
        exitGrace: Duration = .seconds(5),
    ) {
        self.installer = installer
        self.machines = machines
        self.pollInterval = pollInterval
        self.attachTimeout = attachTimeout
        self.exitGrace = exitGrace
        hasOwnClient = installer.hasOwnApp
    }

    func state(of machine: Path) -> State {
        machines.running().contains(machine) ? states[machine] ?? .unavailable(nil) : .unavailable(nil)
    }

    /// Whether something would be left behind by quitting now.
    var isBusy: Bool {
        !connections.isEmpty || installTask != nil
    }

    /// Whether the client can be removed: nothing uses it.
    var canRemoveClient: Bool {
        !installation.isRunning && !states.values.contains { [.connecting, .connected, .disconnecting].contains($0) }
    }

    // MARK: - Connect

    /// Has the machine's server listen, starts the client on it and waits
    /// until it has the device.
    func connect(_ machine: Path) async -> Outcome {
        guard state(of: machine) == .disconnected else {
            return .finished
        }
        states[machine] = .connecting
        guard let app = await installer.find()?.app else {
            states[machine] = .disconnected
            return .needsClient
        }
        let service = machines.service(machine)
        do {
            guard let boot = await machines.guestBoot(machine) else {
                throw VPhoneLaunchpadUSBService.Failure.unavailable(.starting)
            }
            let endpoint = try await service.open()
            let started = try await start(app, endpoint, log: machines.log(machine))
            connections[machine] = Connection(client: started, boot: boot)
            if isClosing {
                throw CancellationError()
            }
            try await waitUntilAttached(machine, started, service)
            states[machine] = .connected
            Task { [weak self] in
                _ = await started.wait()
                await self?.clientDidExit(machine, started)
            }
        } catch {
            await end(machine)
            // A machine that stopped meanwhile says so itself.
            if !isClosing, machines.running().contains(machine) {
                states[machine] = .disconnected
                machines.report(VPhoneLaunchpadError(
                    String(localized: "Unable to Connect \(machine.name) to This Mac"),
                    detail: VPhoneLaunchpadError.message(for: Self.presented(error)),
                ))
            } else {
                states[machine] = nil
            }
        }
        return .finished
    }

    /// Off the main actor: it checks the app's signature.
    private func start(
        _ app: URL,
        _ endpoint: VPhoneLaunchpadUSBService.Endpoint,
        log: URL,
    ) async throws -> VPhoneLaunchpadUSBClientProcess {
        let identity = installer.identity
        return try await Task.detached {
            try VPhoneLaunchpadUSBClientProcess(app: app, identity: identity, endpoint: endpoint, log: log)
        }.value
    }

    private func waitUntilAttached(
        _ machine: Path,
        _ client: VPhoneLaunchpadUSBClientProcess,
        _ service: VPhoneLaunchpadUSBService,
    ) async throws {
        let deadline = ContinuousClock.now + attachTimeout
        while ContinuousClock.now < deadline {
            guard client.isRunning else {
                throw await Self.failure(of: client)
            }
            if try await service.status().isAttached {
                return
            }
            guard machines.running().contains(machine) else {
                throw CancellationError()
            }
            try await Task.sleep(for: .milliseconds(250))
        }
        throw VPhoneLaunchpadError(String(localized: "macOS did not recognize the machine in time. Try again."))
    }

    private static func failure(of client: VPhoneLaunchpadUSBClientProcess) async -> VPhoneLaunchpadError {
        // It ends itself with 0, 1 or 2; SIGKILL is macOS refusing to run it.
        if await client.wait() == SIGKILL {
            return VPhoneLaunchpadError(String(localized: "macOS did not allow the USB client to run. See Privacy & Security in System Settings, then try again."))
        }
        return VPhoneLaunchpadError(
            String(localized: "The USB client ended before the machine was connected. Try again."),
            detail: client.lastLine,
        )
    }

    private static func presented(_ error: any Error) -> any Error {
        switch error {
        case let problem as VPhoneLaunchpadUSBClientProblem:
            problem.presented
        case let failure as VPhoneLaunchpadUSBService.Failure:
            switch failure {
            case .unsupported: VPhoneLaunchpadError(unsupportedMessage)
            case let .unavailable(obstacle): VPhoneLaunchpadError(obstacle.message)
            case let .invalidReply(reply):
                VPhoneLaunchpadError(String(localized: "The machine sent an unexpected reply. Try again."), detail: reply)
            }
        default: error
        }
    }

    static var unsupportedMessage: String {
        String(localized: "This machine’s Core Bundle cannot connect to the Mac over USB. Change it to a newer version, then restart the machine.")
    }

    // MARK: - Disconnect

    func disconnect(_ machine: Path) async {
        guard states[machine] == .connected else {
            return
        }
        states[machine] = .disconnecting
        await end(machine)
        states[machine] = .disconnected
    }

    /// Ends the client, which detaches the device, then closes the server,
    /// which also drops a client Launchpad did not start.
    private func end(_ machine: Path) async {
        if let connection = connections.removeValue(forKey: machine) {
            await connection.client.stop()
        }
        try? await machines.service(machine).close()
    }

    /// For quitting. Only the clients: a machine that keeps running closes its
    /// server when the client is gone.
    func disconnectAll() async {
        isClosing = true
        monitor?.cancel()
        monitor = nil
        installTask?.cancel()
        _ = await installTask?.value
        let clients = connections.values.map(\.client)
        connections = [:]
        await withTaskGroup(of: Void.self) { group in
            for client in clients {
                group.addTask { await client.stop(timeout: .seconds(3)) }
            }
        }
        states = [:]
    }

    /// The client ended by itself. That is no news when the guest stopped or
    /// restarted; otherwise the user hears of it. The device is gone before
    /// vphoned is, so this waits before it asks which boot the guest runs.
    private func clientDidExit(_ machine: Path, _ client: VPhoneLaunchpadUSBClientProcess) async {
        guard let connection = connections[machine], connection.client === client else {
            return
        }
        connections[machine] = nil
        states[machine] = .disconnected
        try? await Task.sleep(for: exitGrace)
        // A vphoned that does not answer is a guest on its way down or up.
        guard !isClosing, machines.running().contains(machine),
              let boot = await machines.guestBoot(machine), abs(boot - connection.boot) < 1,
              machines.running().contains(machine)
        else {
            return
        }
        machines.report(VPhoneLaunchpadError(
            String(localized: "\(machine.name) Is No Longer Connected to This Mac"),
            detail: client.lastLine,
        ))
    }

    // MARK: - Monitor

    /// Follows the running machines while Launchpad runs.
    func startMonitoring() {
        guard monitor == nil else {
            return
        }
        monitor = Task { [weak self, pollInterval] in
            while !Task.isCancelled {
                await self?.refresh()
                try? await Task.sleep(for: pollInterval)
            }
        }
    }

    /// One look at every running machine.
    func refresh() async {
        let running = machines.running()
        for machine in Set(states.keys).union(connections.keys).subtracting(running) {
            // A client whose machine is gone ends by itself; this is for one
            // that does not.
            if let connection = connections.removeValue(forKey: machine) {
                await connection.client.stop()
            }
            if states[machine] != .connecting {
                states[machine] = nil
            }
        }
        await withTaskGroup(of: Void.self) { group in
            for machine in running {
                group.addTask { await self.refresh(machine) }
            }
        }
    }

    private func refresh(_ machine: Path) async {
        let before = states[machine] ?? .unavailable(nil)
        // `connect` and `disconnect` follow the others themselves.
        guard before != .connecting, before != .disconnecting else {
            return
        }
        let found = await currentState(machine, before)
        // The user may have connected or disconnected it meanwhile.
        guard (states[machine] ?? .unavailable(nil)) == before, machines.running().contains(machine), found != before else {
            return
        }
        if let client = connections[machine]?.client {
            // One that lost the device ends by itself, and `clientDidExit` has
            // the news.
            for _ in 0 ..< 20 where client.isRunning {
                try? await Task.sleep(for: .milliseconds(100))
            }
            guard client.isRunning, states[machine] == .connected else {
                return
            }
        }
        if before == .connected {
            states[machine] = .disconnecting
            await end(machine)
        }
        states[machine] = found
    }

    private func currentState(_ machine: Path, _ before: State) async -> State {
        let status: VPhoneLaunchpadUSBService.Status
        do {
            status = try await machines.service(machine).status()
        } catch VPhoneLaunchpadUSBService.Failure.unsupported {
            return .unsupported
        } catch {
            // A machine that just started has no socket yet. A connection
            // lasts until its client ends.
            return before == .connected && connections[machine] != nil ? .connected : .unavailable(nil)
        }
        guard status.isAvailable else {
            return .unavailable(status.obstacle)
        }
        // Another program may have attached it.
        return status.isAttached ? .connected : .disconnected
    }

    // MARK: - Client

    /// Downloads, checks and installs the client. True once it is there;
    /// otherwise `installation` holds the error, or nothing when canceled.
    func installClient() async -> Bool {
        if let installTask {
            let isInstalled = await installTask.value
            // One that was canceled only had to clean up.
            guard installTask.isCancelled, !isInstalled else {
                return isInstalled
            }
        }
        let task = Task { await performInstall() }
        installTask = task
        defer {
            if installTask == task {
                installTask = nil
            }
        }
        return await task.value
    }

    private func performInstall() async -> Bool {
        installation = Installation(step: .download)
        defer { hasOwnClient = installer.hasOwnApp }
        do {
            _ = try await installer.install { step in
                DispatchQueue.main.async { MainActor.assumeIsolated { self.installation.step = step } }
            } progress: { received in
                DispatchQueue.main.async { MainActor.assumeIsolated { self.installation.received = received } }
            }
            installation = Installation()
            return true
        } catch is CancellationError {
            installation = Installation()
        } catch {
            installation.error = (error as? VPhoneLaunchpadUSBClientProblem)?.presented
                ?? VPhoneLaunchpadError(String(localized: "Unable to install the USB client. Try again."), detail: error.localizedDescription)
        }
        return false
    }

    func cancelInstall() {
        installTask?.cancel()
    }

    func forgetInstallation() {
        if !installation.isRunning {
            installation = Installation()
        }
    }

    /// Removes Launchpad's own copy of the client, not one the user installed.
    func removeClient() {
        guard canRemoveClient else {
            return
        }
        do {
            try installer.remove()
        } catch {
            machines.report(VPhoneLaunchpadError(String(localized: "Unable to Remove the USB Client"), detail: error.localizedDescription))
        }
        hasOwnClient = installer.hasOwnApp
    }

    #if DEBUG
        func applyPreview(_ states: [Path: State] = [:], installation: Installation = Installation(), hasOwnClient: Bool = false) {
            self.states = states
            self.installation = installation
            self.hasOwnClient = hasOwnClient
        }
    #endif
}
