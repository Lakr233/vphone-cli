import Foundation

@main
@MainActor
final class MachineRefreshTests {
    static func main() async {
        await testOverlappingStopAndCoalescing()
        await testThreeWaveOverlappingMutation()
        await testCallerCancellationIsolation()
        print("Machine refresh tests passed")
    }

    /// Suspend a scan after it sampled a running VM but before it publishes
    /// its disk holders. Stop must wait for a newer sample before replying.
    private static func testOverlappingStopAndCoalescing() async {
        @MainActor
        final class Harness {
            var live = true
            var reported = true
            var scans = 0
            var resume: CheckedContinuation<Void, Never>?

            func scan() async {
                let sampled = live
                scans += 1
                if scans == 1 {
                    await withCheckedContinuation { resume = $0 }
                }
                reported = sampled
            }
        }

        let harness = Harness()
        let refresh = VPhoneLaunchpadMachineRefresh { await harness.scan() }
        let first = refresh.schedule()
        while harness.resume == nil { await Task.yield() }
        let tick = refresh.schedule(periodic: true)
        harness.live = false
        let stop = refresh.schedule()
        let list = refresh.schedule()
        harness.resume?.resume()
        await stop.value
        guard !harness.reported else {
            print("FAIL: stop returned running after guest exit")
            exit(1)
        }
        await first.value
        await list.value
        await tick.value
        precondition(!harness.reported && harness.scans == 2, "The old sample must not overwrite the new one")
        precondition(stop == list, "Overlapping requests should share one pending pass")
        precondition(first == tick, "A timer tick should not schedule a second pass")

        harness.live = true
        await refresh.schedule().value
        precondition(harness.reported && harness.scans == 3, "The next launch needs a fresh sample")
    }

    /// While Scan 2 (the queued fresh pass) is itself suspended mid-sample,
    /// another mutation arrives: a periodic tick must reuse Scan 2, whereas an
    /// explicit refresh must queue Scan 3 and observe the newer mutation.
    private static func testThreeWaveOverlappingMutation() async {
        @MainActor
        final class Harness {
            var generation = 1
            var reported = 0
            var scans = 0
            var resumeScan1: CheckedContinuation<Void, Never>?
            var resumeScan2: CheckedContinuation<Void, Never>?

            func scan() async {
                let sampled = generation
                scans += 1
                switch scans {
                case 1:
                    await withCheckedContinuation { resumeScan1 = $0 }
                case 2:
                    await withCheckedContinuation { resumeScan2 = $0 }
                default:
                    break
                }
                reported = sampled
            }
        }

        let harness = Harness()
        let refresh = VPhoneLaunchpadMachineRefresh { await harness.scan() }

        let wave1 = refresh.schedule()
        while harness.resumeScan1 == nil { await Task.yield() }

        harness.generation = 2
        let wave2 = refresh.schedule()
        precondition(wave2 != wave1, "Mutation during Scan 1 must queue Scan 2")

        harness.resumeScan1?.resume()
        while harness.resumeScan2 == nil { await Task.yield() }
        precondition(harness.scans == 2, "Scan 2 should now be active")

        let tickDuringWave2 = refresh.schedule(periodic: true)
        precondition(tickDuringWave2 == wave2, "Periodic tick during Scan 2 must reuse Scan 2")

        harness.generation = 3
        let wave3 = refresh.schedule()
        let wave3CoWaiter = refresh.schedule()
        precondition(wave3 != wave2, "Mutation during Scan 2 must queue Scan 3 instead of reusing Scan 2")
        precondition(wave3CoWaiter == wave3, "Concurrent requests during Scan 2 should share Scan 3")

        harness.resumeScan2?.resume()
        await wave3.value
        await wave3CoWaiter.value
        await wave2.value
        await wave1.value
        await tickDuringWave2.value
        precondition(harness.scans == 3, "Expected exactly 3 scans across 3 waves")
        precondition(harness.reported == 3, "Scan 3 must observe and publish the second mutation")
    }

    /// Cancelling one caller task awaiting a scheduled refresh must not cancel
    /// the shared scan for another co-waiter, whether waiting on an active scan
    /// or a queued pending scan.
    private static func testCallerCancellationIsolation() async {
        @MainActor
        final class Harness {
            var generation = 1
            var reported = 0
            var scans = 0
            var sawCancelled = false
            var resumeScan1: CheckedContinuation<Void, Never>?
            var initiatorScheduled = false
            var activeCoWaiterScheduled = false
            var activeCoWaiterFinished = false
            var queuedWaiter1Scheduled = false
            var queuedWaiter2Scheduled = false
            var queuedWaiter2Finished = false

            func scan() async {
                let sampled = generation
                scans += 1
                if Task.isCancelled { sawCancelled = true }
                if scans == 1 {
                    await withCheckedContinuation { resumeScan1 = $0 }
                } else {
                    await Task.yield()
                }
                if Task.isCancelled { sawCancelled = true }
                reported = sampled
            }
        }

        let harness = Harness()
        let refresh = VPhoneLaunchpadMachineRefresh { await harness.scan() }

        let initiator = Task { @MainActor in
            let task = refresh.schedule()
            harness.initiatorScheduled = true
            await task.value
        }
        while harness.resumeScan1 == nil || !harness.initiatorScheduled {
            await Task.yield()
        }

        let activeCoWaiter = Task { @MainActor in
            let task = refresh.schedule(periodic: true)
            harness.activeCoWaiterScheduled = true
            await task.value
            harness.activeCoWaiterFinished = true
        }
        while !harness.activeCoWaiterScheduled { await Task.yield() }

        harness.generation = 2
        let queuedWaiter1 = Task { @MainActor in
            let task = refresh.schedule()
            harness.queuedWaiter1Scheduled = true
            await task.value
        }
        let queuedWaiter2 = Task { @MainActor in
            let task = refresh.schedule()
            harness.queuedWaiter2Scheduled = true
            await task.value
            harness.queuedWaiter2Finished = true
        }
        while !(harness.queuedWaiter1Scheduled && harness.queuedWaiter2Scheduled) {
            await Task.yield()
        }

        // Cancel both the active-scan initiator and one queued co-waiter.
        initiator.cancel()
        queuedWaiter1.cancel()
        await Task.yield()

        harness.resumeScan1?.resume()
        await initiator.value
        await activeCoWaiter.value
        await queuedWaiter1.value
        await queuedWaiter2.value

        precondition(!harness.sawCancelled, "Cancelling a caller task must not cancel the shared scan")
        precondition(harness.activeCoWaiterFinished, "Active-scan co-waiter must complete")
        precondition(harness.queuedWaiter2Finished, "Queued-scan co-waiter must complete")
        precondition(harness.scans == 2 && harness.reported == 2, "Both scans must finish cleanly")
    }
}
