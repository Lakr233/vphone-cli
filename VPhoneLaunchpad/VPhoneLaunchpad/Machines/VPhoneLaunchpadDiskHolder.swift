import Darwin
import Foundation

/// A process other than Launchpad that `lsof` lists for a machine's disk
/// image, and whether it runs the machine, judged by its executable.
///
/// Many processes open a disk image without running it: `tail`, Spotlight, a
/// backup tool, a `vm template trim` attaching it. Only `vphone-hv` (from any
/// copy of the bundle) makes a machine running, and so do `vphone-vm` and
/// Virtualization's VM service, which held the disk for it, for a machine
/// still running under an older bundle. This is the CLI's `VPhoneProcessHolder`
/// (VPhoneCoreKit, which Launchpad does not link), and the two must judge a
/// path the same way: `vm stop` signals only the holders the CLI calls VM
/// processes, and Launchpad offers Stop only for a machine it calls running.
///
/// The rule is copied rather than asked of `vphone-cli`: Launchpad runs
/// `lsof` itself on every refresh, while waiting for a stop and before an
/// operation that needs the disk, and leaves its own meter out by PID. Both
/// copies are tested against one table,
/// `VPhoneKit/VPhoneCoreKitTests/VirtualMachine/ProcessHolderKinds.json`
/// (`Tests/TemplatesTests.sh` here, `LaunchLayoutTests` there), so neither
/// can change alone. See Research/Host/machine_templates.md.
nonisolated struct VPhoneLaunchpadDiskHolder: Hashable, Sendable, CustomStringConvertible {
    var pid: pid_t
    /// From `proc_pidpath`; nil for a process that is gone or cannot be
    /// inspected.
    var executablePath: String?

    /// Whether this process runs a machine. A path that only takes the name of
    /// the VM service, outside Virtualization.framework, does not.
    var runsMachine: Bool {
        guard let executablePath, !executablePath.isEmpty else { return false }
        let components = (executablePath as NSString).pathComponents
        switch components.last {
        case "vphone-vm", "vphone-hv":
            return true
        case "com.apple.Virtualization.VirtualMachine":
            return components.contains("Virtualization.framework")
        default:
            return false
        }
    }

    /// The executable's file name, or `unknown`.
    var name: String {
        executablePath.map { ($0 as NSString).lastPathComponent } ?? "unknown"
    }

    /// `12925 tail`, as the CLI names a holder.
    var description: String {
        "\(pid) \(name)"
    }

    /// `410 vphone-hv, 12925 tail`.
    static func describe(_ holders: [VPhoneLaunchpadDiskHolder]) -> String {
        holders.map(\.description).joined(separator: ", ")
    }

    static func executablePath(of pid: pid_t) -> String? {
        var buffer = [CChar](repeating: 0, count: Int(4 * MAXPATHLEN))
        let length = proc_pidpath(pid, &buffer, UInt32(buffer.count))
        guard length > 0 else { return nil }
        return String(decoding: buffer.prefix(Int(length)).map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }

    /// Reads `argv` of `pid` via `KERN_PROCARGS2`, or nil when the process
    /// cannot be inspected (gone, different user, or kernel refused).
    static func processArguments(of pid: pid_t) -> [String]? {
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        guard sysctl(&mib, UInt32(mib.count), nil, &size, nil, 0) == 0, size > MemoryLayout<Int32>.size else {
            return nil
        }
        var buffer = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, UInt32(mib.count), &buffer, &size, nil, 0) == 0, size > MemoryLayout<Int32>.size else {
            return nil
        }
        return parseProcArgs2(Data(buffer.prefix(size)))
    }

    /// Parses a `KERN_PROCARGS2` buffer (`argc`, `exec_path`, NUL padding, `argv[0..<argc]`).
    static func parseProcArgs2(_ data: Data) -> [String]? {
        guard data.count >= MemoryLayout<Int32>.size else { return nil }
        let argc = data.withUnsafeBytes { Int($0.loadUnaligned(as: Int32.self)) }
        guard argc > 0 else { return nil }
        var index = MemoryLayout<Int32>.size
        while index < data.count, data[index] != 0 { index += 1 }
        while index < data.count, data[index] == 0 { index += 1 }
        var arguments: [String] = []
        arguments.reserveCapacity(min(argc, 64))
        while index < data.count, arguments.count < argc {
            let start = index
            while index < data.count, data[index] != 0 { index += 1 }
            arguments.append(String(decoding: data[start ..< index], as: UTF8.self))
            index += 1
        }
        return arguments.count == argc ? arguments : nil
    }

    /// Whether `arguments` enables the `phyrw` feature via `--enable-feature phyrw`,
    /// `--enable-feature=phyrw`, or a comma-separated feature list.
    static func enablesPhysRW(in arguments: [String]) -> Bool {
        func hasPhysRW(_ value: String) -> Bool {
            value.split(separator: ",").contains {
                $0.trimmingCharacters(in: .whitespaces).lowercased() == "phyrw"
            }
        }
        var index = 0
        while index < arguments.count {
            let arg = arguments[index]
            if arg == "--enable-feature", index + 1 < arguments.count {
                if hasPhysRW(arguments[index + 1]) { return true }
                index += 2
                continue
            }
            if arg.hasPrefix("--enable-feature="),
               hasPhysRW(String(arg.dropFirst("--enable-feature=".count)))
            {
                return true
            }
            index += 1
        }
        return false
    }

    /// The processes `lsof -F pn` lists for each disk in `diskOwners`, by the
    /// owner of that disk and in PID order. Launchpad itself (`excluding`)
    /// holds a disk only while its meter maps the extents, and is left out.
    static func holders<Owner: Hashable>(
        lsofOutput output: String,
        diskOwners: [String: Owner],
        excluding ownProcess: pid_t,
        executablePath: (pid_t) -> String? = Self.executablePath(of:),
    ) -> [Owner: [VPhoneLaunchpadDiskHolder]] {
        var pids: [Owner: Set<pid_t>] = [:]
        var process: pid_t?
        for line in output.split(separator: "\n") {
            if line.hasPrefix("p") {
                process = pid_t(line.dropFirst())
            } else if line.hasPrefix("n"), let process, process != ownProcess,
                      let owner = diskOwners[String(line.dropFirst())]
            {
                pids[owner, default: []].insert(process)
            }
        }
        // Each process is looked up once, however many disks it holds.
        var paths: [pid_t: String] = [:]
        for pid in Set(pids.values.joined()) {
            paths[pid] = executablePath(pid)
        }
        return pids.mapValues { held in
            held.sorted().map { VPhoneLaunchpadDiskHolder(pid: $0, executablePath: paths[$0]) }
        }
    }
}
