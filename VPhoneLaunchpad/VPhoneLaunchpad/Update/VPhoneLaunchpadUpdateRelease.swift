import Foundation

/// A release of Launchpad itself: its notarized zip, checked against the
/// SHA-256 GitHub records for it. The zip is attached by hand some time after
/// the release, so the newest release may not have one yet.
nonisolated struct VPhoneLaunchpadUpdateRelease: Equatable, Sendable {
    let version: String
    let downloadURL: URL
    let size: Int64
    let sha256: String
    let page: URL

    enum Answer: Equatable, Sendable {
        case upToDate
        case available(VPhoneLaunchpadUpdateRelease)
        /// A newer release is out, but none has its notarized zip.
        case notReady(version: String)
    }

    static func latest(after installed: String) async throws -> Answer {
        var request = URLRequest(
            url: VPhoneLaunchpadRelease.endpoint,
            cachePolicy: .reloadIgnoringLocalCacheData,
            timeoutInterval: 30,
        )
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("vphone-launchpad", forHTTPHeaderField: "User-Agent")
        let (data, response) = try await URLSession.shared.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else {
            throw VPhoneLaunchpadError(String(localized: "Unable to load releases from GitHub. Try again later."))
        }
        return try answer(in: data, after: installed)
    }

    /// The highest version above `installed` that can be installed, from
    /// GitHub's list of releases.
    static func answer(in data: Data, after installed: String) throws -> Answer {
        let newer = try JSONDecoder().decode([Payload].self, from: data)
            .filter { release in
                !release.draft && !release.prerelease && VPhoneLaunchpadNames.series(of: release.tag_name) != nil
                    && release.tag_name.compare(installed, options: .numeric) == .orderedDescending
            }
            .sorted { $0.tag_name.compare($1.tag_name, options: .numeric) == .orderedDescending }
        for release in newer {
            let name = "vphone-launchpad-\(release.tag_name)-notarized.zip"
            guard let asset = release.assets.first(where: { $0.name == name }),
                  let digest = asset.digest, digest.hasPrefix("sha256:"),
                  asset.browser_download_url.scheme == "https"
            else { continue }
            return .available(VPhoneLaunchpadUpdateRelease(
                version: release.tag_name,
                downloadURL: asset.browser_download_url,
                size: asset.size,
                sha256: String(digest.dropFirst("sha256:".count)),
                page: release.html_url,
            ))
        }
        return newer.first.map { .notReady(version: $0.tag_name) } ?? .upToDate
    }

    private struct Payload: Decodable {
        struct Asset: Decodable {
            let name: String
            let size: Int64
            let digest: String?
            let browser_download_url: URL
        }

        let tag_name: String
        let html_url: URL
        let draft: Bool
        let prerelease: Bool
        let assets: [Asset]
    }
}
