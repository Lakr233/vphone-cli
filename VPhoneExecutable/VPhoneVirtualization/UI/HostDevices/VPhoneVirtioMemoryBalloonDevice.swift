import Darwin
import Foundation
import ObjectiveC
import os
import VPhoneCoreKit

// MARK: - VirtIO Memory Balloon Device

/// Host-side VirtIO traditional memory balloon (`VIRTIO_ID_BALLOON`, deviceID = 5)
/// backed by `VZCustomVirtioDeviceConfiguration`.
///
/// Pairs with the `kernel-cfw-virtio_balloon` guest kernel patch:
/// 1. Fixes `AppleVirtIOBalloonMemory`'s 4 KiB PFN / 16 KiB hardware-page ratio
///    across inflate and deflate (`1:1` reversible without `kIOReturnUnderflow`),
///    and skips `Z_ZERO` on balloon page allocations so boot-time ceiling
///    reservations remain unfaulted in host Stage-2 memory (`0` `ri_phys_footprint`).
/// 2. Applies single-page `madvise(pagePtr, 16384, MADV_FREE)` (`size == PAGE_SIZE`)
///    to every inflated 16 KiB guest page, bypassing XNU's multi-page
///    `phys_attribute_clear_range` bug so Stage-2 `PP_ATTR_MODIFIED` and
///    `vmp_dirty` are cleared by physical `ppnum` for zero-compressor / zero-swap
///    host reclamation.
/// 3. Runs a closed-loop watermark controller combining macOS
///    `DispatchSourceMemoryPressure` with `vphoned`'s `memory.pressure` RPC so
///    guest bursts deflate automatically up to `memorySize` before Jetsam and
///    settle back down to the configured elastic floor afterward.
final class VPhoneVirtioMemoryBalloonDevice: @unchecked Sendable {
    // MARK: - Constants

    static let virtioDeviceIDBalloon: UInt16 = 5
    static let pciClassMemoryController: UInt8 = 0x05
    static let pciSubclassRAM: UInt8 = 0x00
    static let virtioBalloonFeatureMustTellHost: UInt32 = 1 << 0
    static let virtioPageSize: UInt64 = 0x1000
    static let hostPageSize: UInt64 = 0x4000
    static let pfnsPerHostPage: UInt64 = hostPageSize / virtioPageSize
    /// `usualDRAMBase` (`0x70A0_0000`) and all integer-MiB guest RAM sizes are
    /// exact multiples of 2 MiB (`0x20_0000`, 128 × 16 KiB pages).
    private static let mappingChunkSize: UInt64 = 0x20_0000
    private static let mappingChunkMask: UInt64 = ~(mappingChunkSize - 1)

    static let kernelPatchIdentifier = "kernel-cfw-virtio_balloon"

    enum BalloonControlError: LocalizedError, CustomStringConvertible {
        case invalidTargetMB(Int, minMB: Int, maxMB: Int)
        case invalidFloorMB(Int, minMB: Int, maxMB: Int)

        var errorDescription: String? {
            switch self {
            case let .invalidTargetMB(requested, minMB, maxMB):
                "target_mb (\(requested)) must be between \(minMB) and \(maxMB)"
            case let .invalidFloorMB(requested, minMB, maxMB):
                "min_mb (\(requested)) must be between \(minMB) and \(maxMB) (or 0 to clear)"
            }
        }

        var description: String { errorDescription ?? "invalid balloon request" }
    }

    enum HostPressureLevel: String, Sendable {
        case normal
        case warning
        case critical
    }

    struct Snapshot: Sendable {
        var driverReady = false
        var autoMode = true
        var memorySizeBytes: UInt64
        var minimumFloorBytes: UInt64?
        var targetGuestMemoryBytes: UInt64
        var targetPFNs: UInt32
        var inflatedPages16K = 0
        var madviseFreePages16K: UInt64 = 0
        var madviseErrors: UInt64 = 0
        var inflateBatches: UInt64 = 0
        var deflateBatches: UInt64 = 0
        var hostPressure: HostPressureLevel = .normal
        var guestMemoryStatusLevel: Int?
        var guestVMPressureLevel: Int?
    }

    // MARK: - Properties

    let memorySizeBytes: UInt64
    let minimumAllowedBytes: UInt64
    private let deviceQueue = DispatchQueue(label: "vphone.virtio.balloon")
    private let snapshotLock: OSAllocatedUnfairLock<Snapshot>
    private var delegateProxy: DelegateProxy?

    // State accessed exclusively on `deviceQueue`:
    private var deviceObject: AnyObject?
    private var driverReady = false
    private var autoMode = true
    private var minimumFloorBytes: UInt64?
    private var targetGuestMemoryBytes: UInt64
    private var targetPFNs: UInt32
    private var inflated16KGPAs = Set<UInt64>()
    private var mappingCache: [UInt64: CachedMapping] = [:]
    private var scratchPFNs: [UInt32] = []
    private var madviseFreePages16K: UInt64 = 0
    private var madviseErrors: UInt64 = 0
    private var inflateBatches: UInt64 = 0
    private var deflateBatches: UInt64 = 0
    private var hostPressure: HostPressureLevel = .normal
    private var guestMemoryStatusLevel: Int?
    private var guestVMPressureLevel: Int?
    private var settledTicks = 0
    private var pressureSource: DispatchSourceMemoryPressure?

    // Monitor state owned by startMonitoring / stopMonitoring:
    private struct MonitorContext: @unchecked Sendable {
        weak var control: VPhoneGuestControl?
        let isPaused: @MainActor () -> Bool
    }

    private var monitorContext: MonitorContext?
    private let monitorTaskLock = OSAllocatedUnfairLock<Task<Void, Never>?>(initialState: nil)

    private struct CachedMapping {
        let object: AnyObject
        let base: UnsafeMutableRawPointer
        let length: UInt64
    }

    // MARK: - Patch Receipt Check

    /// Returns true only when `PatchReceipt.plist` inside `bundleURL` records
    /// `kernel-cfw-virtio_balloon` under `Parts.kernelcache.Patches`.
    /// Never activate the balloon against an unpatched stock kernel, whose
    /// `AppleVirtIOBalloonMemory` divides `0x4000` by `1 << PAGE_SHIFT` (`= 1`)
    /// and traps guest RAM on deflate (`kIOReturnUnderflow`).
    static func bundleSupportsPatchedBalloon(at bundleURL: URL) -> Bool {
        let receiptURL = bundleURL.appendingPathComponent("PatchReceipt.plist", isDirectory: false)
        guard (try? VPhoneVirtualMachineManifest.requireRegularFileIfPresent(at: receiptURL)) == true,
              let data = try? Data(contentsOf: receiptURL),
              let plist = (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String: Any],
              let parts = plist["Parts"] as? [String: Any],
              let kernelPart = parts["kernelcache"] as? [String: Any],
              let patches = kernelPart["Patches"] as? [String]
        else { return false }
        return patches.contains(kernelPatchIdentifier)
    }

    // MARK: - Init & Configuration

    init?(memorySizeBytes: UInt64, initialMinimumMemoryBytes: UInt64?) {
        let minAllowed = VPhoneVirtualMachineManifest.minimumAllowedElasticMemorySize
        guard memorySizeBytes >= minAllowed, ObjCRuntime.isAvailable else { return nil }

        let alignedMemory = memorySizeBytes & ~(Self.hostPageSize - 1)
        self.memorySizeBytes = alignedMemory
        minimumAllowedBytes = minAllowed

        let clampedFloor = initialMinimumMemoryBytes.map { raw in
            Self.align16K(min(max(raw, minAllowed), alignedMemory))
        }
        minimumFloorBytes = clampedFloor

        let initialTarget = clampedFloor ?? alignedMemory
        targetGuestMemoryBytes = initialTarget
        let initialBalloonBytes = alignedMemory - initialTarget
        let initialPFNs = UInt32(clamping: initialBalloonBytes / Self.virtioPageSize)
        targetPFNs = initialPFNs

        snapshotLock = OSAllocatedUnfairLock(initialState: Snapshot(
            memorySizeBytes: alignedMemory,
            minimumFloorBytes: clampedFloor,
            targetGuestMemoryBytes: initialTarget,
            targetPFNs: initialPFNs,
        ))
    }

    /// Creates the `VZCustomVirtioDeviceConfiguration` object to attach via
    /// `VZVirtualMachineConfiguration.setCustomVirtioDevices([configObj])`.
    func makeConfiguration() -> AnyObject? {
        guard let config = ObjCRuntime.allocInit("VZCustomVirtioDeviceConfiguration") else {
            return nil
        }

        ObjCRuntime.setUInt16(config, "setDeviceID:", Self.virtioDeviceIDBalloon)
        ObjCRuntime.setUInt8(config, "setPCIClassID:", Self.pciClassMemoryController)
        ObjCRuntime.setUInt8(config, "setPCISubclassID:", Self.pciSubclassRAM)
        ObjCRuntime.setUInt16(config, "setVirtioQueueCount:", 2)

        let existingOpt0 = ObjCRuntime.getUInt32AtIndex(config, "optionalFeaturesAtIndex:", 0)
        ObjCRuntime.setUInt32AtIndex(
            config,
            "setOptionalFeatures:atIndex:",
            existingOpt0 | Self.virtioBalloonFeatureMustTellHost,
            0,
        )

        // Start device-specific config at num_pages = 0 during PCI probe/reset;
        // AppleVirtIOBalloon::start enables config-change MSI-X right before
        // setting DRIVER_OK without polling initial num_pages, so pushing
        // targetPFNs in `handleDidAcceptDriverOk` guarantees a 0 -> targetPFNs
        // config transition and immediate early-boot inflation before launchd.
        guard let dsc = Self.makeDeviceSpecificConfiguration(numPages: 0, actualPages: 0) else {
            return nil
        }
        ObjCRuntime.setObject(config, "setDeviceSpecificConfiguration:", dsc)

        let proxy = DelegateProxy(owner: self)
        guard let provider = ObjCRuntime.makeDelegateProvider(queue: deviceQueue, delegate: proxy) else {
            return nil
        }
        delegateProxy = proxy
        ObjCRuntime.setObject(config, "setProvider:", provider)
        return config
    }

    @discardableResult
    static func attach(configuration: AnyObject, to vmConfiguration: AnyObject) -> Bool {
        let devices = [configuration] as NSArray
        for selName in ["setCustomVirtioDevices:", "_setCustomVirtioDevices:"] {
            let sel = NSSelectorFromString(selName)
            if let m = class_getInstanceMethod(type(of: vmConfiguration), sel) {
                typealias Fn = @convention(c) (AnyObject, Selector, NSArray) -> Void
                unsafeBitCast(method_getImplementation(m), to: Fn.self)(vmConfiguration, sel, devices)
                return true
            }
        }
        return false
    }

    private static func makeDeviceSpecificConfiguration(numPages: UInt32, actualPages: UInt32) -> AnyObject? {
        let words = [numPages.littleEndian, actualPages.littleEndian]
        let data = words.withUnsafeBytes { Data($0) } as NSData
        return ObjCRuntime.makeDeviceSpecificConfig(data: data)
    }

    private static func align16K(_ bytes: UInt64) -> UInt64 {
        bytes & ~(hostPageSize - 1)
    }

    // MARK: - Monitoring & Closed-Loop Watermark Control

    func startMonitoring(
        control: VPhoneGuestControl,
        isPaused: @escaping @MainActor () -> Bool,
    ) {
        stopMonitoring()

        let context = MonitorContext(control: control, isPaused: isPaused)
        deviceQueue.async { [weak self] in
            guard let self else { return }
            self.monitorContext = context
            let source = DispatchSource.makeMemoryPressureSource(
                eventMask: [.normal, .warning, .critical],
                queue: self.deviceQueue,
            )
            source.setEventHandler { [weak self, weak source] in
                guard let self, let source else { return }
                let data = source.data
                let newLevel: HostPressureLevel = if data.contains(.critical) {
                    .critical
                } else if data.contains(.warning) {
                    .warning
                } else {
                    .normal
                }
                if self.hostPressure != newLevel {
                    self.hostPressure = newLevel
                    print("[balloon] Host memory pressure -> \(newLevel.rawValue)")
                    self.evaluateAutoTargetOnQueue()
                    self.publishSnapshotOnQueue()
                }
            }
            source.activate()
            self.pressureSource = source
            self.syncGuestPollTaskOnQueue()
        }
    }

    func stopMonitoring() {
        cancelGuestPollTask()
        deviceQueue.async { [weak self] in
            guard let self else { return }
            self.monitorContext = nil
            self.pressureSource?.cancel()
            self.pressureSource = nil
            self.cancelGuestPollTask()
        }
    }

    private func cancelGuestPollTask() {
        let task = monitorTaskLock.withLock { current -> Task<Void, Never>? in
            defer { current = nil }
            return current
        }
        task?.cancel()
    }

    private func syncGuestPollTaskOnQueue() {
        let shouldPoll = monitorContext != nil && VPhoneBalloonWatermarks.shouldPollGuestPressure(
            driverReady: driverReady,
            autoMode: autoMode,
            hostPressureActive: hostPressure != .normal,
            inflatedPages16K: inflated16KGPAs.count,
            targetPFNs: targetPFNs,
            minimumFloorBytes: minimumFloorBytes,
            memorySizeBytes: memorySizeBytes,
        )

        if !shouldPoll {
            cancelGuestPollTask()
            guestMemoryStatusLevel = nil
            guestVMPressureLevel = nil
            return
        }

        guard let context = monitorContext else { return }
        let alreadyRunning = monitorTaskLock.withLock { $0 != nil }
        guard !alreadyRunning else { return }

        let task = Task { @MainActor [weak self] in
            var firstTick = true
            while !Task.isCancelled {
                // Sample quickly on idle->active transitions (e.g. sudden host
                // memory pressure) before settling into the 3 s polling cadence.
                let delay: Duration = firstTick ? .milliseconds(250) : .seconds(3)
                firstTick = false
                try? await Task.sleep(for: delay)
                guard !Task.isCancelled, let self, let control = context.control else { return }
                guard !context.isPaused(), control.isConnected else { continue }

                guard let response = try? await control.call("memory.pressure"),
                      !Task.isCancelled,
                      let mem = response["memory"] as? [String: Any]
                else { continue }

                let level = (mem["memorystatus_level"] as? NSNumber)?.intValue
                let vmPressure = (mem["memorystatus_vm_pressure_level"] as? NSNumber)?.intValue
                self.deviceQueue.async { [weak self] in
                    guard let self else { return }
                    self.guestMemoryStatusLevel = level
                    self.guestVMPressureLevel = vmPressure
                    self.evaluateAutoTargetOnQueue()
                    self.publishSnapshotOnQueue()
                }
            }
        }
        monitorTaskLock.withLock { $0 = task }
    }

    private func evaluateAutoTargetOnQueue() {
        guard autoMode, driverReady, deviceObject != nil else { return }

        let currentInflatedBytes = UInt64(inflated16KGPAs.count) * Self.hostPageSize
        let currentDesiredBalloonBytes = memorySizeBytes - targetGuestMemoryBytes
        let drift = currentInflatedBytes > currentDesiredBalloonBytes
            ? currentInflatedBytes - currentDesiredBalloonBytes
            : currentDesiredBalloonBytes - currentInflatedBytes
        // Wait for an in-flight inflate/deflate wave to converge within 64 MiB
        // unless the guest is under urgent memory stress.
        let guestLevel = guestMemoryStatusLevel
        let guestVMPressure = guestVMPressureLevel ?? 1
        let mib: UInt64 = 1024 * 1024
        let watermarks = VPhoneBalloonWatermarks(
            targetGuestMemoryBytes: targetGuestMemoryBytes,
            maxMemoryBytes: memorySizeBytes,
        )
        // XNU's `kern.memorystatus_level` divides `memorystatus_available_pages`
        // by total boot `max_mem` (`memorySizeBytes`), NOT by the ballooned
        // target (`targetGuestMemoryBytes`). Convert `guestLevel` back to true
        // available guest bytes so watermarks work identically at any balloon depth.
        let availableGuestBytes: UInt64? = guestLevel.map { level in
            (UInt64(max(0, level)) * memorySizeBytes) / 100
        }
        let urgentGuestStress =
            (availableGuestBytes.map { $0 < watermarks.urgentDriftThresholdBytes } ?? false) || guestVMPressure >= 2
        if drift > (64 * mib), !urgentGuestStress {
            return
        }

        // 1. Guest Burst Relief (highest priority): step guest target RAM up
        // before iOS Jetsam kills foreground/background workloads.
        if (availableGuestBytes.map { $0 < watermarks.criticalThresholdBytes } ?? false) || guestVMPressure >= 4 {
            settledTicks = 0
            if targetGuestMemoryBytes < memorySizeBytes {
                let next = min(memorySizeBytes, targetGuestMemoryBytes + watermarks.criticalStepBytes)
                applyTargetGuestMemoryOnQueue(
                    next,
                    reason: "guest critical headroom (\((availableGuestBytes ?? 0) / mib) MB, level=\(guestLevel ?? -1)%)",
                )
            }
            return
        }
        if (availableGuestBytes.map { $0 < watermarks.burstThresholdBytes } ?? false) || guestVMPressure >= 2 {
            settledTicks = 0
            if targetGuestMemoryBytes < memorySizeBytes {
                let next = min(memorySizeBytes, targetGuestMemoryBytes + watermarks.burstStepBytes)
                applyTargetGuestMemoryOnQueue(
                    next,
                    reason: "guest burst relief (\((availableGuestBytes ?? 0) / mib) MB free, level=\(guestLevel ?? -1)%)",
                )
            }
            return
        }

        // 2. Host Memory Pressure Reclaim (.warning / .critical):
        if hostPressure != .normal {
            settledTicks = 0
            let pressureFloor = minimumFloorBytes ?? max(minimumAllowedBytes, Self.align16K(memorySizeBytes / 2))
            let guestHasHeadroom =
                (availableGuestBytes.map { $0 >= watermarks.pressureReclaimThresholdBytes } ?? false)
                    && guestVMPressure <= 1
            if guestHasHeadroom, targetGuestMemoryBytes > pressureFloor {
                let step = min(watermarks.pressureStepBytes, targetGuestMemoryBytes - pressureFloor)
                applyTargetGuestMemoryOnQueue(
                    targetGuestMemoryBytes - step,
                    reason: "host \(hostPressure.rawValue) pressure",
                )
            }
            return
        }

        // 3. Steady-State Elastic Floor Return (host pressure == .normal):
        let restingTarget = minimumFloorBytes ?? memorySizeBytes
        if targetGuestMemoryBytes < restingTarget {
            settledTicks = 0
            let next = min(restingTarget, targetGuestMemoryBytes + watermarks.pressureStepBytes)
            applyTargetGuestMemoryOnQueue(next, reason: "host pressure normal")
            return
        }

        if targetGuestMemoryBytes > restingTarget {
            if let avail = availableGuestBytes,
               avail >= watermarks.settleReclaimThresholdBytes,
               guestVMPressure <= 1
            {
                settledTicks += 1
                if settledTicks >= 2 {
                    settledTicks = 0
                    let step = min(watermarks.reclaimStepBytes, targetGuestMemoryBytes - restingTarget)
                    applyTargetGuestMemoryOnQueue(
                        targetGuestMemoryBytes - step,
                        reason: "guest settled (\(avail / mib) MB free, level=\(guestLevel ?? -1)%)",
                    )
                }
            } else {
                settledTicks = 0
            }
        }
    }

    // MARK: - External Control & Status (`vphone.sock`)

    var statusDictionary: [String: Any] {
        let snap = snapshotLock.withLock { $0 }
        return Self.encodeStatus(snap)
    }

    private static func encodeStatus(_ snap: Snapshot) -> [String: Any] {
        let mib = 1024 * 1024
        let inflatedBytes = UInt64(snap.inflatedPages16K) * hostPageSize
        let actualGuestBytes = snap.memorySizeBytes > inflatedBytes ? snap.memorySizeBytes - inflatedBytes : 0
        var dict: [String: Any] = [
            "supported": true,
            "driver_ready": snap.driverReady,
            "auto": snap.autoMode,
            "memory_mb": Int(snap.memorySizeBytes / UInt64(mib)),
            "target_mb": Int(snap.targetGuestMemoryBytes / UInt64(mib)),
            "actual_guest_mb": Int(actualGuestBytes / UInt64(mib)),
            "inflated_mb": Double(inflatedBytes) / Double(mib),
            "target_pfns": Int(snap.targetPFNs),
            "actual_pfns": snap.inflatedPages16K * Int(pfnsPerHostPage),
            "inflated_pages_16k": snap.inflatedPages16K,
            "madvise_free_pages_16k": snap.madviseFreePages16K,
            "madvise_errors": snap.madviseErrors,
            "inflate_batches": snap.inflateBatches,
            "deflate_batches": snap.deflateBatches,
            "host_pressure": snap.hostPressure.rawValue,
        ]
        if let floor = snap.minimumFloorBytes {
            dict["min_mb"] = Int(floor / UInt64(mib))
        }
        if let guestLevel = snap.guestMemoryStatusLevel {
            dict["guest_memorystatus_level"] = guestLevel
            let availBytes = (UInt64(max(0, guestLevel)) * snap.memorySizeBytes) / 100
            dict["guest_available_mb"] = Int(availBytes / UInt64(mib))
        }
        if let vmPressure = snap.guestVMPressureLevel {
            dict["guest_vm_pressure_level"] = vmPressure
        }
        return dict
    }

    func applyControlRequest(
        targetMB: Int?,
        minMB: Int?,
        clearMin: Bool,
        auto: Bool?,
        reclaimNow: Bool,
    ) async throws -> [String: Any] {
        let maxMB = Int(memorySizeBytes / (1024 * 1024))
        let minAllowedMB = Int(minimumAllowedBytes / (1024 * 1024))

        if let targetMB, targetMB < minAllowedMB || targetMB > maxMB {
            throw BalloonControlError.invalidTargetMB(targetMB, minMB: minAllowedMB, maxMB: maxMB)
        }
        if let minMB, minMB != 0, minMB < minAllowedMB || minMB > maxMB {
            throw BalloonControlError.invalidFloorMB(minMB, minMB: minAllowedMB, maxMB: maxMB)
        }

        let snap: Snapshot = await withCheckedContinuation { continuation in
            deviceQueue.async {
                if clearMin || minMB == 0 {
                    self.minimumFloorBytes = nil
                } else if let minMB {
                    self.minimumFloorBytes = Self.align16K(UInt64(minMB) * 1024 * 1024)
                }

                if let auto {
                    self.autoMode = auto
                } else if targetMB != nil {
                    // Explicit manual target holds steady unless `auto: true` is passed.
                    self.autoMode = false
                } else if minMB != nil || clearMin {
                    self.autoMode = true
                }

                if let targetMB {
                    let targetBytes = Self.align16K(UInt64(targetMB) * 1024 * 1024)
                    self.settledTicks = 0
                    self.applyTargetGuestMemoryOnQueue(targetBytes, reason: "control socket")
                } else if self.autoMode {
                    self.evaluateAutoTargetOnQueue()
                }

                if reclaimNow, let dev = self.deviceObject {
                    for gpa16k in self.inflated16KGPAs {
                        self.adviseFreeHostPageOnQueue(gpa16k: gpa16k, device: dev)
                    }
                }

                self.publishSnapshotOnQueue()
                continuation.resume(returning: self.makeSnapshotOnQueue())
            }
        }
        return Self.encodeStatus(snap)
    }

    private func applyTargetGuestMemoryOnQueue(_ requestedBytes: UInt64, reason: String) {
        let clamped = Self.align16K(min(max(requestedBytes, minimumAllowedBytes), memorySizeBytes))
        let balloonBytes = memorySizeBytes - clamped
        let newPFNs = UInt32(clamping: balloonBytes / Self.virtioPageSize)
        guard clamped != targetGuestMemoryBytes || newPFNs != targetPFNs else { return }

        targetGuestMemoryBytes = clamped
        targetPFNs = newPFNs
        let actualPFNs = UInt32(clamping: UInt64(inflated16KGPAs.count) * Self.pfnsPerHostPage)
        print(
            "[balloon] Target guest RAM -> \(clamped / (1024 * 1024)) MB "
                + "(balloon \(balloonBytes / (1024 * 1024)) MB, \(newPFNs) PFNs; \(reason))",
        )

        if let dev = deviceObject,
           let dsc = Self.makeDeviceSpecificConfiguration(numPages: newPFNs, actualPages: actualPFNs)
        {
            ObjCRuntime.updateDeviceSpecificConfig(dev, config: dsc)
        }
        publishSnapshotOnQueue()
    }

    // MARK: - VirtIO Device Callbacks (executed on `deviceQueue`)

    fileprivate func handleDidCreateDevice(_ device: AnyObject) {
        deviceObject = device
        ObjCRuntime.setObject(device, "setDelegate:", delegateProxy)
        print(
            "[balloon] VirtIO memory balloon attached (max \(memorySizeBytes / (1024 * 1024)) MB, "
                + "boot target \(targetGuestMemoryBytes / (1024 * 1024)) MB)",
        )
        publishSnapshotOnQueue()
    }

    fileprivate func handleDidAcceptDriverOk(_ device: AnyObject) {
        deviceObject = device
        driverReady = true
        print("[balloon] Guest AppleVirtIOBalloon driver accepted DRIVER_OK")
        // Trigger immediate early-boot config-change MSI-X before userland
        // starts so boot-ceiling pages are wired unzeroed without Stage-2 faults.
        if targetPFNs > 0,
           let dsc = Self.makeDeviceSpecificConfiguration(numPages: targetPFNs, actualPages: 0)
        {
            ObjCRuntime.updateDeviceSpecificConfig(device, config: dsc)
        }
        if let inflateQueue = ObjCRuntime.queueAtIndex(device, 0) {
            drainQueueOnDeviceQueue(device: device, queue: inflateQueue)
        }
        if let deflateQueue = ObjCRuntime.queueAtIndex(device, 1) {
            drainQueueOnDeviceQueue(device: device, queue: deflateQueue)
        }
        publishSnapshotOnQueue()
    }

    fileprivate func handleWillReset(_: AnyObject) {
        driverReady = false
        inflated16KGPAs.removeAll(keepingCapacity: true)
        mappingCache.removeAll(keepingCapacity: false)
        settledTicks = 0
        print("[balloon] Guest AppleVirtIOBalloon reset")
        publishSnapshotOnQueue()
    }

    fileprivate func handleQueueNotification(device: AnyObject, queue: AnyObject) {
        drainQueueOnDeviceQueue(device: device, queue: queue)
    }

    private func drainQueueOnDeviceQueue(device: AnyObject, queue: AnyObject) {
        let queueIdx = ObjCRuntime.queueIndex(queue)
        var processedAny = false

        while let element = ObjCRuntime.nextElement(queue) {
            defer { ObjCRuntime.returnToQueue(element) }
            let availBytes = ObjCRuntime.readBuffersAvailableByteCount(element)
            let exactBytes = Int(availBytes) & ~3
            guard exactBytes > 0 else { continue }

            let pfnCount = exactBytes / 4
            if scratchPFNs.count < pfnCount {
                scratchPFNs = [UInt32](repeating: 0, count: max(pfnCount, 1024))
            }

            let readOK = scratchPFNs.withUnsafeMutableBytes { rawBuf -> Bool in
                guard let base = rawBuf.baseAddress else { return false }
                return ObjCRuntime.readBytesIntoBuffer(
                    element,
                    buffer: base,
                    exactLength: UInt64(exactBytes),
                )
            }
            guard readOK else { continue }
            processedAny = true

            if queueIdx == 0 {
                // inflateq: guest yields 16 KiB pages as 4 contiguous 4 KiB PFNs.
                inflateBatches &+= 1
                var lastGPA16K: UInt64 = .max
                for i in 0 ..< pfnCount {
                    let pfn = UInt32(littleEndian: scratchPFNs[i])
                    let gpa16k = UInt64(pfn & ~3) << 12
                    if gpa16k == lastGPA16K { continue }
                    lastGPA16K = gpa16k
                    if inflated16KGPAs.insert(gpa16k).inserted {
                        adviseFreeHostPageOnQueue(gpa16k: gpa16k, device: device)
                    }
                }
            } else if queueIdx == 1 {
                // deflateq: guest reclaims previously inflated pages (MUST_TELL_HOST).
                deflateBatches &+= 1
                var lastGPA16K: UInt64 = .max
                for i in 0 ..< pfnCount {
                    let pfn = UInt32(littleEndian: scratchPFNs[i])
                    let gpa16k = UInt64(pfn & ~3) << 12
                    if gpa16k == lastGPA16K { continue }
                    lastGPA16K = gpa16k
                    inflated16KGPAs.remove(gpa16k)
                }
            }
        }

        if processedAny {
            publishSnapshotOnQueue()
        }
    }

    /// Issues a single-page `madvise(pagePtr, 16384, MADV_FREE)` without ever
    /// dereferencing `pagePtr` in user space:
    /// - If the page was never faulted into `VirtualMachine.xpc` (boot-ceiling
    ///   reservation allocated without `Z_ZERO`), `madvise_free_pages` sees no
    ///   resident `vm_page_t` and returns `0` without faulting it in.
    /// - If the page was previously dirtied by guest Stage-2 writes, calling
    ///   `madvise` with `size == PAGE_SIZE` (`0x4000`) routes XNU through
    ///   single-page `pmap_clear_modify(m->vmp_phys_page)`, clearing both
    ///   `PP_ATTR_MODIFIED` and `vmp_dirty` so macOS can reclaim it in O(1)
    ///   with zero compressor or swap writes.
    private func adviseFreeHostPageOnQueue(gpa16k: UInt64, device: AnyObject) {
        guard let pagePtr = hostPagePointerOnQueue(forGPA16K: gpa16k, device: device) else {
            madviseErrors &+= 1
            return
        }
        if Darwin.madvise(pagePtr, Int(Self.hostPageSize), MADV_FREE) == 0 {
            madviseFreePages16K &+= 1
        } else {
            madviseErrors &+= 1
        }
    }

    private func hostPagePointerOnQueue(forGPA16K gpa16k: UInt64, device: AnyObject) -> UnsafeMutableRawPointer? {
        let chunkBase = gpa16k & Self.mappingChunkMask
        if let cached = mappingCache[chunkBase] {
            let offset = gpa16k - chunkBase
            if offset + Self.hostPageSize <= cached.length {
                return cached.base.advanced(by: Int(offset))
            }
        }

        // Fast path: cache a 2 MiB-aligned slice (128 × 16 KiB pages).
        if let mapping = ObjCRuntime.guestMemoryMapping(device, gpa: chunkBase, length: Self.mappingChunkSize),
           let ptr = ObjCRuntime.mutableBytes(mapping)
        {
            let len = ObjCRuntime.mappingLength(mapping)
            if len >= Self.mappingChunkSize {
                mappingCache[chunkBase] = CachedMapping(object: mapping, base: ptr, length: len)
                return ptr.advanced(by: Int(gpa16k - chunkBase))
            }
        }

        // Boundary fallback: map the exact 16 KiB page directly.
        if let single = ObjCRuntime.guestMemoryMapping(device, gpa: gpa16k, length: Self.hostPageSize),
           let ptr = ObjCRuntime.mutableBytes(single),
           ObjCRuntime.mappingLength(single) >= Self.hostPageSize
        {
            return ptr
        }
        return nil
    }

    private func makeSnapshotOnQueue() -> Snapshot {
        Snapshot(
            driverReady: driverReady,
            autoMode: autoMode,
            memorySizeBytes: memorySizeBytes,
            minimumFloorBytes: minimumFloorBytes,
            targetGuestMemoryBytes: targetGuestMemoryBytes,
            targetPFNs: targetPFNs,
            inflatedPages16K: inflated16KGPAs.count,
            madviseFreePages16K: madviseFreePages16K,
            madviseErrors: madviseErrors,
            inflateBatches: inflateBatches,
            deflateBatches: deflateBatches,
            hostPressure: hostPressure,
            guestMemoryStatusLevel: guestMemoryStatusLevel,
            guestVMPressureLevel: guestVMPressureLevel,
        )
    }

    private func publishSnapshotOnQueue() {
        syncGuestPollTaskOnQueue()
        let snap = makeSnapshotOnQueue()
        snapshotLock.withLock { $0 = snap }
    }
}

// MARK: - Objective-C Delegate Proxy

private final class DelegateProxy: NSObject {
    weak var owner: VPhoneVirtioMemoryBalloonDevice?

    init(owner: VPhoneVirtioMemoryBalloonDevice) {
        self.owner = owner
        super.init()
    }

    @objc(customVirtioConfiguration:didCreateDevice:)
    func customVirtioConfiguration(_: AnyObject, didCreateDevice device: AnyObject) {
        owner?.handleDidCreateDevice(device)
    }

    @objc(customVirtioDeviceDidAcceptDriverOk:)
    func customVirtioDeviceDidAcceptDriverOk(_ device: AnyObject) {
        owner?.handleDidAcceptDriverOk(device)
    }

    @objc(customVirtioDeviceWillReset:)
    func customVirtioDeviceWillReset(_ device: AnyObject) {
        owner?.handleWillReset(device)
    }

    @objc(customVirtioDevice:didReceiveNotificationForQueue:)
    func customVirtioDevice(_ device: AnyObject, didReceiveNotificationForQueue queue: AnyObject) {
        owner?.handleQueueNotification(device: device, queue: queue)
    }
}

// MARK: - Typed Objective-C Runtime Dispatch

private enum ObjCRuntime {
    static var isAvailable: Bool {
        objc_getClass("VZCustomVirtioDeviceConfiguration") != nil
            && objc_getClass("VZCustomVirtioDeviceDelegateProvider") != nil
            && objc_getClass("VZVirtioDeviceSpecificConfiguration") != nil
    }

    static func allocInit(_ className: String) -> AnyObject? {
        guard let cls: AnyClass = objc_getClass(className) as? AnyClass else { return nil }
        let allocSel = NSSelectorFromString("alloc")
        let initSel = NSSelectorFromString("init")
        typealias AllocFn = @convention(c) (AnyClass, Selector) -> Unmanaged<AnyObject>?
        typealias InitFn = @convention(c) (AnyObject, Selector) -> Unmanaged<AnyObject>?
        guard let allocM = class_getClassMethod(cls, allocSel) else { return nil }
        let allocFn = unsafeBitCast(method_getImplementation(allocM), to: AllocFn.self)
        // +alloc returns +1; -init consumes self (+1) and returns +1.
        guard let allocated = allocFn(cls, allocSel)?.takeUnretainedValue(),
              let initM = class_getInstanceMethod(cls, initSel)
        else { return nil }
        let initFn = unsafeBitCast(method_getImplementation(initM), to: InitFn.self)
        return initFn(allocated, initSel)?.takeRetainedValue()
    }

    static func makeDeviceSpecificConfig(data: NSData) -> AnyObject? {
        guard let cls: AnyClass = objc_getClass("VZVirtioDeviceSpecificConfiguration") as? AnyClass else { return nil }
        let allocSel = NSSelectorFromString("alloc")
        let initSel = NSSelectorFromString("initWithConfigurationData:")
        typealias AllocFn = @convention(c) (AnyClass, Selector) -> Unmanaged<AnyObject>?
        typealias InitFn = @convention(c) (AnyObject, Selector, NSData) -> Unmanaged<AnyObject>?
        guard let allocM = class_getClassMethod(cls, allocSel),
              let initM = class_getInstanceMethod(cls, initSel)
        else { return nil }
        let allocFn = unsafeBitCast(method_getImplementation(allocM), to: AllocFn.self)
        guard let allocated = allocFn(cls, allocSel)?.takeUnretainedValue() else { return nil }
        let initFn = unsafeBitCast(method_getImplementation(initM), to: InitFn.self)
        return initFn(allocated, initSel, data)?.takeRetainedValue()
    }

    static func makeDelegateProvider(queue: DispatchQueue, delegate: AnyObject) -> AnyObject? {
        guard let cls: AnyClass = objc_getClass("VZCustomVirtioDeviceDelegateProvider") as? AnyClass else { return nil }
        let allocSel = NSSelectorFromString("alloc")
        let initSel = NSSelectorFromString("initWithDeviceQueue:delegate:")
        typealias AllocFn = @convention(c) (AnyClass, Selector) -> Unmanaged<AnyObject>?
        typealias InitFn = @convention(c) (AnyObject, Selector, DispatchQueue, AnyObject) -> Unmanaged<AnyObject>?
        guard let allocM = class_getClassMethod(cls, allocSel),
              let initM = class_getInstanceMethod(cls, initSel)
        else { return nil }
        let allocFn = unsafeBitCast(method_getImplementation(allocM), to: AllocFn.self)
        guard let allocated = allocFn(cls, allocSel)?.takeUnretainedValue() else { return nil }
        let initFn = unsafeBitCast(method_getImplementation(initM), to: InitFn.self)
        return initFn(allocated, initSel, queue, delegate)?.takeRetainedValue()
    }

    static func setUInt8(_ target: AnyObject, _ selectorName: String, _ value: UInt8) {
        let sel = NSSelectorFromString(selectorName)
        guard let m = class_getInstanceMethod(type(of: target), sel) else { return }
        typealias Fn = @convention(c) (AnyObject, Selector, UInt8) -> Void
        unsafeBitCast(method_getImplementation(m), to: Fn.self)(target, sel, value)
    }

    static func setUInt16(_ target: AnyObject, _ selectorName: String, _ value: UInt16) {
        let sel = NSSelectorFromString(selectorName)
        guard let m = class_getInstanceMethod(type(of: target), sel) else { return }
        typealias Fn = @convention(c) (AnyObject, Selector, UInt16) -> Void
        unsafeBitCast(method_getImplementation(m), to: Fn.self)(target, sel, value)
    }

    static func getUInt32AtIndex(_ target: AnyObject, _ selectorName: String, _ index: UInt) -> UInt32 {
        let sel = NSSelectorFromString(selectorName)
        guard let m = class_getInstanceMethod(type(of: target), sel) else { return 0 }
        typealias Fn = @convention(c) (AnyObject, Selector, UInt) -> UInt32
        return unsafeBitCast(method_getImplementation(m), to: Fn.self)(target, sel, index)
    }

    static func setUInt32AtIndex(_ target: AnyObject, _ selectorName: String, _ value: UInt32, _ index: UInt) {
        let sel = NSSelectorFromString(selectorName)
        guard let m = class_getInstanceMethod(type(of: target), sel) else { return }
        typealias Fn = @convention(c) (AnyObject, Selector, UInt32, UInt) -> Void
        unsafeBitCast(method_getImplementation(m), to: Fn.self)(target, sel, value, index)
    }

    static func setObject(_ target: AnyObject, _ selectorName: String, _ object: AnyObject?) {
        let sel = NSSelectorFromString(selectorName)
        guard let m = class_getInstanceMethod(type(of: target), sel) else { return }
        typealias Fn = @convention(c) (AnyObject, Selector, AnyObject?) -> Void
        unsafeBitCast(method_getImplementation(m), to: Fn.self)(target, sel, object)
    }

    static func queueAtIndex(_ device: AnyObject, _ index: UInt16) -> AnyObject? {
        let sel = NSSelectorFromString("queueAtIndex:")
        guard let m = class_getInstanceMethod(type(of: device), sel) else { return nil }
        typealias Fn = @convention(c) (AnyObject, Selector, UInt16) -> Unmanaged<AnyObject>?
        return unsafeBitCast(method_getImplementation(m), to: Fn.self)(device, sel, index)?.takeUnretainedValue()
    }

    static func queueIndex(_ queue: AnyObject) -> UInt16 {
        let sel = NSSelectorFromString("queueIndex")
        guard let m = class_getInstanceMethod(type(of: queue), sel) else { return 0xFFFF }
        typealias Fn = @convention(c) (AnyObject, Selector) -> UInt16
        return unsafeBitCast(method_getImplementation(m), to: Fn.self)(queue, sel)
    }

    static func nextElement(_ queue: AnyObject) -> AnyObject? {
        let sel = NSSelectorFromString("nextElement")
        guard let m = class_getInstanceMethod(type(of: queue), sel) else { return nil }
        typealias Fn = @convention(c) (AnyObject, Selector) -> Unmanaged<AnyObject>?
        return unsafeBitCast(method_getImplementation(m), to: Fn.self)(queue, sel)?.takeUnretainedValue()
    }

    static func readBuffersAvailableByteCount(_ element: AnyObject) -> UInt64 {
        let sel = NSSelectorFromString("readBuffersAvailableByteCount")
        guard let m = class_getInstanceMethod(type(of: element), sel) else { return 0 }
        typealias Fn = @convention(c) (AnyObject, Selector) -> UInt64
        return unsafeBitCast(method_getImplementation(m), to: Fn.self)(element, sel)
    }

    static func readBytesIntoBuffer(
        _ element: AnyObject,
        buffer: UnsafeMutableRawPointer,
        exactLength: UInt64,
    ) -> Bool {
        let sel = NSSelectorFromString("readBytesIntoBuffer:exactLength:error:")
        guard let m = class_getInstanceMethod(type(of: element), sel) else { return false }
        typealias Fn = @convention(c) (
            AnyObject,
            Selector,
            UnsafeMutableRawPointer,
            UInt64,
            UnsafeMutablePointer<NSError?>?,
        ) -> Bool
        var err: NSError?
        return unsafeBitCast(method_getImplementation(m), to: Fn.self)(element, sel, buffer, exactLength, &err)
    }

    static func returnToQueue(_ element: AnyObject) {
        let sel = NSSelectorFromString("returnToQueue")
        guard let m = class_getInstanceMethod(type(of: element), sel) else { return }
        typealias Fn = @convention(c) (AnyObject, Selector) -> Void
        unsafeBitCast(method_getImplementation(m), to: Fn.self)(element, sel)
    }

    static func guestMemoryMapping(_ device: AnyObject, gpa: UInt64, length: UInt64) -> AnyObject? {
        let sel = NSSelectorFromString("guestMemoryMappingAtPhysicalAddress:length:")
        guard let m = class_getInstanceMethod(type(of: device), sel) else { return nil }
        typealias Fn = @convention(c) (AnyObject, Selector, UInt64, UInt64) -> Unmanaged<AnyObject>?
        return unsafeBitCast(method_getImplementation(m), to: Fn.self)(device, sel, gpa, length)?.takeUnretainedValue()
    }

    static func mutableBytes(_ mapping: AnyObject) -> UnsafeMutableRawPointer? {
        let sel = NSSelectorFromString("mutableBytes")
        guard let m = class_getInstanceMethod(type(of: mapping), sel) else { return nil }
        typealias Fn = @convention(c) (AnyObject, Selector) -> UnsafeMutableRawPointer?
        return unsafeBitCast(method_getImplementation(m), to: Fn.self)(mapping, sel)
    }

    static func mappingLength(_ mapping: AnyObject) -> UInt64 {
        let sel = NSSelectorFromString("length")
        guard let m = class_getInstanceMethod(type(of: mapping), sel) else { return 0 }
        typealias Fn = @convention(c) (AnyObject, Selector) -> UInt64
        return unsafeBitCast(method_getImplementation(m), to: Fn.self)(mapping, sel)
    }

    static func updateDeviceSpecificConfig(_ device: AnyObject, config: AnyObject) {
        let sel = NSSelectorFromString("updateDeviceSpecificConfiguration:completionHandler:")
        guard let m = class_getInstanceMethod(type(of: device), sel) else { return }
        typealias Completion = @convention(block) (NSError?) -> Void
        typealias Fn = @convention(c) (AnyObject, Selector, AnyObject, Completion) -> Void
        let handler: Completion = { err in
            if let err {
                print("[balloon] Warning: updateDeviceSpecificConfiguration failed: \(err)")
            }
        }
        unsafeBitCast(method_getImplementation(m), to: Fn.self)(device, sel, config, handler)
    }
}
