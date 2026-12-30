import Darwin
import Foundation
import VPhoneSign

/// vphone prepares each executable's guest entitlements before IcliKit installs it.
/// Sign them with the same bundled signer used by the host CLI, without a
/// package-manager supplied ldid executable inside the VM.
@_cdecl("vp_guest_sign_binary")
func vpGuestSignBinary(
    _ path: UnsafePointer<CChar>?,
    _ entitlementsPath: UnsafePointer<CChar>?,
    _ certificatePath: UnsafePointer<CChar>?,
    _ identifier: UnsafePointer<CChar>?,
) -> UnsafeMutablePointer<CChar>? {
    guard let path else { return strdup("Missing executable path") }

    do {
        let fileURL = URL(fileURLWithPath: String(cString: path))
        var options = VPhoneSignOptions()
        if let identifier {
            let value = String(cString: identifier)
            if !value.isEmpty {
                options.identifier = value
            }
        }
        if options.identifier == nil {
            options.identifier = try? VPhoneSigner.identifier(ofFileAt: fileURL)
        }
        if let entitlementsPath {
            options.entitlements = try Data(
                contentsOf: URL(fileURLWithPath: String(cString: entitlementsPath)),
                options: .mappedIfSafe,
            )
        } else {
            options.mergesExisting = true
        }
        if let certificatePath {
            options.mergesExisting = true
            options.identity = try VPhoneSignIdentity(
                pkcs12: Data(
                    contentsOf: URL(fileURLWithPath: String(cString: certificatePath)),
                    options: .mappedIfSafe,
                ),
                password: "",
            )
        } else {
            // Safari checks the containing app's signature when discovering web extensions.
            options.style = .appleAdHoc
        }
        try VPhoneSigner.sign(fileAt: fileURL, options: options)
        return nil
    } catch {
        return strdup(String(describing: error))
    }
}
