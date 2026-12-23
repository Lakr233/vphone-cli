import AppKit
import Observation
import VPhoneInterfaceKit

// MARK: - State read from the guest

/// One backup `apps.removed_system` lists.
nonisolated struct VPhoneLaunchpadRemovedApp: Identifiable, Hashable, Sendable {
    let id: String
    let name: String
    let restorable: Bool

    static func list(_ result: [String: Any]) -> [Self] {
        let backups = result["backups"] as? [[String: Any]] ?? []
        var seen = Set<String>()
        return backups.compactMap { backup in
            guard let bundleID = backup["bundle_id"] as? String, seen.insert(bundleID).inserted else {
                return nil
            }
            let app = (backup["app"] as? String).map { $0.hasSuffix(".app") ? String($0.dropLast(4)) : $0 }
            let known = VPhoneLaunchpadSlimming.removableApps.first { $0.id == bundleID }?.name
            return Self(id: bundleID, name: known ?? app ?? bundleID, restorable: backup["restorable"] as? Bool ?? true)
        }
    }
}

// MARK: - Sheet

/// What a template's slimming left in one machine's guest, and how to undo
/// it there: the service profile, switched at once and taking effect when the
/// guest restarts, and the removed system apps, restored from the backups the
/// removal kept. Both go through vphoned, so the machine must be running.
final class VPhoneLaunchpadGuestSystemController: VPhoneSheetController {
    private let model: VPhoneLaunchpadModel
    private let machine: VPhoneLaunchpadMachinePath
    private let guest = VPhoneLaunchpadGuestSystem()
    /// Waits for the guest to come back after Restart Guest.
    private var restartTask: Task<Void, Never>?

    init(model: VPhoneLaunchpadModel, machine: VPhoneLaunchpadMachinePath) {
        self.model = model
        self.machine = machine
        super.init(
            title: String(localized: "\(machine.name) Guest System"),
            width: VPhoneLaunchpadSheetSize.width,
            keepsHeight: true,
        )
    }

    private var library: VPhoneLaunchpadMachineLibrary {
        model.machines
    }

    private var isRunning: Bool {
        #if DEBUG
            if VPhoneLaunchpadPreview.isActive {
                return VPhoneLaunchpadPreview.guestSystemRunning
            }
        #endif
        return library.state(of: machine) == .running
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        install(
            content: VPhoneFormView([servicesSection, appsSection])
                .fittingContent(limit: VPhoneLaunchpadSheetSize.tall - VPhoneLaunchpadSheetSize.chrome),
            actions: [VPhoneButton(String(localized: "Done")) { [weak self] in self?.dismissSheet() }.asDefault()],
        )
        observe { $0.updateServices() }
        observe { $0.updateApps() }
        task(id: { [weak self] in self?.isRunning ?? false }) { [weak self] in
            if let self, isRunning {
                await load()
            }
        }
        alertErrors { [guest] in guest.error } clear: { [guest] in guest.error = nil }
    }

    override func tasksDidStop() {
        super.tasksDidStop()
        restartTask?.cancel()
    }

    /// What stands in a control's place while there is nothing to show in it.
    private var placeholder: String {
        isRunning && guest.loadError == nil ? String(localized: "Loading…") : String(localized: "Unavailable")
    }

    private var isAvailable: Bool {
        isRunning && guest.loadError == nil
    }

    // MARK: - Services

    private static var profiles: [(String, String)] {
        [
            ("trimmed", String(localized: "Trimmed")),
            ("none", String(localized: "None")),
        ]
    }

    private lazy var profilePopUp = VPhonePopUp<String> { [guest] in guest.chosenProfile = $0 }

    private lazy var profileRow: VPhoneFormRow = {
        let title = String(localized: "Service Profile")
        profilePopUp.setAccessibilityLabel(title)
        return VPhoneFormRow(title, VPhoneStackView.horizontal([profilePopUp, applyButton]))
    }()

    private lazy var applyButton = VPhoneButton(String(localized: "Apply")) { [weak self] in
        Task { await self?.applyProfile() }
    }

    private lazy var servicesSection = VPhoneFormSection(
        String(localized: "Services"),
        footer: String(localized: "Trimmed turns off about 140 services a research machine rarely needs. None turns only those back on."),
        footerLines: 2,
        [profileRow],
    )

    private func updateServices() {
        let profile = isAvailable ? guest.profile : nil
        profileRow.isEnabled = profile != nil
        if profile == nil {
            profilePopUp.showOnly(placeholder)
        } else {
            profilePopUp.setOptions(Self.profiles)
            profilePopUp.selected = guest.chosenProfile
        }
        applyButton.isEnabled = !guest.isWorking && profile?.canApply(guest.chosenProfile) == true
        servicesSection.message = servicesMessage
    }

    /// Why nothing can be changed, else what the last change did and whether
    /// the guest still has to take it on.
    private var servicesMessage: VPhoneFormMessage? {
        guard isRunning else {
            return VPhoneFormMessage(String(localized: "Start \(machine.name) to change these."))
        }
        if let error = guest.loadError {
            var message = VPhoneFormMessage(error, color: .errorText)
            message.action = (String(localized: "Try Again"), { [weak self] in
                Task { await self?.load() }
            })
            return message
        }
        guard guest.profile != nil else { return nil }
        if guest.needsRestart, !guest.isRestarting {
            var message = VPhoneFormMessage.warning(
                String(localized: "The change takes effect when the guest restarts."),
                note: guest.profileNote,
            )
            if !guest.isWorking {
                message.action = (String(localized: "Restart Guest"), { [weak self] in
                    self?.restartTask = Task { await self?.restartGuest() }
                })
            }
            return message
        }
        return (guest.profileNote ?? (guest.profile?.supported == false
                ? String(localized: "This iOS version has no trimmed list.")
                : nil)).map { VPhoneFormMessage($0) }
    }

    // MARK: - Apps

    private var appCheckboxes: [String: VPhoneCheckbox] = [:]

    private lazy var restoreButton = VPhoneButton(String(localized: "Restore Selected")) { [weak self] in
        Task { await self?.restoreApps() }
    }

    private let restoredNote = String(localized: "A restored app returns to the Home Screen after SpringBoard restarts.")
    /// Room for every app a template can remove, before the guest says which.
    private let appList = VPhoneFormListView(visibleRows: VPhoneLaunchpadSlimming.removableApps.count)
    private lazy var appsSection = VPhoneFormSection(
        String(localized: "Removed System Apps"),
        footer: restoredNote,
        footerLines: 2,
        [appList, VPhoneFormRow(content: VPhoneStackView.horizontal([VPhoneSpacer(), restoreButton]))],
    )

    /// The apps the rows are for.
    private var listedApps: [VPhoneLaunchpadRemovedApp]?

    private func listApps(_ apps: [VPhoneLaunchpadRemovedApp]?) {
        listedApps = apps
        appCheckboxes = [:]
        appList.rows = (apps ?? []).map { app in
            let checkbox = VPhoneCheckbox(app.name) { [guest] isOn in
                if isOn {
                    guest.selectedApps.insert(app.id)
                } else {
                    guest.selectedApps.remove(app.id)
                }
            }
            checkbox.isEnabled = app.restorable
            appCheckboxes[app.id] = checkbox
            return VPhoneFormRow(content: VPhoneStackView.horizontal([
                checkbox,
                VPhoneSpacer(),
                VPhoneLabel(app.id, .caption, truncation: .byTruncatingMiddle),
            ]))
        }
    }

    private func updateApps() {
        let apps = isAvailable ? guest.removedApps : nil
        if apps != listedApps {
            listApps(apps)
        }
        appList.empty = apps == nil ? placeholder : String(localized: "No system app was removed.")
        for (id, checkbox) in appCheckboxes {
            checkbox.isOn = guest.selectedApps.contains(id)
        }
        restoreButton.isEnabled = !guest.isWorking && apps?.contains { guest.selectedApps.contains($0.id) } == true
        appsSection.message = nil
        if isAvailable, let note = guest.appsNote {
            var message = VPhoneFormMessage(note)
            message.note = restoredNote
            appsSection.message = message
        }
    }

    // MARK: - Calls

    private func load() async {
        #if DEBUG
            if VPhoneLaunchpadPreview.isActive {
                let profile = VPhoneLaunchpadServiceProfile(VPhoneLaunchpadPreview.serviceProfile)
                guest.profile = profile
                guest.chosenProfile = profile.profile
                guest.restartPending = VPhoneLaunchpadPreview.guestSystemRestartPending
                guest.profileNote = guest.restartPending ? String(localized: "\(0) turned off, \(141) turned back on.") : nil
                guest.removedApps = VPhoneLaunchpadRemovedApp.list(VPhoneLaunchpadPreview.removedSystemApps)
                guest.selectedApps = ["com.apple.news"]
                return
            }
        #endif
        guest.loadError = nil
        do {
            let state = try await VPhoneLaunchpadServiceProfile(library.guestCall(machine, "services.profile"))
            guest.profile = state
            guest.chosenProfile = state.profile
            guest.restartPending = await library.isGuestRestartPending(machine)
            let apps = try await VPhoneLaunchpadRemovedApp.list(library.guestCall(machine, "apps.removed_system"))
            guest.removedApps = apps
            guest.selectedApps.formIntersection(apps.map(\.id))
        } catch {
            guest.loadError = VPhoneLaunchpadError.message(for: error)
        }
    }

    private func applyProfile() async {
        guard let profile = guest.profile else {
            return
        }
        guest.isWorking = true
        defer { guest.isWorking = false }
        let params = profile.applyParams(for: guest.chosenProfile)
        // The boot the change is made in, to tell when the guest has restarted.
        let boot = await library.guestBoot(machine)
        do {
            let result = try await library.guestCall(machine, "services.profile.apply", params)
            library.recordServiceProfileApply(machine, result: result, boot: boot)
            guest.restartPending = library.pendingGuestRestarts[machine] != nil
            let disabled = (result["disabled"] as? [Any])?.count ?? 0
            let enabled = (result["enabled"] as? [Any])?.count ?? 0
            let failed = (result["failed"] as? [Any])?.count ?? 0
            var note = String(localized: "\(disabled) turned off, \(enabled) turned back on.")
            if failed > 0 {
                note = String(sentences: [note, String(localized: "\(failed) could not be changed.")])
            }
            guest.profileNote = note
            guest.profile = try await VPhoneLaunchpadServiceProfile(library.guestCall(machine, "services.profile"))
        } catch {
            guest.error = VPhoneLaunchpadError(
                String(localized: "Unable to Change the Service Profile"),
                detail: VPhoneLaunchpadError.message(for: error),
            )
        }
    }

    /// Restarts the guest, then waits up to three minutes for it to answer
    /// from a new boot and reads its state again.
    private func restartGuest() async {
        guest.isWorking = true
        defer { guest.isWorking = false }
        guest.isRestarting = true
        defer { guest.isRestarting = false }
        let waiting = await VPhoneLaunchpadPendingRestart(boot: library.guestBoot(machine))
        do {
            _ = try await library.guestCall(machine, "system.reboot", ["force": true], timeout: 30)
            guest.profileNote = String(localized: "The guest is restarting.")
        } catch {
            guest.error = VPhoneLaunchpadError(
                String(localized: "Unable to Restart the Guest"),
                detail: VPhoneLaunchpadError.message(for: error),
            )
            return
        }
        for _ in 0 ..< 60 {
            try? await Task.sleep(for: .seconds(3))
            guard !Task.isCancelled, isRunning else {
                break
            }
            if await waiting.hasRestarted(currentBoot: library.guestBoot(machine)) {
                guest.profileNote = String(localized: "The guest has restarted.")
                library.forgetPendingRestart(machine)
                await load()
                return
            }
        }
        // It did not come back in time: the restart is still to be done.
        guest.profileNote = nil
    }

    private func restoreApps() async {
        guest.isWorking = true
        defer { guest.isWorking = false }
        let identifiers = guest.selectedApps.sorted()
        do {
            let result = try await library.guestCall(machine, "apps.restore_system", ["bundle_ids": identifiers, "force": true])
            let results = result["results"] as? [[String: Any]] ?? []
            let restored = results.filter { $0["status"] as? String == "restored" }.count
            guest.appsNote = String(AttributedString(localized: "^[\(restored) app](inflect: true) restored.").characters)
            guest.selectedApps = []
        } catch {
            guest.error = VPhoneLaunchpadError(
                String(localized: "Unable to Restore the Apps"),
                detail: VPhoneLaunchpadError.message(for: error),
            )
        }
        do {
            guest.removedApps = try await VPhoneLaunchpadRemovedApp.list(library.guestCall(machine, "apps.removed_system"))
        } catch {
            guest.loadError = VPhoneLaunchpadError.message(for: error)
        }
    }
}

// MARK: - State

/// What the guest last said, and what is chosen but not applied yet.
@Observable
final class VPhoneLaunchpadGuestSystem {
    var profile: VPhoneLaunchpadServiceProfile?
    /// A change the guest takes on only when it restarts, kept by the library
    /// until it has (`VPhoneLaunchpadPendingRestart`).
    var restartPending = false
    var chosenProfile = "trimmed"
    var removedApps: [VPhoneLaunchpadRemovedApp]?
    var selectedApps: Set<String> = []
    var loadError: String?
    var isWorking = false
    /// While the note says how the restart goes.
    var isRestarting = false
    /// What the last change did, under its section.
    var profileNote: String?
    var appsNote: String?
    var error: VPhoneLaunchpadError?

    /// The guest's own word, or a change Launchpad applied that the guest
    /// no longer reports: switching to None clears its record.
    var needsRestart: Bool {
        profile?.rebootRequired == true || restartPending
    }
}
