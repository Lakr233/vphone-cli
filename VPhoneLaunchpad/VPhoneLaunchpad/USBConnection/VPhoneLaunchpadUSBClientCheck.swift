import Foundation
import VPhoneCoreKit

/// `VPhoneUSBClientCheck`, with each failure as the problem Launchpad shows.
nonisolated enum VPhoneLaunchpadUSBClientCheck {
    typealias Verified = VPhoneUSBClientCheck.Verified

    static func app(
        _ app: URL,
        _ identity: VPhoneLaunchpadUSBClientIdentity,
        system: OperatingSystemVersion = ProcessInfo.processInfo.operatingSystemVersion,
    ) throws -> Verified {
        try presented { try VPhoneUSBClientCheck.app(app, identity, system: system) }
    }

    static func image(_ image: URL, _ identity: VPhoneLaunchpadUSBClientIdentity) throws {
        try presented { try VPhoneUSBClientCheck.image(image, identity) }
    }

    static func process(_ pid: pid_t, _ identity: VPhoneLaunchpadUSBClientIdentity) throws {
        try presented { try VPhoneUSBClientCheck.process(pid, identity) }
    }

    static func supports(_ minimum: String, system: OperatingSystemVersion) -> Bool {
        VPhoneUSBClientCheck.supports(minimum, system: system)
    }

    private static func presented<Result>(_ check: () throws -> Result) throws -> Result {
        do {
            return try check()
        } catch let failure as VPhoneUSBClientCheck.Failure {
            switch failure {
            case let .unexpectedContent(reason): throw VPhoneLaunchpadUSBClientProblem.unexpectedContent(reason)
            case let .untrusted(reason): throw VPhoneLaunchpadUSBClientProblem.untrusted(reason)
            case let .wrongEntitlements(found): throw VPhoneLaunchpadUSBClientProblem.wrongEntitlements(found)
            case let .needsNewerSystem(version): throw VPhoneLaunchpadUSBClientProblem.needsNewerSystem(version)
            }
        }
    }
}
