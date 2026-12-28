import Foundation

/// Every way the two forms are set up.
extension NewMachineArgumentsRun {
    private static func onPage(
        _ page: VPhoneLaunchpadNewMachineController.Page,
        _ setUp: @escaping SetUp,
    ) -> SetUp {
        { form in
            await form.open(page)
            await setUp(form)
        }
    }

    private static let bootChainPatch = "iBSS serial label"
    private static let guestPatch = "Camera in the shared cache"

    static let newMachines: [(String, SetUp)] = [
        // Families
        ("iPhone, template found", { _ in }),
        ("iPhone, template gone meanwhile", { _ in }),
        ("iPhone, no template yet", { await $0.choose("iOS", "iOS 26.6.2") }),
        ("iPhone, iOS 18", { await $0.choose("iOS", "iOS 18.6.2") }),
        ("iPhone XS Max", { await $0.choose("Device", "iPhone XS Max") }),
        ("iPad", { await $0.choose("Device", "iPad mini") }),
        ("iPhone SE", { await $0.choose("Device", "iPhone SE") }),
        ("Apple TV HD", { await $0.choose("Device", "Apple TV HD") }),
        ("Apple TV 4K", { await $0.choose("Device", "Apple TV 4K") }),
        ("Apple TV Pro", { await $0.choose("Device", "Apple TV Pro") }),
        ("HomePod", { await $0.choose("Device", "HomePod mini") }),
        ("Home Display", { await $0.choose("Device", "Home Display") }),
        ("Home Display Wall", { await $0.choose("Device", "Home Display Wall") }),
        ("Apple Watch", { await $0.choose("Device", "Apple Watch") }),
        ("Vision Pro", { await $0.choose("Device", "Apple Vision Pro") }),
        ("back from Apple TV", { form in
            await form.choose("Device", "Apple TV")
            await form.choose("Device", "iPhone 16")
        }),

        // Hardware
        ("CPU", onPage(.hardware) { await $0.step("CPU", to: 2) }),
        ("memory", onPage(.hardware) { await $0.step("Memory", to: 12288) }),
        ("disk", onPage(.hardware) { await $0.step("Disk", to: 128) }),
        ("tunnel, template found", onPage(.hardware) { await $0.choose("Mode", "Tunnel") }),
        ("no network, no template", { form in
            await form.open(.hardware)
            await form.choose("Mode", "None")
            await form.open(.template)
            await form.turn("Use Template", false)
        }),

        // Template and slimming
        ("without a template", onPage(.template) { await $0.turn("Use Template", false) }),
        ("build a template", { form in
            await form.choose("iOS", "iOS 26.6.2")
            await form.open(.template)
            await form.turn("Use Template", true)
        }),
        ("not slim, no template", { form in
            await form.open(.template)
            await form.turn("Use Template", false)
            await form.open(.slimming)
            await form.turn("Slim System", false)
        }),
        ("not slim", onPage(.slimming) { await $0.turn("Slim System", false) }),
        ("trim conservative", onPage(.slimming) { await $0.choose("Trim", VPhoneLaunchpadSlimming.TrimTier.conservative.title) }),
        ("trim nothing", onPage(.slimming) { await $0.choose("Trim", VPhoneLaunchpadSlimming.TrimTier.none.title) }),
        ("languages", onPage(.slimming) { form in
            await form.choose("Trim", VPhoneLaunchpadSlimming.TrimTier.standard.title)
            await form.type("Kept Languages", "en, ja")
        }),
        ("all services", onPage(.slimming) { await $0.turn("Turn off unneeded services", false) }),
        ("without the system apps", onPage(.slimming) { await $0.turn("Remove system apps", true) }),
        // Set, then dimmed: none of it may be asked for.
        ("languages without a trim", onPage(.slimming) { form in
            await form.choose("Trim", VPhoneLaunchpadSlimming.TrimTier.standard.title)
            await form.type("Kept Languages", "en, ja")
            await form.choose("Trim", VPhoneLaunchpadSlimming.TrimTier.conservative.title)
        }),
        ("choices of a system not slimmed", onPage(.slimming) { form in
            await form.choose("Trim", VPhoneLaunchpadSlimming.TrimTier.conservative.title)
            await form.turn("Turn off unneeded services", false)
            await form.turn("Remove system apps", true)
            await form.turn("Slim System", false)
        }),
        ("without some system apps", onPage(.slimming) { form in
            await form.turn("Remove system apps", true)
            await form.keepApps(["News", "Home"])
        }),

        // Firmware
        ("older Core Bundle", { form in
            await form.open(.firmware)
            await form.choose("Core Bundle", form.form.model.bundles.selectableVersions.last!)
            await form.settle(200)
            await form.useCatalog()
        }),
        ("own cloudOS", onPage(.firmware) { await $0.choose("cloudOS", "cloudOS 27.0") }),
        ("own cloudOS and back", onPage(.firmware) { form in
            await form.choose("cloudOS", "cloudOS 27.0")
            await form.choose("cloudOS", "cloudOS 26.4")
        }),
        ("own cloudOS, iPad", { form in
            await form.choose("Device", "iPad mini")
            await form.open(.firmware)
            await form.choose("cloudOS", "cloudOS 27.0")
        }),
        ("own cloudOS, Apple Watch", { form in
            await form.choose("Device", "Apple Watch")
            await form.open(.firmware)
            await form.choose("cloudOS", "cloudOS 27.0")
        }),
        ("own cloudOS forgotten with the release", { form in
            await form.open(.firmware)
            await form.choose("cloudOS", "cloudOS 27.0")
            await form.choose("iOS", "iOS 26.6.2")
        }),
        ("specified firmware", onPage(.firmware) { form in
            await form.turn("Use Specified Firmware", true)
            await form.type("Guest IPSW", "https://example.invalid/iPhone17,3_26.6_23G80_Restore.ipsw")
            await form.type("cloudOS IPSW", " https://example.invalid/own-cloudos ")
            await form.settle(300)
        }),
        ("specified firmware of an iPad", onPage(.firmware) { form in
            await form.turn("Use Specified Firmware", true)
            await form.type("cloudOS IPSW", "/var/empty/cloudos.ipsw")
            await form.type("Guest IPSW", "/var/empty/iPad16,1_27.0_24A435_Restore.ipsw")
            await form.settle(300)
        }),
        ("specified firmware of an Apple TV", onPage(.firmware) { form in
            await form.turn("Use Specified Firmware", true)
            await form.type("Guest IPSW", "https://example.invalid/AppleTV14,1_27.0_24J350_Restore.ipsw")
            await form.type("cloudOS IPSW", "https://example.invalid/own-cloudos")
            await form.settle(300)
        }),
        ("specified firmware and back", onPage(.firmware) { form in
            await form.turn("Use Specified Firmware", true)
            await form.type("Guest IPSW", "https://example.invalid/iPhone17,3_26.6_23G80_Restore.ipsw")
            await form.turn("Use Specified Firmware", false)
        }),

        // Patches
        ("Experimental", onPage(.patches) { await $0.preset("Experimental") }),
        ("Minimal", onPage(.patches) { await $0.preset("Minimal") }),
        ("Minimal, recommended cloudOS", { form in
            await form.open(.patches)
            await form.preset("Minimal")
            await form.open(.firmware)
            await form.choose("cloudOS", "cloudOS 26.4")
        }),
        ("Minimal, iOS 26", { form in
            await form.choose("iOS", "iOS 26.6.2")
            await form.open(.patches)
            await form.preset("Minimal")
        }),
        ("Minimal with userspace debugging", onPage(.patches) { form in
            await form.preset("Minimal")
            await form.turn("Userspace debugging", true)
        }),
        ("Minimal in the trusted environment", onPage(.patches) { form in
            await form.preset("Minimal")
            await form.turn("Trusted darwinOS environment", true)
        }),
        ("Minimal and back", onPage(.patches) { form in
            await form.preset("Minimal")
            await form.preset("Standard")
        }),
        ("a preset file", { form in
            // The panel that chooses it is the system's.
            form.form.choosePatches(VPhoneLaunchpadPatchSelection(presetFile: "/var/empty/own.json"))
            await form.settle(300)
        }),
        ("boot-chain patch off", { await $0.editPatches([bootChainPatch]) }),
        ("guest patch off, template found", { await $0.editPatches([guestPatch]) }),
        ("guest patch off, build a template", { await $0.editPatches([guestPatch]) }),
        ("both patches off, no template", { form in
            await form.open(.template)
            await form.turn("Use Template", false)
            await form.editPatches([bootChainPatch, guestPatch])
        }),
        ("bootstrap", onPage(.patches) { await $0.turn("Install the bootstrap", true) }),
        ("bootstrap with packages", onPage(.patches) { form in
            await form.turn("Install the bootstrap", true)
            await form.turn("Install the OwnGoal bootstrap package", true)
        }),
        ("bootstrap and off again", onPage(.patches) { form in
            await form.turn("Install the bootstrap", true)
            await form.turn("Install the OwnGoal bootstrap package", true)
            await form.turn("Install the bootstrap", false)
        }),
        ("bootstrap, Apple TV", { form in
            await form.choose("Device", "Apple TV")
            await form.open(.patches)
            await form.turn("Install the bootstrap", true)
        }),
        ("bootstrap, Vision Pro", { form in
            await form.choose("Device", "Apple Vision Pro")
            await form.open(.patches)
            await form.turn("Install the bootstrap", true)
        }),
        ("bootstrap ruled out by Minimal", onPage(.patches) { form in
            await form.turn("Install the bootstrap", true)
            await form.preset("Minimal")
        }),

        // Storage
        ("keep restore files", { form in
            await form.open(.template)
            await form.turn("Use Template", false)
            await form.open(.storage)
            await form.turn("Keep prepared restore files", true)
        }),
        ("restore files, then a template", { form in
            await form.open(.template)
            await form.turn("Use Template", false)
            await form.open(.storage)
            await form.turn("Keep prepared restore files", true)
            await form.open(.template)
            await form.turn("Use Template", true)
        }),
    ]

    /// What Create stays off for.
    static let refused: [(String, SetUp)] = [
        ("no name", { await $0.type("Name", "") }),
        ("a name with a space", { await $0.type("Name", "a b") }),
        ("catalog loading", { form in
            form.form.catalog = nil
            await form.settle()
        }),
        ("catalog failed", { form in
            form.form.catalog = nil
            form.form.catalogError = "No answer"
            await form.settle()
        }),
        ("no cloudOS IPSW", onPage(.firmware) { form in
            await form.turn("Use Specified Firmware", true)
            await form.type("Guest IPSW", "https://example.invalid/iPhone17,3_26.6_23G80_Restore.ipsw")
            await form.settle(300)
        }),
        ("no guest IPSW", onPage(.firmware) { form in
            await form.turn("Use Specified Firmware", true)
            await form.type("cloudOS IPSW", "https://example.invalid/own-cloudos")
            await form.settle(300)
        }),
        ("a guest IPSW not looked at yet", onPage(.firmware) { form in
            await form.turn("Use Specified Firmware", true)
            await form.type("cloudOS IPSW", "https://example.invalid/own-cloudos")
            await form.type("Guest IPSW", "https://example.invalid/iPhone17,3_26.6_23G80_Restore.ipsw")
            await form.settle(300)
            form.form.inspectedCustomSource = nil
            await form.settle()
        }),
        ("no such language", onPage(.slimming) { form in
            await form.choose("Trim", VPhoneLaunchpadSlimming.TrimTier.standard.title)
            await form.type("Kept Languages", "en, *")
        }),
        ("a location that is gone", { form in
            form.form.location = "/Volumes/Gone/machines"
            await form.settle()
        }),
        ("no Core Bundle", { form in
            form.form.model.bundles.applyPreview(installing: true)
            await form.settle()
        }),
    ]

    // MARK: - Settings of a machine

    private static let nat = #"{"mode":"nat","macAddress":"5a:94:ef:12:30:01"}"#
    private static let manual = #"{"mode":"nat","macAddress":"5a:94:ef:12:30:01","ipv4":{"address":"192.168.70.2","prefixLength":24,"router":"192.168.70.1","dns":["1.1.1.1"]}}"#
    private static let forwarding = #"{"mode":"nat","macAddress":"5a:94:ef:12:30:01","portForwards":[{"protocol":"tcp","hostPort":8022,"guestPort":22}]}"#

    static let settings: [(String, [String], (FormControls) async -> Void)] = [
        ("settings: hardware", [nat], { form in
            await form.step("CPU", to: 2)
            await form.step("Memory", to: 4096)
        }),
        ("settings: guest", [nat], { form in
            await form.turn("Unlock at startup", true)
            await form.turn("Sync this Mac's location", true)
        }),
        ("settings: tunnel", [nat], { form in
            await form.show(page: "Network")
            await form.choose("Mode", "Tunnel")
        }),
        ("settings: no network", [nat], { form in
            await form.show(page: "Network")
            await form.choose("Mode", "None")
        }),
        ("settings: address", [nat], { form in
            await form.show(page: "Network")
            await form.choose("Configure IPv4", "Manually")
            await form.type("Address", "192.168.80.2/24")
        }),
        ("settings: address, gateway and DNS", [manual], { form in
            await form.show(page: "Network")
            await form.type("Address", "192.168.80.2/24")
            await form.type("Gateway", "192.168.80.1")
            await form.type("DNS Servers", "1.1.1.1, 8.8.8.8")
        }),
        ("settings: back to DHCP", [manual], { form in
            await form.show(page: "Network")
            await form.choose("Configure IPv4", "Using DHCP")
        }),
        ("settings: MAC address", [nat], { form in
            await form.show(page: "Network")
            await form.type("MAC Address", "5a:94:ef:12:30:99")
        }),
        ("settings: names", [nat], { form in
            await form.show(page: "Network")
            await form.turn("Resolve this Mac's name in the guest", false)
            await form.turn("Reachable as Machine-0.local", true)
        }),
        ("settings: isolate from other machines", [nat], { form in
            await form.show(page: "Network")
            await form.turn("Reach other machines", false)
        }),
        ("settings: port forwards", [forwarding], { form in
            await form.show(page: "Port Forwarding")
            await form.type("Mac Port", "8080")
            await form.type("Guest Port", "80")
            await form.press("Add")
            await form.choose("Protocol", "UDP")
            await form.turn("Reachable from other devices", true)
            await form.type("Mac Port", "5353")
            await form.type("Guest Port", "53")
            await form.press("Add")
        }),
        ("settings: port forward removed", [forwarding], { form in
            await form.show(page: "Port Forwarding")
            await form.press("Remove")
        }),
        ("settings: no network drops the port forwards", [forwarding], { form in
            await form.show(page: "Network")
            await form.choose("Mode", "None")
        }),
        ("settings: two machines", [nat, manual], { form in
            await form.step("CPU", to: 2)
            await form.choose("Mode", "Tunnel")
            await form.turn("Unlock at startup", true)
        }),
    ]
}
