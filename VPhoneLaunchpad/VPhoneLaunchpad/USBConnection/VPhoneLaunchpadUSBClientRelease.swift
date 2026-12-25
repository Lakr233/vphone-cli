import VPhoneCoreKit

/// The pinned usbip-macos release and the signature it must carry live in
/// VPhoneCoreKit (`VPhoneKit/VPhoneCoreKit/Process/VPhoneUSBClient.swift`),
/// where `vphone-hv` reads them too when it starts the client for a host link.
typealias VPhoneLaunchpadUSBClientRelease = VPhoneUSBClientRelease
typealias VPhoneLaunchpadUSBClientIdentity = VPhoneUSBClientIdentity
