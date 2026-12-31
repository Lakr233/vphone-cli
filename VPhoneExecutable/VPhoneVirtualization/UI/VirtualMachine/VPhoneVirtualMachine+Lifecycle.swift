import CoreGraphics
import Foundation
import os
import VPhoneCoreKit

extension VPhoneVirtualMachine {
    // MARK: - Memory Balloon

    /// VirtIO memory balloon activation rule.
    static func isBalloonActive(options: Options, bundleURL: URL) -> Bool {
        !options.isDFU
            && options.supportsVirtioMemoryBalloon
            && VPhoneVirtioMemoryBalloonDevice.bundleSupportsPatchedBalloon(at: bundleURL)
    }

    enum BalloonUnavailableError: LocalizedError, CustomStringConvertible {
        case notConfigured(UInt64)
        case unsupportedGuestFamily(VPhoneGuestDevice.Family)

        var errorDescription: String? {
            switch self {
            case let .notConfigured(memBytes):
                "VirtIO memory balloon is not active on this VM (max \(memBytes / (1024 * 1024)) MB; "
                    + "run `vphone-cli cfw update-kernel` to install \(VPhoneVirtioMemoryBalloonDevice.kernelPatchIdentifier))."
            case let .unsupportedGuestFamily(family):
                "VirtIO memory balloon is not supported for \(family.osName) guests."
            }
        }

        var description: String { errorDescription ?? "VirtIO memory balloon unavailable" }
    }

    func startBalloonMonitoring() {
        guard balloonSupported, hostPressureSource == nil else { return }
        let source = DispatchSource.makeMemoryPressureSource(
            eventMask: [.normal, .warning, .critical],
            queue: .main,
        )
        source.setEventHandler { [weak self, weak source] in
            guard let self, let source else { return }
            let data = source.data
            let level: VPhoneVirtioMemoryBalloonDevice.HostPressureLevel = if data.contains(.critical) {
                .critical
            } else if data.contains(.warning) {
                .warning
            } else {
                .normal
            }
            if self.hostPressure != level {
                self.hostPressure = level
                print("[balloon] Host memory pressure -> \(level.rawValue)")
            }
        }
        source.activate()
        hostPressureSource = source
    }

    func stopBalloonMonitoring() {
        hostPressureSource?.cancel()
        hostPressureSource = nil
    }

    var balloonStatus: [String: Any] {
        if balloonSupported {
            let hv = hypervisorBackend
            let snap = hv.balloonQuery()
            let totalMB = Int(memorySize / (1024 * 1024))
            let inflatedBytes = snap.inflatedPages * VPhoneVirtioMemoryBalloonDevice.virtioPageSize
            let inflatedMB = Double(inflatedBytes) / Double(1024 * 1024)
            var dict: [String: Any] = [
                "supported": true,
                "driver_ready": hv.isRunning,
                "auto": snap.autoMode,
                "memory_mb": totalMB,
                "target_mb": Int(snap.targetMB),
                "actual_guest_mb": Int(snap.currentMB),
                "inflated_mb": inflatedMB,
                "actual_pfns": Int(snap.inflatedPages),
                "inflated_pages_16k": Int(snap.inflatedPages / VPhoneVirtioMemoryBalloonDevice.pfnsPerHostPage),
                "madvise_free_pages_16k": snap.reclaimed16K,
                "host_pressure": hostPressure.rawValue,
            ]
            if snap.minMB > 0 {
                dict["min_mb"] = Int(snap.minMB)
            }
            return dict
        }
        let reason = if !balloonEligibleForGuestFamily {
            "VirtIO memory balloon is disabled for \(guestFamily.osName) guests"
        } else {
            "kernel-cfw-virtio_balloon not present in PatchReceipt.plist (run `vphone-cli cfw update-kernel`)"
        }
        return [
            "supported": false,
            "driver_ready": false,
            "memory_mb": Int(memorySize / (1024 * 1024)),
            "reason": reason,
        ]
    }

    func applyBalloonControl(
        targetMB: Int?,
        minMB: Int?,
        clearMin: Bool,
        auto: Bool?,
        reclaimNow _: Bool,
    ) async throws -> [String: Any] {
        guard balloonEligibleForGuestFamily else {
            throw BalloonUnavailableError.unsupportedGuestFamily(guestFamily)
        }
        guard balloonSupported else {
            throw BalloonUnavailableError.notConfigured(memorySize)
        }
        let maxMB = Int(memorySize / (1024 * 1024))
        let minAllowedMB = Int(VPhoneVirtualMachineManifest.minimumAllowedElasticMemorySize / (1024 * 1024))
        if let targetMB, targetMB < minAllowedMB || targetMB > maxMB {
            throw VPhoneVirtioMemoryBalloonDevice.BalloonControlError.invalidTargetMB(
                targetMB, minMB: minAllowedMB, maxMB: maxMB,
            )
        }
        if let minMB, minMB != 0, minMB < minAllowedMB || minMB > maxMB {
            throw VPhoneVirtioMemoryBalloonDevice.BalloonControlError.invalidFloorMB(
                minMB, minMB: minAllowedMB, maxMB: maxMB,
            )
        }
        let resolvedTarget: Int64 = targetMB.map { Int64($0) } ?? -1
        let resolvedMin: Int64 = if clearMin || minMB == 0 {
            0
        } else if let minMB {
            Int64(minMB)
        } else {
            -1
        }
        let resolvedAuto: Int32 = if let auto {
            auto ? 1 : 0
        } else if targetMB != nil {
            0
        } else if minMB != nil || clearMin {
            1
        } else {
            -1
        }
        try hypervisorBackend.balloonConfigure(targetMB: resolvedTarget, minMB: resolvedMin, auto: resolvedAuto)
        return balloonStatus
    }

    // MARK: - Battery

    /// Update the synthetic battery charge and power state at runtime.
    func setBattery(charge: Double, externalPower: Bool, isCharging: Bool) {
        guard hasInternalBattery else { return }
        hypervisorBackend.setBattery(
            charge: charge,
            externalPower: externalPower,
            isCharging: externalPower && isCharging,
        )
    }

    /// Update the synthetic battery charge and connectivity tag at runtime.
    /// - Parameters:
    ///   - charge: Battery percentage (0.0–100.0).
    ///   - connectivity: 1 = charging, 2 = unplugged, 3 = plugged in (not charging).
    ///   - isCharging: Explicit charging flag override when known.
    func setBattery(charge: Double, connectivity: Int, isCharging: Bool? = nil) {
        let externalPower = connectivity == 1 || connectivity == 3
        let defaultCharging = connectivity == 1 && charge < 100.0
        setBattery(
            charge: charge,
            externalPower: externalPower,
            isCharging: isCharging ?? defaultCharging,
        )
    }

    // MARK: - Pause

    /// Posted with the VM as object whenever `isPaused` changes: as `pause()`
    /// starts, and once `resume()` has let the guest run.
    static let pauseDidChangeNotification = Notification.Name("VPhoneVirtualMachinePauseDidChange")

    enum PauseError: LocalizedError, CustomStringConvertible {
        case notRunning
        case busy
        case memoryDump

        var errorDescription: String? {
            switch self {
            case .notRunning: "The guest is not running, so it cannot be paused."
            case .busy: "The guest is already being paused or resumed."
            case .memoryDump: "A memory dump of this machine is being saved. Try again once it has finished."
            }
        }

        var description: String { errorDescription ?? "pause failed" }
    }

    var canPauseSession: Bool {
        hypervisorBackend.isRunning && !hypervisorBackend.isPaused
    }

    /// Stops every vCPU and the guest's devices; nothing in the guest runs
    /// until `resume()`. Its clocks stand still too, so no watchdog sees the
    /// time go by. Pausing a paused guest does nothing.
    func pause() async throws {
        // Checked first: `isPaused` is already set while a pause is on its way.
        guard !isChangingPause else { throw PauseError.busy }
        guard !isPaused else { return }
        guard !VPhoneMemoryDump.isSaving(self) else { throw PauseError.memoryDump }
        guard canPauseSession else { throw PauseError.notRunning }
        isChangingPause = true
        defer { isChangingPause = false }
        await releasesHeldInputBeforePause?()
        guard canPauseSession else { throw PauseError.notRunning }
        // Guest requests are refused from here, before the vCPUs stop: one
        // sent in between would wait out the whole pause.
        isPaused = true
        NotificationCenter.default.post(name: Self.pauseDidChangeNotification, object: self)
        do {
            let hv = hypervisorBackend
            try await Task.detached(priority: .userInitiated) { try hv.pause() }.value
        } catch {
            isPaused = false
            NotificationCenter.default.post(name: Self.pauseDidChangeNotification, object: self)
            throw error
        }
        pausedSince = Date()
        print("[vphone] Guest paused")
    }

    /// Lets a guest paused with `pause()` run on where it stopped. Resuming
    /// a guest that runs does nothing.
    func resume() async throws {
        guard !isChangingPause else { throw PauseError.busy }
        guard isPaused else { return }
        guard !VPhoneMemoryDump.isSaving(self) else { throw PauseError.memoryDump }
        isChangingPause = true
        defer { isChangingPause = false }
        let hv = hypervisorBackend
        try await Task.detached(priority: .userInitiated) { try hv.resume() }.value
        isPaused = false
        let seconds = pausedSince.map { Date().timeIntervalSince($0) } ?? 0
        pausedSince = nil
        print(String(format: "[vphone] Guest resumed after %.1f s", seconds))
        NotificationCenter.default.post(name: Self.pauseDidChangeNotification, object: self)
        NotificationCenter.default.post(name: VPhoneMemoryDump.guestResumedNotification, object: nil)
    }

    /// `resume()` for a stop, restart or shutdown that needs the guest to
    /// answer: a pause or resume on its way, or a memory dump, is waited for
    /// first instead of refused. A dump is not cut short by the stop that
    /// follows: the guest cannot shut down while the dump holds it paused.
    func resumeWhenSettled() async throws {
        if VPhoneMemoryDump.isSaving(self) {
            print("[vphone] Waiting for the memory dump to finish")
        }
        while isChangingPause || VPhoneMemoryDump.isSaving(self) {
            try await Task.sleep(for: .milliseconds(100))
        }
        try await resume()
    }

    /// `pause` and `resume` as the control socket reports them.
    var pauseStatus: [String: Any] {
        var status: [String: Any] = ["paused": isPaused]
        if let pausedSince {
            status["paused_seconds"] = VPhoneMemoryDump.tenths(Date().timeIntervalSince(pausedSince))
        }
        return status
    }

    static func describe(
        _ plan: VPhoneNetworkPlan,
        leasedGuestAddress: VPhoneIPv4Address? = nil,
    ) -> String {
        var parts = switch plan.attachment {
        case .none: ["none"]
        case .sharedNAT: ["nat"]
        case let .tunnel(configuration):
            ["tunnel(\(leasedGuestAddress ?? configuration.guestAddress)/\(configuration.prefixLength) via \(configuration.hostAddress))"]
        }
        if let mac = plan.macAddress {
            parts.append("mac \(mac)")
        }
        if case .manual = plan.guestIPv4 {
            parts.append("guest \(plan.guestIPv4!)")
        }
        if !plan.portForwards.isEmpty {
            parts.append("forwards \(plan.portForwards.map(\.description).joined(separator: ", "))")
        }
        if let name = plan.localHostName {
            parts.append("mdns \(name).local")
        }
        if plan.attachment != .none, !plan.reachesPeers {
            parts.append("nat-peers off")
        }
        if let link = plan.hostLink {
            parts.append("host-link 127.0.0.1:\(link.port) for \(link.macAddress)/\(link.prefixLength)")
        }
        return parts.joined(separator: "  ")
    }

    // MARK: - Start

    @MainActor
    func start(forceDFU: Bool) async throws {
        // Start draining before the VM touches the NIC, or the guest's first
        // DHCP request is sent into a socket nobody is reading.
        userspaceNetwork?.start()

        let hv = hypervisorBackend
        print("[vphone] Starting\(forceDFU ? " DFU" : "")...")
        try hv.start()
        if !forceDFU, needsSnapshotNetworkLinkBounce, hv.hasNetworkDevice, hv.isNetworkLinkUp {
            try? hv.setNetworkLink(up: false)
            userspaceNetwork?.clearPendingFrames()
            try? await Task.sleep(for: .milliseconds(150))
            try? hv.setNetworkLink(up: true)
            if let leased = userspaceNetwork?.configuration.guestAddress {
                print("[vphone] Bounced network link after snapshot load for DHCP lease \(leased)")
            }
        }
        if forceDFU {
            print("[vphone] VM started in DFU mode - \(VPhoneHypervisorBootPlanner.usbSocketEnvironmentVariable)=\(hv.usbSocketPath)")
        } else {
            print("[vphone] VM started - booting normally")
        }
        if FileManager.default.fileExists(atPath: hv.usbmuxdSocketPath) {
            let assignment = VPhoneHypervisorBootPlanner.usbmuxdEnvironmentAssignment(
                in: URL(fileURLWithPath: hv.usbmuxdSocketPath).deletingLastPathComponent(),
            )
            print("[vphone] Full-SIP usbmuxd: \(assignment)")
        }
        if let port = hv.gdbDebugPort {
            print("[vphone] Kernel GDB debug stub listening on tcp://127.0.0.1:\(port)")
        }
    }

    // MARK: - Exit Handling

    nonisolated func setControlSocket(_ entry: VPhoneUnixSocket.BoundPath?) {
        controlSocket.withLock { $0 = entry }
    }

    nonisolated func setHypervisorRebootHandler(_ handler: (@Sendable () -> Void)?) {
        hypervisorRebootHandler.withLock { $0 = handler }
    }

    nonisolated func unlinkControlSocket() {
        let entry = controlSocket.withLock { entry -> VPhoneUnixSocket.BoundPath? in
            defer { entry = nil }
            return entry
        }
        entry?.unlinkIfUnchanged()
    }

    /// A guest that stops by itself (PSCI SYSTEM_OFF) ends the process in
    /// `handleHypervisorExit` without destroying the session, and destroying it
    /// is what unlinks the vsock listener sockets. Left behind by a VM that ran
    /// under sudo (`vm create`'s first boot), a 0755 root socket refuses this
    /// user's `connect` with EACCES, which the launch gate takes for a VM still
    /// running (`VPhoneBundleActivity.controlSocketIsLive`).
    nonisolated func unlinkGuestSockets() {
        _ = unlink(hypervisorBackend.controlSocketPath)
        _ = unlink(hypervisorBackend.cameraSocketPath)
        _ = unlink(hypervisorBackend.usbSocketPath)
        _ = unlink(hypervisorBackend.usbmuxdSocketPath)
    }

    nonisolated func handleHypervisorExit(code: Int32, reason: String?) {
        guard !suppressExitCallback.withLock({ $0 }) else { return }
        if code == 0, reason == "reboot", let handler = hypervisorRebootHandler.withLock({ $0 }) {
            print("[vphone] Guest requested reboot (PSCI_SYSTEM_RESET); restarting Hypervisor session...")
            handler()
            return
        }
        unlinkControlSocket()
        unlinkGuestSockets()
        if code == 0 {
            print("[vphone] Guest stopped\(reason.map { " (\($0))" } ?? "")")
        } else {
            print("[vphone] Stopped with error (code \(code))\(reason.map { ": \($0)" } ?? "")")
        }
        let status = code == 0 ? EXIT_SUCCESS : EXIT_FAILURE
        // Tear down the Hypervisor session on the main thread (joining this vCPU
        // thread) before the final shader-cache checkpoint so `PGDevice` stops
        // and flushes `ParavirtualizedGraphicsGPUTask` caches, and any remote
        // disk writes are flushed before process exit.
        let backend = hypervisorBackend
        let remoteDisk = backend.hasRemoteDisk
        let dfuMode = isDFU
        DispatchQueue.main.async {
            if remoteDisk {
                print("[vphone] Writing back the remote disk")
            }
            backend.destroyForProcessExit()
            if !dfuMode {
                self.finishShaderCache(releaseLock: true)
            }
            let exitCode = remoteDisk && VPhoneHypervisorBackend.lostDiskWrites()
                ? VPhoneHypervisorBackend.lostDiskWritesExitCode
                : status
            fflush(stdout)
            fflush(stderr)
            _Exit(exitCode)
        }
    }

    nonisolated func finishShaderCache(releaseLock: Bool = false) {
        let session = shaderCache.withLock { current -> VPhoneShaderCache.Session? in
            let active = current
            if releaseLock {
                current = nil
            }
            return active
        }
        guard let session else { return }
        do { try session.checkpoint() }
        catch { print("[vphone] Cannot save shader cache: \(error)") }
        if releaseLock {
            session.close()
        }
    }
}
