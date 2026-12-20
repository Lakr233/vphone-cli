import Darwin
import Foundation
import os
import VPhoneCoreKit

// MARK: - Bootstrap & Power

extension VPhoneGuestControl {
    func installBootstrap(layout: String, localURL: URL? = nil) async throws -> [String: Any] {
        guard guestCapabilities.contains("bootstrap_install") else {
            throw ControlError.unsupportedCapability("bootstrap_install")
        }
        if let localURL {
            let size = try FileManager.default.attributesOfItem(atPath: localURL.path)[.size] as? Int ?? 0
            guard localURL.pathExtension.lowercased() == "deb", size > 0, size <= 64 * 1024 * 1024 else {
                throw ControlError.guestError("Choose an Irisin .deb file no larger than 64 MiB.")
            }
            let data = try Data(contentsOf: localURL, options: .mappedIfSafe)
            let path = "/var/root/Library/Caches/vphoned-irisin-\(UUID().uuidString).deb"
            try await createDirectory(path: "/var/root/Library/Caches")
            try await uploadFile(path: path, data: data)
            defer { Task { try? await deleteFile(path: path) } }
            return try await callBootstrapInstall(["layout": layout, "package_path": path])
        }
        return try await callBootstrapInstall(["layout": layout])
    }

    /// vphoned refuses a second install. A current guest says so with an error
    /// code; an older one only with this message.
    func callBootstrapInstall(_ params: [String: Any]) async throws -> [String: Any] {
        do {
            return try await call("bootstrap.install", params: params)
        } catch let ControlError.guestError(message)
            where message.hasPrefix("Irisin bootstrap already completed")
        {
            throw ControlError.bootstrapAlreadyInstalled(message)
        }
    }

    /// The completed installation vphoned would refuse to install over, or nil
    /// when there is none or the guest cannot be asked. Only `jbroot` marks a
    /// completed install; `roots` also lists foreign roots install may reuse.
    func completedBootstrap() async -> (root: String, layout: String)? {
        guard guestCapabilities.contains("bootstrap_uninstall"),
              let installation = try? await call("bootstrap.inspect"),
              let root = installation["jbroot"] as? String, !root.isEmpty
        else { return nil }
        return (root, installation["layout"] as? String ?? "")
    }

    func bootstrapStatus() async throws -> [String: Any] {
        try await call("bootstrap.status")
    }

    /// Installs the initial package set into an installed bootstrap.
    ///
    /// This one runs far past the read and relay timeouts, so a thrown error is
    /// as likely to be a lost reply as a failure. Callers follow
    /// `bootstrapStatus` with `VPhoneBootstrapPackagesStatus` instead of
    /// taking the throw at face value.
    func installBootstrapPackages() async throws -> [String: Any] {
        guard guestCapabilities.contains("bootstrap_packages") else {
            throw ControlError.unsupportedCapability("bootstrap_packages")
        }
        return try await call("bootstrap.packages")
    }

    func installedBootstrap() async throws -> [String: Any] {
        guard guestCapabilities.contains("bootstrap_uninstall") else {
            throw ControlError.unsupportedCapability("bootstrap_uninstall")
        }
        return try await call("bootstrap.inspect")
    }

    func uninstallBootstrap(at roots: [String], reboot: Bool) async throws -> [String: Any] {
        guard guestCapabilities.contains("bootstrap_uninstall") else {
            throw ControlError.unsupportedCapability("bootstrap_uninstall")
        }
        return try await call("bootstrap.uninstall", params: ["roots": roots, "reboot": reboot, "force": true])
    }

    /// `uicache -a` for the bootstrap: vphoned registers every app under the
    /// bootstrap's /Applications again through LaunchServices.
    func rebuildBootstrapAppRegistrations() async throws -> [String: Any] {
        guard guestCapabilities.contains("bootstrap_uninstall") else {
            throw ControlError.unsupportedCapability("bootstrap_uninstall")
        }
        return try await call("system.uicache")
    }

    /// Asks the guest to restart. The guest usually restarts before it can
    /// reply, so a dropped connection is the expected result.
    func restartGuest() async throws {
        guard guestCapabilities.contains("system_control") else {
            throw ControlError.unsupportedCapability("system_control")
        }
        _ = try await call("system.reboot", params: ["force": true])
    }

    /// Asks the guest to shut down. The virtual machine stops with it, so a
    /// dropped connection is the expected result.
    func shutDownGuest() async throws {
        guard guestCapabilities.contains("system_shutdown") else {
            throw ControlError.unsupportedCapability("system_shutdown")
        }
        _ = try await call("system.shutdown", params: ["force": true])
    }

}
