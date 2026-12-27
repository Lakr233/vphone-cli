import Foundation
import Testing
import VPhoneCoreKit

struct GuestLaunchPlannerTests {
    @Test func `launch planner requires vphone-hv with the public hypervisor entitlement`() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        // Missing binary -> missingCompanion
        let missing = root.appendingPathComponent("vphone-hv")
        #expect(throws: VPhoneGuestLaunchError.self) {
            _ = try VPhoneGuestLaunchPlanner(executable: missing)
        }

        // Unentitled binary -> missingEntitlements
        let unentitled = root.appendingPathComponent("vphone-hv-unentitled")
        try FileManager.default.copyItem(at: URL(fileURLWithPath: "/usr/bin/true"), to: unentitled)
        _ = try VPhoneProcessRunner.runCapturing(
            URL(fileURLWithPath: "/usr/bin/codesign"),
            ["--force", "--sign", "-", unentitled.path],
        )
        #expect(throws: VPhoneGuestLaunchError.self) {
            _ = try VPhoneGuestLaunchPlanner(executable: unentitled)
        }

        // Signed with ONLY com.apple.security.hypervisor -> passes under Full SIP
        let entitlements = root.appendingPathComponent("hv.entitlements")
        try """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0"><dict><key>com.apple.security.hypervisor</key><true/></dict></plist>
        """.write(to: entitlements, atomically: true, encoding: .utf8)
        let entitled = root.appendingPathComponent("vphone-hv")
        try FileManager.default.copyItem(at: URL(fileURLWithPath: "/usr/bin/true"), to: entitled)
        let sign = try VPhoneProcessRunner.runCapturing(
            URL(fileURLWithPath: "/usr/bin/codesign"),
            ["--force", "--sign", "-", "--entitlements", entitlements.path, entitled.path],
        )
        try #require(sign.succeeded)

        let planner = try VPhoneGuestLaunchPlanner(executable: entitled)
        #expect(planner.guestExecutable == entitled)
        #expect(planner.plan(["--config", "c"]).executable == entitled)
        #expect(planner.plan(["--config", "c"]).arguments == ["--config", "c"])

        // A web URL can have the same path as the entitled file.
        let remote = try #require(URL(string: "https://example.invalid\(entitled.path(percentEncoded: true))"))
        #expect(throws: VPhoneGuestLaunchError.self) {
            _ = try VPhoneGuestLaunchPlanner(executable: remote)
        }
    }
}
