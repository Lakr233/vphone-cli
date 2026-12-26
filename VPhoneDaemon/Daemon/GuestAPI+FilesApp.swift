import Darwin
import Foundation

// MARK: - Files App

extension GuestAPI {
    static let filesAppGroup = "group.com.apple.FileProvider.LocalStorage"
    static let filesAppDropFolder = "vphone-drop"
    static let containerMetadataFilename = ".com.apple.mobile_container_manager.metadata.plist"

    /// The folder the Files app shows as On My iPhone: `File Provider Storage`
    /// in the LocalStorage app group, whose container UUID differs per device.
    static func filesAppRoot(in groups: String = "/var/mobile/Containers/Shared/AppGroup") throws -> String {
        let entries: [String]
        do {
            entries = try FileManager.default.contentsOfDirectory(atPath: groups)
        } catch {
            if isFilesAppMissingError(error) {
                throw GuestAPIError.notFound("Files app storage not found. Open Files once and try again.")
            }
            if isFilesAppPermissionError(error) {
                throw GuestAPIError.permission(
                    "Cannot list container metadata in \(groups): \(error.localizedDescription); "
                        + "requires com.apple.private.security.storage.MobileContainerManager",
                )
            }
            throw GuestAPIError.operationFailed("Cannot inspect \(groups): \(error.localizedDescription)")
        }

        var deniedCount = 0
        var firstDenied: String?
        var firstReadError: String?

        for name in entries.sorted() {
            let container = groups + "/" + name
            let metadataPath = container + "/" + containerMetadataFilename
            let data: Data
            do {
                data = try Data(contentsOf: URL(fileURLWithPath: metadataPath))
            } catch {
                if isFilesAppMissingError(error) { continue }
                if isFilesAppPermissionError(error) {
                    deniedCount += 1
                    firstDenied = firstDenied ?? error.localizedDescription
                } else {
                    firstReadError = firstReadError ?? error.localizedDescription
                }
                continue
            }
            let plist: Any
            do {
                plist = try PropertyListSerialization.propertyList(from: data, format: nil)
            } catch {
                firstReadError = firstReadError ?? error.localizedDescription
                continue
            }
            if let metadata = plist as? [String: Any],
               metadata["MCMMetadataIdentifier"] as? String == filesAppGroup
            {
                return container + "/File Provider Storage"
            }
        }

        if deniedCount > 0 {
            throw GuestAPIError.permission(
                "Cannot read container metadata in \(groups) (\(deniedCount) denied: \(firstDenied ?? "permission denied")); "
                    + "requires com.apple.private.security.storage.MobileContainerManager",
            )
        }
        if let firstReadError {
            throw GuestAPIError.operationFailed("Cannot read container metadata in \(groups): \(firstReadError)")
        }
        throw GuestAPIError.notFound("Files app storage not found. Open Files once and try again.")
    }

    private static func isFilesAppMissingError(_ error: Error) -> Bool {
        matchesFilesAppError(error, cocoaCodes: [NSFileReadNoSuchFileError, NSFileNoSuchFileError], posixCodes: [ENOENT, ENOTDIR])
    }

    private static func isFilesAppPermissionError(_ error: Error) -> Bool {
        matchesFilesAppError(error, cocoaCodes: [NSFileReadNoPermissionError], posixCodes: [EPERM, EACCES])
    }

    private static func matchesFilesAppError(_ error: Error, cocoaCodes: [Int], posixCodes: [Int32]) -> Bool {
        var current: NSError? = error as NSError
        var depth = 0
        while let ns = current, depth < 4 {
            if ns.domain == NSCocoaErrorDomain, cocoaCodes.contains(ns.code) { return true }
            if ns.domain == NSPOSIXErrorDomain, posixCodes.contains(Int32(ns.code)) { return true }
            current = ns.userInfo[NSUnderlyingErrorKey] as? NSError
            depth += 1
        }
        return false
    }

    /// Moves an uploaded file into On My iPhone › vphone-drop. Items there are
    /// shown by the Files app at once when they look like the ones it creates:
    /// owned by mobile, folders 755 and files 644, no extended attributes. A
    /// name already taken is kept; the new file gets " 2", " 3", … before its
    /// extension.
    static func saveToFilesApp(_ source: String, name: String) throws -> [String: Any] {
        guard !name.isEmpty, !name.contains("/"), name != ".", name != ".." else {
            throw GuestAPIError.invalidRequest("name must be a single file name", hint: "Use a non-empty name without slashes, not . or ..")
        }
        let manager = FileManager.default
        let root = try filesAppRoot()
        let directory = root + "/" + filesAppDropFolder
        let mobile: [FileAttributeKey: Any] = [.ownerAccountID: 501, .groupOwnerAccountID: 501]
        for path in [root, directory] where !manager.fileExists(atPath: path) {
            var attributes = mobile
            attributes[.posixPermissions] = 0o755
            try manager.createDirectory(atPath: path, withIntermediateDirectories: false, attributes: attributes)
        }

        let stem = (name as NSString).deletingPathExtension
        let suffix = (name as NSString).pathExtension
        var candidate = name
        var number = 2
        while manager.fileExists(atPath: directory + "/" + candidate) {
            candidate = suffix.isEmpty ? "\(stem) \(number)" : "\(stem) \(number).\(suffix)"
            number += 1
        }
        let destination = directory + "/" + candidate
        try manager.moveItem(atPath: source, toPath: destination)
        var attributes = mobile
        attributes[.posixPermissions] = 0o644
        try manager.setAttributes(attributes, ofItemAtPath: destination)
        return ["path": destination, "name": candidate, "folder": filesAppDropFolder]
    }
}
