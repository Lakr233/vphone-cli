import Foundation
import IcliKit
import IcliSystem

/// Names the guest resolves locally, set by the host: A records registered
/// with the guest's own mDNSResponder as LocalOnly and known-unique
/// (IcliKit's `StaticHostNames`), held for as long as vphoned runs, saved, and
/// registered again as vphoned starts so they are in place before apps run
/// after a reboot.
///
/// This is how the Mac's `.local` name gets a dependable IPv4 answer. Over
/// multicast the guest also hears the Mac on the virtual iPhone's USB link,
/// where the Mac has no IPv4 address and answers an IPv4 query with "no such
/// record"; whichever answer arrives first decides the lookup, so IPv4 lookups
/// of the Mac's name failed now and then, steadily (about one in a thousand at
/// 20 ms intervals), and outright right after boot.
///
/// Why the records are of this kind, and what the others did, is in
/// Research/Guest/mac_name_resolution.md.
enum GuestStaticNames {
    /// The list is saved on the data volume, which survives reboots; the
    /// system volume is sealed.
    private static let names = StaticHostNames(
        savePath: "/var/root/Library/Preferences/com.vphone.vphoned.static-names.plist",
    )

    /// The list alone. IcliKit's `registered` is false while mDNSResponder has
    /// not confirmed the names yet: at first, or after it went away. IcliKit
    /// keeps trying.
    static func describe() -> [String: Any] {
        ["entries": entries()]
    }

    /// Replace every record with `list` (`[{address, names}]`, IPv4 only).
    /// An empty list withdraws them all.
    static func set(_ list: [[String: Any]]) throws -> [String: Any] {
        let before = entries() as NSArray
        do {
            return try names.set(list)
        } catch let IcliError.failed(message) {
            // The list is not valid, or it is in place and could not be saved.
            // The latter is no failure: the host sends it again when it connects.
            guard (entries() as NSArray).isEqual(to: list) else { throw GuestAPIError.invalidRequest(message) }
            NSLog("vphoned: static names: %@", message)
            return ["entries": list, "changed": !before.isEqual(to: list)]
        } catch let error as IcliError {
            throw GuestAPIError.operationFailed(error.message)
        }
    }

    /// Register the saved names at startup. This waits for mDNSResponder, which
    /// can come up after vphoned, so it runs off the caller's queue; a failure
    /// is retried for a few minutes.
    static func restoreOnStartup() {
        DispatchQueue.global(qos: .userInitiated).async { names.restore() }
    }

    private static func entries() -> [[String: Any]] {
        names.describe()["entries"] as? [[String: Any]] ?? []
    }
}
