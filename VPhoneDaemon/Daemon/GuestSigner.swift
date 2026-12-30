import Darwin
import Foundation
import VPhoneSign

/// Only a Safari web extension needs the host's Apple ad hoc signature.
/// Keep other apps on the default style so they retain executable self-remap.
@_cdecl("vp_has_safari_web_extension")
func vpHasSafariWebExtension(_ appPath: UnsafePointer<CChar>) -> Bool {
    let plugins = URL(fileURLWithPath: String(cString: appPath)).appendingPathComponent("PlugIns")
    guard let entries = try? FileManager.default.contentsOfDirectory(at: plugins, includingPropertiesForKeys: nil) else {
        return false
    }
    return entries.contains { entry in
        guard entry.pathExtension == "appex",
              let data = try? Data(contentsOf: entry.appendingPathComponent("Info.plist")),
              let info = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let extensionInfo = info["NSExtension"] as? [String: Any]
        else { return false }
        return extensionInfo["NSExtensionPointIdentifier"] as? String == "com.apple.Safari.web-extension"
    }
}

/// vphone prepares each executable's guest entitlements before IcliKit installs it.
/// Sign them with the same bundled signer used by the host CLI, without a
/// package-manager supplied ldid executable inside the VM.
@_cdecl("vp_guest_sign_binary")
func vpGuestSignBinary(
    _ path: UnsafePointer<CChar>?,
    _ entitlementsPath: UnsafePointer<CChar>?,
    _ certificatePath: UnsafePointer<CChar>?,
    _ identifier: UnsafePointer<CChar>?,
    _ appleAdHoc: Bool,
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
        } else if appleAdHoc {
            options.style = .appleAdHoc
        }
        try VPhoneSigner.sign(fileAt: fileURL, options: options)
        return nil
    } catch {
        return strdup(String(describing: error))
    }
}
