import CoreFoundation
import Foundation

/// State and RPC shaping for the system TLS bypass. The injected dylib reads
/// the marker when an app starts; a changed setting therefore resprings so no
/// app keeps the previous verification behavior. Missing or malformed state is
/// always off.
enum GuestSSLKillswitch {
    static let libraryPath = "/usr/lib/libsslbypass.dylib"
    static let markerPath = "/var/db/vphone/ssl-bypass.plist"

    static func status(libraryPath: String = libraryPath, markerPath: String = markerPath) -> [String: Any] {
        [
            "present": FileManager.default.isReadableFile(atPath: libraryPath),
            "controllable": true,
            "enabled": markerEnabled(at: markerPath),
        ]
    }

    static func set(_ params: [String: Any], libraryPath: String = libraryPath, markerPath: String = markerPath,
                    respring: () -> Any) throws -> [String: Any] {
        guard let raw = params["enabled"] else {
            throw GuestAPIError.invalidRequest("enabled is required", hint: "Pass enabled as true or false")
        }
        guard let number = raw as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else {
            throw GuestAPIError.invalidRequest("enabled must be a boolean", hint: "Pass enabled as true or false")
        }
        let requested = number.boolValue
        var result = status(libraryPath: libraryPath, markerPath: markerPath)
        guard result["present"] as? Bool == true else {
            throw GuestAPIError.unavailable("The SSL bypass dylib is not installed in this guest")
        }
        let previous = result["enabled"] as? Bool == true
        result["changed"] = previous != requested
        guard previous != requested else { return result }

        do {
            let marker = URL(fileURLWithPath: markerPath)
            try FileManager.default.createDirectory(at: marker.deletingLastPathComponent(), withIntermediateDirectories: true)
            let data = try PropertyListSerialization.data(fromPropertyList: ["Enabled": requested], format: .xml, options: 0)
            try data.write(to: marker, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: marker.path)
        } catch {
            throw GuestAPIError.operationFailed("Could not save the SSL bypass setting: \(error.localizedDescription)")
        }
        result = status(libraryPath: libraryPath, markerPath: markerPath)
        result["changed"] = true
        result["respring"] = respring()
        return result
    }

    private static func markerEnabled(at path: String) -> Bool {
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
              let object = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil),
              let dictionary = object as? [String: Any],
              let value = dictionary["Enabled"] as? NSNumber,
              CFGetTypeID(value) == CFBooleanGetTypeID()
        else { return false }
        return value.boolValue
    }
}
