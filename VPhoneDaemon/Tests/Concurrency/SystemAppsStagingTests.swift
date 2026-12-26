import Darwin
import Foundation

enum GuestAPIError: Error, CustomStringConvertible {
    case operationFailed(String)
    case notFound(String)
    var description: String {
        switch self { case let .operationFailed(message), let .notFound(message): message }
    }
}

enum IcliError: Error, @unchecked Sendable {
    case commandFailed([String: Any])
    var message: String { "failed" }
}

enum GuestSystemAppPolicyError: Error, CustomStringConvertible {
    case invalid
    var description: String { "invalid" }
}

struct GuestSystemAppLocation {
    let containerPath = ""
    let containerUUID = ""
    let appDirectoryName = ""
    let appPath = ""
}

struct GuestSystemAppManifest {
    let removedAt = Date()
    func location() throws -> GuestSystemAppLocation { GuestSystemAppLocation() }
    static func decode(_: Data, expectedBundleID _: String) throws -> Self { Self() }
}

final class FallbackHook: @unchecked Sendable {
    static let shared = FallbackHook()
    let lock = NSLock()
    var onFallback: (@Sendable () -> Void)?
}

enum GuestSystemAppPolicy {
    static let backupDirectory = ""
    static let legacyBackupDirectory = ""
    static let backupDirectories: [String] = []
    static func validateBundleID(_: String) throws {}
    static func backupDirectory(holding _: String, exists _: (String) -> Bool) -> String? { nil }
    static func manifestPath(_: String, in _: String) -> String { "" }
    static func backupContainerPath(_: String, in _: String) -> String { "" }
    static func isLegacy(_: String) -> Bool { false }
    static func bundleID(forBackupEntry _: String) -> String? { nil }
    static func restoreCopiesAcrossVolumes(renameErrno code: Int32) -> Bool {
        if code == EXDEV || code == ENOTEMPTY || code == EEXIST {
            let callback = FallbackHook.shared.lock.withLock { FallbackHook.shared.onFallback }
            callback?()
            return true
        }
        return false
    }
}

enum GuestAppUnregistration {
    enum Next { case done, wait, retry, fail }
    static let settleTimeout: TimeInterval = 1
    static let pollInterval: TimeInterval = 0.05
    static func next(registered _: Bool, attempt _: Int, waited _: TimeInterval) -> Next { .done }
}

func vp_ls_register_system_app(
    _: String, _: String, _: UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>
) -> UnsafeMutablePointer<CChar>? { nil }
func vp_ls_unregister_system_app(_: String, _: String) -> UnsafeMutablePointer<CChar>? { nil }
func vp_ls_system_app_state(_: String) -> UnsafeMutablePointer<CChar>? { nil }
func listApps() throws -> [String: Any] { [:] }
func appRegistration(_: String) throws -> [String: Any] { [:] }
func respring() throws -> [String: Any] { [:] }

enum GuestAPI {
    static let systemAppsLock = NSLock()

    static func preservingCopy(_ source: String, to destination: String) -> String? {
        let flags = copyfile_flags_t(COPYFILE_ALL | COPYFILE_RECURSIVE | COPYFILE_NOFOLLOW)
        guard copyfile(source, destination, nil, flags) == 0 else {
            return String(cString: strerror(errno))
        }
        return nil
    }
}

private final class CounterBox: @unchecked Sendable {
    let lock = NSLock()
    var count = 0
}

@main
enum SystemAppsStagingTests {
    static func main() throws {
        let fm = FileManager.default
        let root = NSTemporaryDirectory() + "vphone-sysapps-staging-\(UUID().uuidString)"
        try fm.createDirectory(atPath: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(atPath: root) }

        func makeTree(_ path: String, files: Int) throws {
            try fm.createDirectory(atPath: path, withIntermediateDirectories: true)
            let data = Data(repeating: 0x55, count: 4096)
            for index in 0 ..< files {
                try data.write(to: URL(fileURLWithPath: "\(path)/f\(index).bin"))
            }
        }

        // Concurrent moveBack cross-volume copies to the same destination must
        // never delete each other's staging directory (.partial-<UUID>) or leave
        // stray staging directories behind.
        let copyCollisions = CounterBox()
        for round in 0 ..< 8 {
            let roundDir = "\(root)/r\(round)"
            let src1 = "\(roundDir)/src1"
            let src2 = "\(roundDir)/src2"
            let dst = "\(roundDir)/target.container"
            try makeTree(src1, files: 100)
            try makeTree(src2, files: 100)
            try makeTree(dst, files: 1)

            let entered = CounterBox()
            FallbackHook.shared.lock.withLock {
                FallbackHook.shared.onFallback = {
                    let count = entered.lock.withLock { entered.count += 1; return entered.count }
                    if count == 2 { try? FileManager.default.removeItem(atPath: dst) }
                }
            }

            let group = DispatchGroup()
            for src in [src1, src2] {
                group.enter()
                DispatchQueue.global().async {
                    do {
                        _ = try GuestAPI.moveBack(src, to: dst)
                    } catch {
                        let message = "\(error)"
                        if message.contains("Could not copy") || message.contains("No such file") {
                            copyCollisions.lock.withLock { copyCollisions.count += 1 }
                        }
                    }
                    group.leave()
                }
            }
            group.wait()

            let leftovers = (try? fm.contentsOfDirectory(atPath: roundDir))?.filter { $0.contains(".partial") } ?? []
            precondition(leftovers.isEmpty, "stray staging directories remained: \(leftovers)")
        }

        precondition(copyCollisions.count == 0, "concurrent moveBack collided on staging path (\(copyCollisions.count) failures)")
        print("system app unique staging path tests passed")
    }
}
