import Darwin
import Foundation
import os
import VPhoneCoreKit

// MARK: - Files

extension VPhoneGuestControl {
    func listFiles(path: String) async throws -> [[String: Any]] {
        let value = try await callList("files.list", key: "entries", params: ["path": path])
        guard let entries = value["entries"] as? [[String: Any]] else {
            throw ControlError.protocolError("missing file entries")
        }
        return entries
    }

    func downloadFile(path: String) async throws -> Data {
        let response = try await http(method: "GET", path: filePath(path), limits: .download)
        guard response.status == 200 else { throw try httpError(response) }
        return response.body
    }

    func uploadFile(path: String, data: Data, permissions: String = "644") async throws {
        let response = try await http(
            method: "PUT",
            path: filePath(path, mode: permissions),
            body: data,
            contentType: "application/octet-stream",
            limits: .upload,
        )
        guard response.status == 200 else { throw try httpError(response) }
    }

    /// Streams the host file at `localURL` to `path` in the guest, a chunk at
    /// a time, so its size is not limited by memory or by a JSON body.
    /// vphoned writes it beside `path` and renames it once every byte is in.
    /// Returns the size written.
    func pushFile(from localURL: URL, to path: String, permissions: String) async throws -> Int64 {
        let response = try await http(
            method: "PUT",
            path: filePath(path, mode: permissions),
            contentType: "application/octet-stream",
            limits: .fileTransfer,
            upload: localURL,
        )
        guard response.status == 200 else { throw try httpError(response) }
        let reply = try? JSONSerialization.jsonObject(with: response.body) as? [String: Any]
        let result = reply?["result"] as? [String: Any]
        return (result?["size"] as? NSNumber)?.int64Value ?? 0
    }

    /// Streams the guest file at `path` to `localURL` on the host. The bytes
    /// go to a hidden file beside `localURL`, which replaces it only once the
    /// whole file has arrived. Returns the size written.
    func pullFile(_ path: String, to localURL: URL) async throws -> Int64 {
        let temporary = localURL.deletingLastPathComponent()
            .appendingPathComponent(".\(localURL.lastPathComponent).vphone-\(UUID().uuidString).part")
        guard FileManager.default.createFile(atPath: temporary.path, contents: nil) else {
            throw ControlError.guestError("Could not create \(temporary.path)")
        }
        do {
            let handle = try FileHandle(forWritingTo: temporary)
            let response: VPhoneHTTPResponse
            do {
                response = try await http(method: "GET", path: filePath(path), limits: .fileTransfer, download: handle)
                try handle.close()
            } catch {
                try? handle.close()
                throw error
            }
            guard response.status == 200 else { throw try httpError(response) }
            guard rename(temporary.path, localURL.path) == 0 else {
                throw ControlError.guestError("Could not replace \(localURL.path): \(String(cString: strerror(errno)))")
            }
            return response.streamedLength
        } catch {
            unlink(temporary.path)
            throw error
        }
    }

    func createDirectory(path: String) async throws {
        _ = try await call("files.mkdir", params: ["path": path])
    }

    func deleteFile(path: String) async throws {
        _ = try await call("files.remove", params: ["path": path, "recursive": true])
    }

    func renameFile(from: String, to: String) async throws {
        _ = try await call("files.rename", params: ["from": from, "to": to])
    }

    func installIPA(localURL: URL) async throws -> String {
        let data = try Data(contentsOf: localURL, options: .mappedIfSafe)
        let path = "/var/mobile/Documents/vphone-installs/\(UUID().uuidString)-\(localURL.lastPathComponent)"
        try await createDirectory(path: "/var/mobile/Documents/vphone-installs")
        try await uploadFile(path: path, data: data)
        defer { Task { try? await deleteFile(path: path) } }
        let result = try await call("apps.install", params: ["path": path, "registration": "User"])
        return result["msg"] as? String ?? "Installed \(localURL.lastPathComponent)."
    }

    /// Where the Files app shows a dropped file: On My iPhone › vphone-drop.
    static let dropFolder = "vphone-drop"

    /// Uploads a file dropped on the window, then has vphoned move it into
    /// the Files app's On My iPhone › vphone-drop. vphoned finds that storage,
    /// keeps a name already taken by numbering the new one, and gives the
    /// file the owner and mode the Files app uses. Returns the name used.
    func saveDroppedFile(localURL: URL) async throws -> String {
        guard guestCapabilities.contains("files_app_drop") else {
            throw ControlError.unsupportedCapability("files_app_drop")
        }
        let data = try Data(contentsOf: localURL, options: .mappedIfSafe)
        let path = "/var/root/Library/Caches/vphoned-drop-\(UUID().uuidString)"
        try await createDirectory(path: "/var/root/Library/Caches")
        try await uploadFile(path: path, data: data)
        do {
            let result = try await call(
                "files.save_to_files_app", params: ["path": path, "name": localURL.lastPathComponent],
            )
            return result["name"] as? String ?? localURL.lastPathComponent
        } catch {
            try? await deleteFile(path: path)
            throw error
        }
    }

    func filePath(_ guestPath: String, mode: String? = nil) throws -> String {
        guard guestPath.hasPrefix("/"), !guestPath.contains("\0") else {
            throw ControlError.protocolError("guest path must be absolute")
        }
        var components = URLComponents()
        components.path = "/v1/files/content"
        components.queryItems = [URLQueryItem(name: "path", value: guestPath)]
        if let mode {
            components.queryItems?.append(URLQueryItem(name: "mode", value: mode))
        }
        return components.string ?? ""
    }

    /// A VSOCK connection of its own for a route that streams for as long as
    /// it is open, rather than answering once. The caller owns it from here:
    /// every other request sets a read timeout and closes when its reply is
    /// complete, neither of which suits a terminal that is idle most of the
    /// time. `VPhoneGuestShellChannel` is the only caller.
}
