import Foundation

/// How the inspector counts the warnings of a `cfw update-environment`, over
/// the lines a real run prints.
@main
struct MaintenanceWarningsTests {
    static func expect(_ condition: Bool, _ message: @autoclosure () -> String, line: Int = #line) {
        precondition(condition, "line \(line): \(message())")
    }

    /// Lines as an environment update prints them, in order.
    static let sample = [
        "$ vphone-cli cfw update-environment fz-b",
        "[*] Patch preset: standard  (126 patches on)",
        "/dev/disk8  \tGUID_partition_scheme",
        "[*] Guest Environment Update: fz-b",
        "  [·] usr/lib/libmisfix.plist: already present, left as it is",
        "  [·] system-campo-cfw-entitlements: Campo not on this VM, left out",
        "      [+] 0x1BDD2: 2573 -> 4141 (\"%s/%s.gl\" -> \"%s/AA.gl\")",
        "  [+] seputil gigalocker name pinned to \"AA.gl\"",
        "  [!] system-launchd-cfw-jetsam: patch step failed, left in its prior state: not found",
        "warning: could not mark the install as in progress: EPERM",
        "  Before: pacibsp; stp x22, x21, [sp, #-0x30]!",
        "[*] Board device tree: FirmwareOriginals/iPhone17,3/DeviceTree.d47ap.im4p",
        "[!] 1 guest patch(es) failed and were left in their prior state: system-launchd-cfw-jetsam",
        "[+] Guest environment updated; start the VM to pick it up",
    ]

    static func count(_ lines: [String]) -> Int {
        var warnings = VPhoneLaunchpadMaintenanceWarnings()
        for line in lines {
            warnings.read(line)
        }
        return warnings.count
    }

    static func main() {
        expect(count([]) == 0, "no output has no warning")
        expect(count(sample) == 3, "three warnings, got \(count(sample))")
        // Only those lines cross to the main actor; they must count the same.
        expect(count(sample.filter(VPhoneLaunchpadMaintenanceWarnings.isWarning)) == 3, "the warning lines alone count the same")
        expect(count(["Error: Unknown option '--work-parent'"]) == 1, "an argument error warns")
        expect(count(["[!]", "  [!]   "]) == 0, "a bare marker does not warn")
        expect(count(["the warning: is not at the start"]) == 0, "only a leading warning: counts")
        print("Maintenance warnings tests passed")
    }
}
