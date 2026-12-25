import Foundation
import Observation

/// Looks for a newer Launchpad on GitHub when the user asks for it, and only
/// then, and replaces this copy with it when the user agrees.
@MainActor
@Observable
final class VPhoneLaunchpadUpdater {
    struct Installation {
        var step: VPhoneLaunchpadUpdateInstaller.Step?
        var received: Int64 = 0
        var error: VPhoneLaunchpadError?

        var isRunning: Bool {
            step != nil && error == nil
        }
    }

    /// What a check the user asked for has to say, when it is not an update
    /// to install.
    struct Outcome {
        let id = UUID()
        let title: String
        let message: String
        /// Where to get an update this copy cannot install.
        var page: URL?
    }

    static var installedVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"
    }

    /// The update on offer.
    private(set) var release: VPhoneLaunchpadUpdateRelease?
    private(set) var installation = Installation()
    private(set) var isChecking = false
    var outcome: Outcome?

    /// Opens the sheet that offers `release`.
    @ObservationIgnored var showOffer: () -> Void = {}
    /// Whether quitting now would stop work of the user.
    @ObservationIgnored var isBusy: () -> Bool = { false }

    private let installer = VPhoneLaunchpadUpdateInstaller()
    @ObservationIgnored private var installTask: Task<Void, Never>?
    /// Set once the new copy is in place, and this one only has to quit.
    @ObservationIgnored private var isReplaced = false

    // MARK: - Check

    /// Check for Updates… in the menu, the only thing that starts a check.
    func check() async {
        guard !isChecking, !installation.isRunning else {
            return
        }
        isChecking = true
        defer { isChecking = false }
        let installed = Self.installedVersion
        do {
            switch try await VPhoneLaunchpadUpdateRelease.latest(after: installed) {
            case .upToDate:
                outcome = Outcome(
                    title: String(localized: "No Update Available"),
                    message: String(localized: "Launchpad \(installed) is the latest version."),
                )
            case let .notReady(version):
                outcome = Outcome(
                    title: String(localized: "Update Not Ready"),
                    message: String(localized: "Launchpad \(version) is out, but its notarized download is not ready yet. Try again later."),
                )
            case let .available(release):
                do {
                    _ = try await installer.team()
                    offer(release)
                } catch {
                    outcome = Outcome(
                        title: String(localized: "Launchpad \(release.version) Is Available"),
                        message: error.localizedDescription,
                        page: release.page,
                    )
                }
            }
        } catch {
            outcome = Outcome(title: String(localized: "Unable to Check for Updates"), message: error.localizedDescription)
        }
    }

    private func offer(_ release: VPhoneLaunchpadUpdateRelease) {
        guard !installation.isRunning, !isReplaced else {
            return
        }
        self.release = release
        installation = Installation()
        showOffer()
    }

    // MARK: - Install

    func install() {
        guard let release, !installation.isRunning, !isReplaced else {
            return
        }
        guard !isBusy() else {
            installation = Installation(error: Self.busy)
            return
        }
        installation = Installation(step: .download)
        installTask = Task { await performInstall(release) }
    }

    private func performInstall(_ release: VPhoneLaunchpadUpdateRelease) async {
        do {
            let staged = try await installer.prepare(release) { step in
                DispatchQueue.main.async { MainActor.assumeIsolated { self.installation.step = step } }
            } progress: { received in
                DispatchQueue.main.async { MainActor.assumeIsolated { self.installation.received = received } }
            }
            // From here to the swap nothing else runs on the main actor.
            guard !Task.isCancelled, !isBusy() else {
                installer.discard(staged)
                throw Task.isCancelled ? CancellationError() : Self.busy
            }
            installation.step = .install
            try installer.install(staged)
            isReplaced = true
        } catch is CancellationError {
            installation = Installation()
            return
        } catch {
            installation.error = VPhoneLaunchpadError(actionFailure: error)
            return
        }
        VPhoneLaunchpadRelaunch.quit()
    }

    private static var busy: VPhoneLaunchpadError {
        VPhoneLaunchpadError(String(localized: "Launchpad is still creating, importing or exporting a machine, or installing a Core Bundle. Update when it has finished."))
    }

    func cancel() {
        installTask?.cancel()
    }

    /// What earlier updates left, removed at launch.
    func clearLeftovers() {
        installer.clearLeftovers()
    }

    /// Called as Launchpad quits.
    func openNewCopy() {
        if isReplaced {
            VPhoneLaunchpadRelaunch.open(installer.app)
        }
    }

    // MARK: - Preview

    #if DEBUG
        func applyPreview(_ release: VPhoneLaunchpadUpdateRelease?, installation: Installation = Installation()) {
            self.release = release
            self.installation = installation
        }
    #endif
}
