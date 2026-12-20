import Darwin
import Foundation

// MARK: - Guest Physical Memory

/// A read-only view of the guest's RAM, which vphone-hv holds in its own
/// process: a read is a plain memory access, without a copy.
///
/// The view is live: while the guest runs, its memory changes under it.
/// Callers that need one consistent state pause the VM first.
final class VPhoneGuestPhysicalMemory: @unchecked Sendable {
    struct Region: @unchecked Sendable {
        /// The guest physical address.
        let guestAddress: UInt64
        let size: UInt64
        /// Where the region is mapped in this process.
        let base: UnsafeRawPointer
    }

    enum Failure: LocalizedError, CustomStringConvertible {
        case noGuestMemory

        var errorDescription: String? {
            switch self {
            case .noGuestMemory:
                "The VM's process holds no guest memory."
            }
        }

        var description: String { errorDescription ?? "guest memory unavailable" }
    }

    static let pageSize: UInt64 = 0x4000

    let dram: Region
    /// The DRAM bases `placed(kernel:)` tries, in order: the one the
    /// hypervisor placed DRAM at, then every other `dram-base` value found in
    /// guest RAM. Apps get pages below the device tree and can write the
    /// property there, so a value found need not be the device tree's; only
    /// the kernel's registers tell.
    let dramBases: [UInt64]
    /// Every `dram-base` value found in guest RAM, in the order found and
    /// without repeats (at most `deviceTreeMatchLimit`).
    let dramCandidates: [UInt64]
    /// The task that holds the RAM, for asking which pages exist; null when
    /// that cannot be asked.
    private let task: mach_port_t
    /// Retains the RAM's owner (`VPhoneHypervisorBackend`), so the pointer
    /// stays valid for as long as this view, or a placement of it, lives.
    private let keepAlive: AnyObject?

    init(
        dram: Region,
        task: mach_port_t = mach_port_t(MACH_PORT_NULL),
        ownerKeepAlive: AnyObject? = nil,
        dramBases: [UInt64]? = nil,
        dramCandidates: [UInt64]? = nil,
    ) {
        self.dram = dram
        self.dramBases = dramBases ?? [dram.guestAddress]
        self.dramCandidates = dramCandidates ?? [dram.guestAddress]
        self.task = task
        keepAlive = ownerKeepAlive
    }

    private init(placing other: VPhoneGuestPhysicalMemory, at base: UInt64) {
        dram = Region(guestAddress: base, size: other.dram.size, base: other.dram.base)
        dramBases = other.dramBases
        dramCandidates = other.dramCandidates
        task = other.task
        keepAlive = other.keepAlive
    }

    /// A view of guest RAM that vphone-hv maps in this process at `base`,
    /// with DRAM at `dramBase`. The view never deallocates the mapping;
    /// `ownerKeepAlive` keeps its owner alive.
    static func mapDirect(
        dramBase: UInt64,
        base: UnsafeRawPointer,
        size: UInt64,
        ownerKeepAlive: AnyObject? = nil,
    ) -> VPhoneGuestPhysicalMemory {
        let address = mach_vm_address_t(UInt(bitPattern: base))
        let runs = usedRuns(usedPages(task: mach_task_self_, address: address, size: size), size: size)
        let found = deviceTreeValues("dram-base", in: base, size: size, runs: runs) {
            $0 & (pageSize - 1) == 0 && !$0.addingReportingOverflow(size).overflow
        }
        return VPhoneGuestPhysicalMemory(
            dram: Region(guestAddress: dramBase, size: size, base: base),
            task: mach_task_self_,
            ownerKeepAlive: ownerKeepAlive,
            dramBases: [dramBase] + found.filter { $0 != dramBase },
            dramCandidates: found.isEmpty ? [dramBase] : found,
        )
    }

    /// For each 16 KB page of `region`, whether it was ever given memory,
    /// resident or paged out. A page that never was reads as zeros, but
    /// reading it would make the host allocate it. Nil when that cannot be
    /// asked; then every page counts as used.
    func usedPages(of region: Region) -> [Bool]? {
        Self.usedPages(task: task, address: mach_vm_address_t(UInt(bitPattern: region.base)), size: region.size)
    }

    static func usedPages(task: mach_port_t, address: mach_vm_address_t, size: UInt64) -> [Bool]? {
        guard task != MACH_PORT_NULL else { return nil }
        let pages = Int(size / Self.pageSize)
        var dispositions = [Int32](repeating: 0, count: pages)
        let chunk = 65536
        var done = 0
        while done < pages {
            let count = min(chunk, pages - done)
            var returned = mach_vm_size_t(count)
            let status = dispositions.withUnsafeMutableBufferPointer { buffer in
                mach_vm_page_range_query(
                    task,
                    address + mach_vm_address_t(done) * Self.pageSize,
                    mach_vm_size_t(count) * Self.pageSize,
                    mach_vm_address_t(UInt(bitPattern: buffer.baseAddress! + done)),
                    &returned,
                )
            }
            guard status == KERN_SUCCESS, returned == mach_vm_size_t(count) else { return nil }
            done += count
        }
        return dispositions.map { $0 != 0 }
    }

    /// Byte ranges of a region made of used pages; the whole region when
    /// that is unknown.
    static func usedRuns(_ used: [Bool]?, size: UInt64) -> [Range<UInt64>] {
        guard let used else { return [0 ..< size] }
        var runs: [Range<UInt64>] = []
        var start: Int?
        for (index, isUsed) in used.enumerated() {
            if isUsed, start == nil { start = index }
            if !isUsed, let first = start {
                runs.append(UInt64(first) * pageSize ..< UInt64(index) * pageSize)
                start = nil
            }
        }
        if let first = start { runs.append(UInt64(first) * pageSize ..< min(UInt64(used.count) * pageSize, size)) }
        return runs
    }

    // MARK: - Placing DRAM

    /// This view with DRAM at the first of `dramBases` that the kernel's
    /// registers agree with: the root table (`TTBR1_EL1`) lies in DRAM and
    /// the exception vectors (`VBAR_EL1`) translate through it into DRAM. An
    /// app can write a `dram-base` property but does not know where the
    /// kernel's tables are, so a wrong base fails this. Nil when none agrees.
    func placed(kernel registers: VPhoneGuestDebugStub.KernelRegisters) -> VPhoneGuestPhysicalMemory? {
        for base in dramBases {
            let memory = base == dram.guestAddress ? self : VPhoneGuestPhysicalMemory(placing: self, at: base)
            guard memory.contains(physical: registers.root),
                  let vectors = VPhoneGuestPageTables(memory: memory, root: registers.root).translate(registers.vbar),
                  memory.contains(physical: vectors)
            else { continue }
            return memory
        }
        return nil
    }

    // MARK: - Reading

    /// A pointer to `count` bytes at a guest physical address, or nil when
    /// they are not all in guest RAM. No sum of guest values: an address
    /// near 2^64 must not trap.
    func pointer(physical address: UInt64, count: Int = 8) -> UnsafeRawPointer? {
        guard count >= 0, address >= dram.guestAddress else { return nil }
        let offset = address - dram.guestAddress
        guard offset <= dram.size, UInt64(count) <= dram.size - offset else { return nil }
        return dram.base + Int(offset)
    }

    func read64(physical address: UInt64) -> UInt64? {
        pointer(physical: address, count: 8)?.loadUnaligned(as: UInt64.self)
    }

    func contains(physical address: UInt64) -> Bool {
        address >= dram.guestAddress && address - dram.guestAddress < dram.size
    }

    // MARK: - Device Tree

    /// Where the device tree sits, among the first pages of DRAM.
    private static let deviceTreeSearchLimit: UInt64 = 512 << 20
    /// How many distinct values of a property are kept. Any app can write
    /// this pattern into its own pages; the real device tree has one
    /// `dram-base`. Only well-formed properties with a new value count, so
    /// stray matches cannot use the limit up; planted well-formed ones still
    /// can, which is why the hypervisor's DRAM base is tried first and every
    /// base is checked against the kernel's registers.
    static let deviceTreeMatchLimit = 4096

    /// The values of a property of the flattened Apple device tree in guest
    /// memory, in the order found and without repeats: a 32-byte name, a
    /// 32-bit length, then the value. Only 8-byte values that `accept`
    /// takes, at most `deviceTreeMatchLimit`. Only the byte ranges in
    /// `runs` are searched.
    static func deviceTreeValues(
        _ name: String,
        in base: UnsafeRawPointer,
        size: UInt64,
        runs: [Range<UInt64>]? = nil,
        accept: (UInt64) -> Bool = { _ in true },
    ) -> [UInt64] {
        let limit = Int(min(size, deviceTreeSearchLimit))
        var values: [UInt64] = []
        var seen: Set<UInt64> = []
        forEachOccurrence(of: Array(name.utf8) + [0], in: base, count: limit, runs: runs) { offset in
            guard offset % 4 == 0, offset + 44 <= limit else { return true }
            let length = (base + offset + 32).loadUnaligned(as: UInt32.self) & 0x7FFF_FFFF
            guard length == 8 else { return true }
            let value = (base + offset + 36).loadUnaligned(as: UInt64.self)
            if accept(value), seen.insert(value).inserted { values.append(value) }
            return values.count < deviceTreeMatchLimit
        }
        return values
    }

    /// Calls `body` with the offset of each match of `needle` in the first
    /// `count` bytes, within `runs` (all of them when nil), until it returns
    /// false. Pages outside `runs` are never read, so the host does not
    /// allocate them. The search is bounded by `count`, not by the number of
    /// matches: a match costs a few comparisons, and the device tree must
    /// not be hidden behind any number of stray ones.
    private static func forEachOccurrence(
        of needle: [UInt8],
        in base: UnsafeRawPointer,
        count: Int,
        runs: [Range<UInt64>]?,
        _ body: (Int) -> Bool,
    ) {
        needle.withUnsafeBytes { pattern in
            for run in runs ?? [0 ..< UInt64(count)] {
                // A run may end inside a match; the device tree is in used
                // pages, so it is whole within one run.
                var offset = Int(min(run.lowerBound, UInt64(count)))
                let end = Int(min(run.upperBound, UInt64(count)))
                while offset < end,
                      let hit = memmem(base + offset, end - offset, pattern.baseAddress, pattern.count)
                {
                    let found = base.distance(to: UnsafeRawPointer(hit))
                    guard body(found) else { return }
                    offset = found + 1
                }
            }
        }
    }
}
