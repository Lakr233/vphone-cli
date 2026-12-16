import Foundation

@main
@MainActor
final class MachineRefreshTests {
    private var live = true
    private var reported = true
    private var scans = 0
    private var resume: CheckedContinuation<Void, Never>?

    static func main() async {
        await MachineRefreshTests().run()
    }

    private func scan() async {
        let sampled = live
        scans += 1
        if scans == 1 {
            await withCheckedContinuation { resume = $0 }
        }
        reported = sampled
    }

    /// Suspend a scan after it sampled a running VM but before it publishes
    /// its disk holders. Stop must wait for a newer sample before replying.
    private func run() async {
        let refresh = VPhoneLaunchpadMachineRefresh()
        let first = refresh.schedule(scan)
        while resume == nil { await Task.yield() }
        let tick = refresh.schedule(periodic: true, scan)
        live = false
        let stop = refresh.schedule(scan)
        let list = refresh.schedule(scan)
        resume?.resume()
        await stop.value
        guard !reported else {
            print("FAIL: stop returned running after guest exit")
            exit(1)
        }
        await first.value
        await list.value
        await tick.value
        precondition(!reported && scans == 2, "The old sample must not overwrite the new one")
        precondition(stop == list, "Overlapping requests should share one pending pass")
        precondition(first == tick, "A timer tick should not schedule a second pass")

        live = true
        await refresh.schedule(scan).value
        precondition(reported && scans == 3, "The next launch needs a fresh sample")
        print("Machine refresh tests passed")
    }
}
