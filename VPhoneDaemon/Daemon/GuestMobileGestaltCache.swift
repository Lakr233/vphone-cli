import Darwin
import Foundation
import VphonedNative

/// Drops libMobileGestalt's cache when it is older than the device tree the
/// guest booted, when it holds unresolved device-tree template strings that the
/// running host has already fixed, or when its cached main-screen pitch
/// disagrees with the live display.
///
/// libMobileGestalt works most of its answers out from the device tree and
/// display driver, and at first boot it writes them to a cache on the Data
/// volume. Every process answers from that file from then on, so a guest whose
/// Preboot device tree was changed later — or whose host display descriptor
/// previously reported a shifted dot pitch (e.g. `25.4` vs `25.46f`, caching
/// `main-screen-pitch` off by `+1` and `main-screen-class = -1`) — keeps
/// answering with the stale values. With the file gone, the answers are worked
/// out again from the tree and display the guest booted.
///
/// The host cannot do this. The Data volume is a FileVault volume whose keys
/// are in the guest's SEP; a host that attaches the disk sees it locked and
/// cannot mount it. So vphoned does it here, at startup.
///
/// The rule is about age, not about any one answer. The host changes the tree
/// only with the VM stopped, and writes it only when a repair changed it, so a
/// cache older than the tree's modification time was worked out from an older
/// tree. One written after it was written by a boot of this tree. That covers
/// every tree repair — the haptics removal, the board audio node — and needs
/// no state: an existing guest's first-boot cache is older than the tree
/// `update-environment` just rewrote, a new guest's tree is written before its
/// first boot, and the cache rebuilt after a drop is newer than the tree.
///
/// Processes that have read the cache keep its answers until they exit, so a
/// drop takes full effect at the next boot. vphoned never restarts the guest
/// for it; `/v1/health` reports `mobilegestalt_restart_pending` until then.
///
/// See Research/Guest/virtio_sound.md §7.
enum GuestMobileGestaltCache {
    static let cachePath =
        "/private/var/containers/Shared/SystemGroup/systemgroup.com.apple.mobilegestaltcache/Library/Caches/com.apple.MobileGestalt.plist"
    /// The Preboot volume. The tree the guest boots is
    /// `<boot manifest hash>/usr/standalone/firmware/devicetree.img4` in it,
    /// the same file `cfw install` and `cfw update-environment` patch.
    private static let preboot = "/private/preboot"
    /// The boot session in which vphoned dropped the cache, so that a vphoned
    /// restarted in the same boot (`agent.apply_update`) still reports it.
    private static let dropMarker = "/var/root/Library/Caches/com.vphone.vphoned.mobilegestalt-dropped"
    static let currentBootSessionUUID: String? = bootSession()

    private final class State: @unchecked Sendable {
        let lock = NSLock()
        var restartPending: Bool?
    }

    private static let state = State()

    // MARK: - Startup

    static func dropIfStaleOnStartup() {
        guard let cache = modificationTime(cachePath) else { return }
        let trees = (try? FileManager.default.contentsOfDirectory(atPath: preboot))?
            .map { "\(preboot)/\($0)/usr/standalone/firmware/devicetree.img4" }
            .filter { modificationTime($0) != nil } ?? []
        if trees.count == 1, let tree = modificationTime(trees[0]) {
            if isEarlier(cache, than: tree) {
                dropCache(reason: "MobileGestalt cache predates the device tree")
                return
            }
        } else {
            NSLog("vphoned: MobileGestalt cache: found %ld device trees in %@, skipped device tree age check", trees.count, preboot)
        }
        guard let data = FileManager.default.contents(atPath: cachePath) else { return }
        if GuestMobileGestaltAnswers.hasUnresolvedDeviceTreeTemplate(in: data),
           !liveTreeHasUnresolvedTemplates()
        {
            dropCache(reason: "MobileGestalt cache holds unresolved device-tree template strings")
            return
        }
        let livePitch = vp_main_display_dot_pitch()
        if livePitch > 0,
           let cachedPitch = GuestMobileGestaltAnswers.cachedMainScreenPitch(in: data),
           cachedPitch != livePitch
        {
            dropCache(
                reason: String(
                    format: "MobileGestalt cache main-screen pitch (%u) does not match display (%u)",
                    cachedPitch,
                    livePitch,
                ),
            )
        }
    }

    private static func liveTreeHasUnresolvedTemplates() -> Bool {
        vp_device_tree_property_has_prefix("IODeviceTree:/", "region-info", "syscfg/")
            || vp_device_tree_property_has_prefix("IODeviceTree:/", "model-number", "syscfg/")
            || vp_device_tree_property_has_prefix("IODeviceTree:/", "regulatory-model-number", "syscfg/")
            || vp_device_tree_property_has_prefix("IODeviceTree:/chosen", "software-bundle-version", "syscfg/")
    }

    private static func dropCache(reason: String) {
        guard unlink(cachePath) == 0 || errno == ENOENT else {
            NSLog("vphoned: MobileGestalt cache: cannot remove %@: %@", cachePath, String(cString: strerror(errno)))
            return
        }
        markRestartPending()
        NSLog("vphoned: %@, removed it; a restart makes the new answers take effect", reason)
    }

    // MARK: - Always On display

    /// The `/product` property `cfw install` and `cfw update-environment` add
    /// for a board with an Always On display (`DeviceTreePatcher.alwaysOnDisplayMarker`).
    private static let alwaysOnDisplayMarker = "vphone-always-on-display"

    /// On a board with an Always On display, answer DeviceSupportsAlwaysOnDisplay
    /// and DeviceSupportsAlwaysOnTime yes in the cache; see
    /// `GuestMobileGestaltAnswers` for why the tree cannot.
    ///
    /// libMobileGestalt writes the cache when a process first asks after it is
    /// gone: on a guest's first boot, and after a drop above. So this waits
    /// for it, in the background, then adds the answers once. Processes that
    /// read the cache before keep their answers until they exit, so the
    /// answers reach Settings and SpringBoard at the next boot, as a drop's do,
    /// and `/v1/health` reports the restart pending. The cache keeps them
    /// across boots; only a rebuild loses them, and the next start adds them
    /// again. Run after `dropIfStaleOnStartup`.
    static func presentAlwaysOnDisplayOnStartup() {
        guard vp_device_tree_has_property("IODeviceTree:/product", alwaysOnDisplayMarker) else { return }
        DispatchQueue.global(qos: .utility).async {
            for _ in 0 ..< 120 {
                if presentAlwaysOnDisplay() { return }
                sleep(5)
            }
            NSLog("vphoned: MobileGestalt cache: none written in 10 minutes, Always On Display not offered")
        }
    }

    /// True when the cache answers yes, now or already; false to try again.
    private static func presentAlwaysOnDisplay() -> Bool {
        guard let cache = FileManager.default.contents(atPath: cachePath) else { return false }
        let data: Data
        switch GuestMobileGestaltAnswers.answeringYes(GuestMobileGestaltAnswers.alwaysOnDisplay, in: cache) {
        case .unreadable: return false
        case .present: return true
        case let .updated(updated): data = updated
        }
        // Replace it whole, as its owner with its mode, so a reader never
        // sees half a file.
        var status = stat()
        guard lstat(cachePath, &status) == 0 else { return false }
        let temporary = cachePath + ".vphoned"
        guard (try? data.write(to: URL(fileURLWithPath: temporary))) != nil,
              chown(temporary, status.st_uid, status.st_gid) == 0,
              chmod(temporary, status.st_mode & 0o7777) == 0,
              rename(temporary, cachePath) == 0
        else {
            NSLog("vphoned: MobileGestalt cache: cannot add the Always On display answers: %@", String(cString: strerror(errno)))
            unlink(temporary)
            return true
        }
        markRestartPending()
        NSLog("vphoned: MobileGestalt cache: answered the Always On display yes; a restart offers it in Settings")
        return true
    }

    private static func markRestartPending() {
        if let session = currentBootSessionUUID,
           (try? Data(session.utf8).write(to: URL(fileURLWithPath: dropMarker), options: .atomic)) != nil
        {
            state.lock.withLock { state.restartPending = true }
        }
    }

    /// True when vphoned dropped the cache, or added answers to it, during
    /// this boot: the guest has not restarted since, and some processes still
    /// answer from the old cache.
    static func restartPending() -> Bool {
        state.lock.withLock {
            if let cached = state.restartPending {
                return cached
            }
            let pending: Bool
            if let session = currentBootSessionUUID,
               let marker = FileManager.default.contents(atPath: dropMarker)
            {
                pending = String(decoding: marker, as: UTF8.self) == session
            } else {
                pending = false
            }
            state.restartPending = pending
            return pending
        }
    }

    // MARK: - Helpers

    /// A regular file's modification time; nil for anything else or nothing.
    private static func modificationTime(_ path: String) -> timespec? {
        var status = stat()
        guard lstat(path, &status) == 0, status.st_mode & S_IFMT == S_IFREG else { return nil }
        return status.st_mtimespec
    }

    private static func isEarlier(_ a: timespec, than b: timespec) -> Bool {
        a.tv_sec != b.tv_sec ? a.tv_sec < b.tv_sec : a.tv_nsec < b.tv_nsec
    }

    private static func bootSession() -> String? {
        var buffer = [UInt8](repeating: 0, count: 64)
        var size = buffer.count
        guard sysctlbyname("kern.bootsessionuuid", &buffer, &size, nil, 0) == 0 else { return nil }
        return String(decoding: buffer.prefix { $0 != 0 }, as: UTF8.self)
    }
}
