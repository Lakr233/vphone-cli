import Foundation
import IcliKit
import notify

/// Makes Auto-Lock "Never" hold on the Lock Screen too.
///
/// Settings › Display & Brightness › Auto-Lock sets `maxInactivity`, and
/// SpringBoard applies it only while the device is unlocked. On the Lock
/// Screen it uses its own six seconds whatever the setting says, so a guest
/// that has just booted, or whose SpringBoard has just restarted, goes dark
/// before anyone looks at it.
///
/// SpringBoard reads one more value there, `SBMinimumLockscreenIdleTime` in
/// `com.apple.springboard`, and replaces the six seconds with it. vphoned
/// keeps that key at the same "never" while Auto-Lock is Never, and removes
/// it again when Auto-Lock is anything else. A value some other tool put
/// there is left alone.
///
/// SpringBoard takes the key when it starts. Setting it later does nothing
/// until SpringBoard restarts, and changing or removing it puts the six
/// seconds back at once. So this runs before anything else at startup, to be
/// ahead of SpringBoard on a boot where the key is missing.
///
/// `setAutoLockSeconds` changes Auto-Lock through profiled, which applies it
/// only for a caller holding the `feature-setting.maxInactivity` entitlement,
/// and confirms the effective value before reporting success. Its wait uses
/// monotonic `DispatchTime` rather than wall-clock `Date`, so host `time.clock`
/// synchronization at boot cannot expire the deadline early.
///
/// On iOS/iPadOS guests only (not tvOS, HomePod, watchOS, or visionOS), a
/// guest starts with Auto-Lock at Never: on the first startup without
/// `AutoLockNeverDefaultApplied` in `com.vphone.vphoned`, vphoned sets
/// Auto-Lock to Never once and records that key. There is no reliable
/// pre-existing marker distinguishing a freshly restored guest from an
/// upgraded guest, so this one-time key gates the default; any later choice in
/// Settings or via `display.auto_lock.set` (which cancels pending retries and
/// records `AutoLockNeverDefaultApplied`) is kept. profiled may not answer this
/// early in boot, so the attempt repeats every 10 s for 5 minutes. SpringBoard
/// takes the Lock Screen minimum only when it starts, so on that first boot
/// the Lock Screen keeps its six seconds until SpringBoard restarts.
///
/// Measured on iOS 27.0 and iPadOS 26.6.2; see
/// Research/Guest/lock_screen_idle_timer.md.
enum GuestLockScreenIdle {
    /// profiled's merged settings for user mobile. It rewrites the file and
    /// then posts `changedNotification`; ManagedConfiguration's own clients
    /// re-read it on the same signal.
    private static let settingsPath = "/var/mobile/Library/UserConfigurationProfiles/EffectiveUserSettings.plist"
    private static let changedNotification = "com.apple.managedconfiguration.effectivesettingschanged"
    private static let domain = "com.apple.springboard"
    private static let key = "SBMinimumLockscreenIdleTime"
    /// What Settings stores for "Never", in seconds.
    private static let never = Int(Int32.max)
    private static let queue = DispatchQueue(label: "vphoned.lock-screen-idle", qos: .utility)
    private static let defaultDomain = "com.vphone.vphoned"
    private static let defaultAppliedKey = "AutoLockNeverDefaultApplied"
    private static let defaultAttempts = 30

    /// Startup-default bookkeeping; every access is confined to `queue`.
    private final class DefaultState: @unchecked Sendable {
        var started = false
        var superseded = false
        var pendingWorkItem: DispatchWorkItem?
    }

    private static let defaultState = DefaultState()

    static func startOnStartup() {
        #if !os(tvOS) && !os(watchOS)
        guard GuestRuntimePlatform.isIOS else { return }
        let shouldStart = queue.sync { () -> Bool in
            guard !defaultState.started else { return false }
            defaultState.started = true
            applyOnQueue(reason: "startup")
            return true
        }
        guard shouldStart else { return }
        var token: Int32 = 0
        let status = notify_register_dispatch(changedNotification, &token, queue) { _ in
            applyOnQueue(reason: "settings changed")
        }
        if status != 0 {
            NSLog("vphoned: lock screen idle: cannot observe Auto-Lock changes (notify status %u)", status)
        }
        queue.sync {
            scheduleNeverDefaultOnQueue(attempt: 1, delay: nil)
        }
        #endif
    }

    private static func isDefaultApplied() -> Bool {
        let applied = CFPreferencesCopyValue(
            defaultAppliedKey as CFString,
            defaultDomain as CFString,
            "mobile" as CFString,
            kCFPreferencesAnyHost,
        )
        return (applied as? Bool) == true
    }

    private static func markDefaultAppliedOnQueue() {
        guard !isDefaultApplied() else { return }
        do {
            _ = try writePreference(domain: defaultDomain, key: defaultAppliedKey, value: .bool(true))
        } catch {
            NSLog(
                "vphoned: lock screen idle: cannot record %@: %@",
                defaultAppliedKey,
                String(describing: error),
            )
        }
    }

    private static func scheduleNeverDefaultOnQueue(attempt: Int, delay: DispatchTimeInterval?) {
        guard !defaultState.superseded else { return }
        defaultState.pendingWorkItem?.cancel()
        let item = DispatchWorkItem {
            applyNeverDefaultOnQueue(attempt: attempt)
        }
        defaultState.pendingWorkItem = item
        if let delay {
            queue.asyncAfter(deadline: .now() + delay, execute: item)
        } else {
            queue.async(execute: item)
        }
    }

    /// Sets Auto-Lock to Never once per guest, then never again.
    private static func applyNeverDefaultOnQueue(attempt: Int) {
        defaultState.pendingWorkItem = nil
        guard !defaultState.superseded, !isDefaultApplied() else { return }
        do {
            if (autoLockSeconds() ?? 0) < never {
                _ = try setAutoLockSecondsOnQueue(0)
                NSLog("vphoned: lock screen idle: Auto-Lock set to Never as the guest default")
            }
            _ = try writePreference(domain: defaultDomain, key: defaultAppliedKey, value: .bool(true))
        } catch {
            guard !defaultState.superseded else { return }
            guard attempt < defaultAttempts else {
                NSLog(
                    "vphoned: lock screen idle: Auto-Lock default not applied after %d attempts: %@",
                    attempt,
                    String(describing: error),
                )
                return
            }
            scheduleNeverDefaultOnQueue(attempt: attempt + 1, delay: .seconds(10))
        }
    }

    /// Auto-Lock in seconds, `never` for Never, nil when profiled has not
    /// written its settings yet.
    static func autoLockSeconds() -> Int? {
        guard let data = FileManager.default.contents(atPath: settingsPath),
              let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let values = plist["restrictedValue"] as? [String: Any],
              let setting = values["maxInactivity"] as? [String: Any]
        else { return nil }
        return (setting["value"] as? NSNumber)?.intValue
    }

    static func lockScreenMinimum() -> Int? {
        let value = CFPreferencesCopyValue(
            key as CFString,
            domain as CFString,
            "mobile" as CFString,
            kCFPreferencesAnyHost,
        )
        return (value as? NSNumber)?.intValue
    }

    static func describe() -> [String: Any] {
        let autoLock = autoLockSeconds()
        let minimum = lockScreenMinimum()
        return [
            "auto_lock_seconds": autoLock.map { $0 as Any } ?? NSNull(),
            "never": autoLock.map { $0 >= never } ?? false,
            "lock_screen_minimum_seconds": minimum.map { $0 as Any } ?? NSNull(),
        ]
    }

    /// Sets Auto-Lock through profiled (ManagedConfiguration), the only writer of
    /// the effective settings. profiled drops the call silently unless the caller
    /// holds the `feature-setting.maxInactivity` entitlement, so success is only
    /// reported once the effective value equals the request. `seconds` 0 is Never.
    static func setAutoLockSeconds(_ seconds: Int) throws -> [String: Any] {
        guard seconds >= 0, seconds <= never else {
            throw IcliError.failed("Auto-Lock seconds must be between 0 and Int32.max")
        }
        return try queue.sync {
            let result = try setAutoLockSecondsOnQueue(seconds)
            defaultState.superseded = true
            defaultState.pendingWorkItem?.cancel()
            defaultState.pendingWorkItem = nil
            markDefaultAppliedOnQueue()
            return result
        }
    }

    private static func setAutoLockSecondsOnQueue(_ seconds: Int) throws -> [String: Any] {
        let target = seconds == 0 ? never : seconds
        try commitThroughProfiled(target)
        let deadline = DispatchTime.now() + .seconds(10)
        while autoLockSeconds() != target {
            guard DispatchTime.now() < deadline else {
                throw IcliError.failed("profiled did not apply the Auto-Lock change")
            }
            Thread.sleep(forTimeInterval: 0.1)
        }
        applyOnQueue(reason: "requested Auto-Lock \(seconds)s")
        var result = describe()
        result["requested_auto_lock_seconds"] = seconds
        return result
    }

    private static func commitThroughProfiled(_ target: Int) throws {
        guard dlopen("/System/Library/PrivateFrameworks/ManagedConfiguration.framework/ManagedConfiguration", RTLD_NOW) != nil else {
            throw IcliError.unavailable("ManagedConfiguration framework could not be loaded")
        }
        guard let cls = NSClassFromString("MCProfileConnection") as? NSObject.Type else {
            throw IcliError.unavailable("MCProfileConnection class is missing")
        }
        guard let conn = cls.perform(NSSelectorFromString("sharedConnection"))?.takeUnretainedValue() as? NSObject else {
            throw IcliError.unavailable("MCProfileConnection sharedConnection is unavailable")
        }
        let selector = NSSelectorFromString("setParametersForSettingsByType:toSystem:user:passcode:")
        guard conn.responds(to: selector) else {
            throw IcliError.unavailable("MCProfileConnection setParametersForSettingsByType is missing")
        }
        typealias Call = @convention(c) (AnyObject, Selector, NSDictionary, Bool, Bool, NSString?) -> Void
        let imp = unsafeBitCast(class_getMethodImplementation(type(of: conn), selector), to: Call.self)
        // rangeMinimum 0 lets values below the stored minimum apply; user:YES because the
        // user file overrides the system file in the effective merge.
        let params: NSDictionary = ["restrictedValue": ["maxInactivity": ["value": NSNumber(value: target), "rangeMinimum": NSNumber(value: 0)]]]
        imp(conn, selector, params, false, true, nil)
    }

    private static func applyOnQueue(reason: String) {
        guard let autoLock = autoLockSeconds() else {
            NSLog("vphoned: lock screen idle (%@): Auto-Lock is not readable, nothing changed", reason)
            return
        }
        let minimum = lockScreenMinimum()
        do {
            if autoLock >= never {
                guard minimum != never else { return }
                _ = try writePreference(domain: domain, key: key, value: .int(Int64(never)))
                NSLog("vphoned: lock screen idle (%@): Auto-Lock is Never, Lock Screen follows from the next SpringBoard start", reason)
            } else if minimum == never {
                _ = try deletePreference(domain: domain, key: key)
                NSLog("vphoned: lock screen idle (%@): Auto-Lock is %d s, Lock Screen is back to its own timeout", reason, autoLock)
            }
        } catch {
            NSLog("vphoned: lock screen idle (%@): %@", reason, String(describing: error))
        }
    }
}
