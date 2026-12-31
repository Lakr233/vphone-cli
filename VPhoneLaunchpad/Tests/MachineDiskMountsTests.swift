import Foundation

@main
@MainActor
final class MachineDiskMountsTests {
    private struct DummyError: Error {}

    @MainActor
    private final class MountHarness {
        var releaseMount: CheckedContinuation<String, Error>?
        var unmountCalls: [(String, Bool)] = []
    }

    @MainActor
    private final class UnmountHarness {
        var releaseUnmount: CheckedContinuation<Void, Error>?
        var forceFlags: [Bool] = []
    }

    static func main() async {
        await testQuitWaitsForInFlightMountAndUnmountsIt()
        await testQuitWaitsForInFlightUnmount()
        await testQuitRetriesFailedInFlightUnmountWithForceAndTerminatesIfStillFailing()
        await testNewMountRefusedOnceStopping()
        print("Machine disk mount tests passed")
    }

    private static func testQuitWaitsForInFlightMountAndUnmountsIt() async {
        let mounts = VPhoneLaunchpadMachineDiskMounts<String, String>()
        let harness = MountHarness()

        let mountTask = Task { @MainActor in
            try await mounts.mount("vm-a") {
                try await withCheckedThrowingContinuation { continuation in
                    Task { @MainActor in
                        harness.releaseMount = continuation
                    }
                }
            }
        }

        while harness.releaseMount == nil { await Task.yield() }

        precondition(mounts.isChanging("vm-a"), "Mount should be in flight")
        precondition(mounts.hasActiveMounts, "hasActiveMounts should be true during mount")

        var quitFinished = false
        let quitTask = Task { @MainActor in
            await mounts.unmountAll { session, force in
                await MainActor.run {
                    harness.unmountCalls.append((session, force))
                }
            }
            quitFinished = true
        }

        await Task.yield()
        await Task.yield()
        precondition(!quitFinished, "unmountAll must not return while mount is in progress")

        harness.releaseMount?.resume(returning: "session-a")
        _ = try? await mountTask.value
        await quitTask.value

        precondition(quitFinished, "unmountAll should finish once mount completes and unmounts")
        precondition(
            harness.unmountCalls.count == 1
                && harness.unmountCalls[0].0 == "session-a"
                && harness.unmountCalls[0].1 == true,
            "Expected forced unmount of newly mounted session, got \(harness.unmountCalls)",
        )
        precondition(!mounts.hasActiveMounts, "No active mounts should remain after unmountAll")
    }

    private static func testQuitWaitsForInFlightUnmount() async {
        let mounts = VPhoneLaunchpadMachineDiskMounts<String, String>()
        _ = try! await mounts.mount("vm-b") { "session-b" }

        let harness = UnmountHarness()

        let unmountTask = Task { @MainActor in
            try await mounts.unmount("vm-b", force: false) { _, force in
                await MainActor.run { harness.forceFlags.append(force) }
                try await withCheckedThrowingContinuation { continuation in
                    Task { @MainActor in
                        harness.releaseUnmount = continuation
                    }
                }
            }
        }

        while harness.releaseUnmount == nil { await Task.yield() }
        precondition(mounts.isChanging("vm-b"), "Unmount should be in flight")

        var quitFinished = false
        let quitTask = Task { @MainActor in
            await mounts.unmountAll { _, force in
                await MainActor.run { harness.forceFlags.append(force) }
            }
            quitFinished = true
        }

        await Task.yield()
        await Task.yield()
        precondition(!quitFinished, "unmountAll must wait for in-flight unmount")

        harness.releaseUnmount?.resume()
        try! await unmountTask.value
        await quitTask.value

        precondition(quitFinished, "unmountAll should complete after in-flight unmount finishes")
        precondition(harness.forceFlags == [false], "In-flight unmount should not be duplicated once it succeeds")
        precondition(!mounts.hasActiveMounts, "Session should be cleared")
    }

    private static func testQuitRetriesFailedInFlightUnmountWithForceAndTerminatesIfStillFailing() async {
        // Part A: in-flight non-force unmount fails -> unmountAll retries with force == true and succeeds.
        let mountsA = VPhoneLaunchpadMachineDiskMounts<String, String>()
        _ = try! await mountsA.mount("vm-c") { "session-c" }

        let harnessA = UnmountHarness()

        let failTask = Task { @MainActor in
            try await mountsA.unmount("vm-c", force: false) { _, force in
                await MainActor.run { harnessA.forceFlags.append(force) }
                try await withCheckedThrowingContinuation { continuation in
                    Task { @MainActor in
                        harnessA.releaseUnmount = continuation
                    }
                }
            }
        }

        while harnessA.releaseUnmount == nil { await Task.yield() }

        let quitTaskA = Task { @MainActor in
            await mountsA.unmountAll { _, force in
                await MainActor.run { harnessA.forceFlags.append(force) }
            }
        }

        await Task.yield()
        harnessA.releaseUnmount?.resume(throwing: DummyError())
        _ = try? await failTask.value
        await quitTaskA.value

        precondition(
            harnessA.forceFlags == [false, true],
            "Expected retry with force=true after non-force failure, got \(harnessA.forceFlags)",
        )
        precondition(!mountsA.hasActiveMounts, "Session should be cleared after forced retry succeeded")

        // Part B: even forced unmount fails -> unmountAll tries once and breaks instead of spinning forever.
        let mountsB = VPhoneLaunchpadMachineDiskMounts<String, String>()
        _ = try! await mountsB.mount("vm-d") { "session-d" }
        let harnessB = UnmountHarness()
        await mountsB.unmountAll { _, force in
            await MainActor.run { harnessB.forceFlags.append(force) }
            throw DummyError()
        }
        precondition(
            harnessB.forceFlags == [true],
            "Expected unmountAll to stop after failing forced attempt, got \(harnessB.forceFlags)",
        )
    }

    private static func testNewMountRefusedOnceStopping() async {
        let mounts = VPhoneLaunchpadMachineDiskMounts<String, String>()
        await mounts.unmountAll { _, _ in }

        do {
            _ = try await mounts.mount("vm-e") { "session-e" }
            preconditionFailure("Mount after unmountAll must be refused")
        } catch let error as VPhoneLaunchpadMachineDiskMountStateError {
            precondition(error == .stopping, "Expected .stopping error, got \(error)")
        } catch {
            preconditionFailure("Unexpected error: \(error)")
        }
    }
}
