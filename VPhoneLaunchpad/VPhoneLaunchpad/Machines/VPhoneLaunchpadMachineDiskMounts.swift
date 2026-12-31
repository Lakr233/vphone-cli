import Foundation
import Observation

enum VPhoneLaunchpadMachineDiskMountStateError: Error, Equatable {
    case stopping
    case alreadyMounted
    case notMounted
}

/// Tracks mounted guest disks and their in-flight mount/unmount transitions so
/// quitting Launchpad waits for active transitions to finish and unmounts any
/// newly completed mount before the app exits.
@MainActor
@Observable
final class VPhoneLaunchpadMachineDiskMounts<Machine: Hashable & Sendable, Session: Sendable> {
    private(set) var sessions: [Machine: Session] = [:]
    private var transitions: [Machine: Task<Void, Never>] = [:]
    private(set) var isStopping = false

    func isMounted(_ machine: Machine) -> Bool {
        sessions[machine] != nil
    }

    func isChanging(_ machine: Machine) -> Bool {
        transitions[machine] != nil
    }

    var hasActiveMounts: Bool {
        !sessions.isEmpty || !transitions.isEmpty
    }

    func mount(
        _ machine: Machine,
        perform: @escaping @Sendable () async throws -> Session,
    ) async throws -> Session {
        guard !isStopping else {
            throw VPhoneLaunchpadMachineDiskMountStateError.stopping
        }
        guard transitions[machine] == nil, sessions[machine] == nil else {
            throw VPhoneLaunchpadMachineDiskMountStateError.alreadyMounted
        }

        var outcome: Result<Session, any Error>?
        let task = Task { @MainActor in
            defer { transitions[machine] = nil }
            do {
                let session = try await perform()
                sessions[machine] = session
                outcome = .success(session)
            } catch {
                outcome = .failure(error)
            }
        }
        transitions[machine] = task
        await task.value
        return try outcome!.get()
    }

    func unmount(
        _ machine: Machine,
        force: Bool = false,
        perform: @escaping @Sendable (Session, Bool) async throws -> Void,
    ) async throws {
        guard let session = sessions[machine], transitions[machine] == nil else {
            throw VPhoneLaunchpadMachineDiskMountStateError.notMounted
        }

        var failure: (any Error)?
        let task = Task { @MainActor in
            defer { transitions[machine] = nil }
            do {
                try await perform(session, force)
                sessions[machine] = nil
            } catch {
                failure = error
            }
        }
        transitions[machine] = task
        await task.value
        if let failure {
            throw failure
        }
    }

    func unmountAll(
        perform: @escaping @Sendable (Session, Bool) async throws -> Void,
    ) async {
        isStopping = true
        while !transitions.isEmpty || !sessions.isEmpty {
            let inFlight = Array(transitions.values)
            for task in inFlight {
                await task.value
            }
            let remaining = Array(sessions.keys)
            guard !remaining.isEmpty else {
                break
            }
            for machine in remaining {
                try? await unmount(machine, force: true, perform: perform)
            }
            if transitions.isEmpty, Set(sessions.keys) == Set(remaining) {
                break
            }
        }
    }
}
