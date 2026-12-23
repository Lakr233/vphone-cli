import CryptoKit
import Foundation

/// Streams one file from GitHub into a fresh temporary directory, hashing as
/// it goes. Release assets redirect to storage on
/// another host, which gets the request without the token.
nonisolated enum VPhoneLaunchpadDownload {
    /// The response is, or became, larger than the caller allows.
    struct TooLarge: Error {
        let received: Int64
    }

    /// Returns the file and its hex SHA-256. The caller removes the file's
    /// directory when it is done with it. A response other than 200 throws
    /// what `refused` makes of its status code, and one longer than `limit`
    /// throws `TooLarge`. A download that fails leaves nothing behind.
    static func fetch(
        _ request: URLRequest,
        as name: String,
        in temporaryFolder: URL = FileManager.default.temporaryDirectory,
        limit: Int64 = .max,
        refused: @Sendable (Int) -> Error,
        progress: @escaping @Sendable (Int64) -> Void,
    ) async throws -> (URL, String) {
        var request = request
        request.setValue("vphone-launchpad", forHTTPHeaderField: "User-Agent")
        let (bytes, response) = try await URLSession.shared.bytes(for: request, delegate: RedirectWithoutToken())
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 else {
            throw refused(status)
        }
        guard response.expectedContentLength <= limit else {
            throw TooLarge(received: response.expectedContentLength)
        }

        let directory = temporaryFolder
            .appendingPathComponent("vphone-launchpad-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700],
        )
        var isComplete = false
        defer {
            if !isComplete {
                try? FileManager.default.removeItem(at: directory)
            }
        }
        let file = directory.appendingPathComponent(name)
        FileManager.default.createFile(atPath: file.path, contents: nil)
        let output = try FileHandle(forWritingTo: file)
        defer { try? output.close() }

        var hasher = SHA256()
        var buffer = Data()
        buffer.reserveCapacity(1 << 20)
        var received: Int64 = 0
        for try await byte in bytes {
            buffer.append(byte)
            if buffer.count >= 1 << 20 {
                hasher.update(data: buffer)
                try output.write(contentsOf: buffer)
                received += Int64(buffer.count)
                guard received <= limit else {
                    throw TooLarge(received: received)
                }
                progress(received)
                buffer.removeAll(keepingCapacity: true)
            }
        }
        hasher.update(data: buffer)
        try output.write(contentsOf: buffer)
        received += Int64(buffer.count)
        guard received <= limit else {
            throw TooLarge(received: received)
        }
        progress(received)

        let digest = hasher.finalize().map { String(format: "%02x", $0) }.joined()
        isComplete = true
        return (file, digest)
    }

    /// The token is for api.github.com only. The signed storage URL it
    /// redirects to needs none and must not see it. A redirect away from HTTPS
    /// is not followed, so its response is refused like any other but 200.
    private final class RedirectWithoutToken: NSObject, URLSessionTaskDelegate, Sendable {
        func urlSession(
            _: URLSession,
            task: URLSessionTask,
            willPerformHTTPRedirection _: HTTPURLResponse,
            newRequest request: URLRequest,
            completionHandler: @escaping @Sendable (URLRequest?) -> Void,
        ) {
            guard request.url?.scheme == "https" else {
                completionHandler(nil)
                return
            }
            var request = request
            if request.url?.host != task.originalRequest?.url?.host {
                request.setValue(nil, forHTTPHeaderField: "Authorization")
            }
            completionHandler(request)
        }
    }
}
