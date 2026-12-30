// FirmwarePatchSetCatalogTests.swift — The bundled catalogue, checked against itself.
//
// The manifests are hand-written and the patch identifiers in them have to match
// the record identifiers the patchers emit. Nothing in the type system enforces
// that, so these tests do: every shipped preset resolves, every declaration is
// reachable, and the standard preset still says what the golden corpus was recorded
// against.
//
// The one thing they cannot check without firmware is that each declaration
// actually covers a record. That is what the `[!] declared by no patch set` warning
// is for: it fires during a real `fw patch`, and the golden runs are checked for it.

import FirmwarePatcher
import Foundation
import Testing
import VPhoneCoreKit
import VPhonePatchKit

@Suite("Bundled patch set catalogue")
struct FirmwarePatchSetCatalogTests {
    /// The two swap sizes decide, not a release: every guest that `cfw install`
    /// writes looks at them, and every restore image does.
    @Test func `The swap size is looked at on every guest and release`() throws {
        let swapEnd = FirmwareGuestDisplayPatchSet.swapEnd
        let homeView = FirmwareGuestDisplayPatchSet.homeViewSwapEnd
        let frameSize = FirmwareRestoreImagePatchSet.frameSize
        let expected: [(preset: VPhonePatchPreset, enabled: String)] = [
            (FirmwarePatchSetCatalog.standardPreset, swapEnd), (FirmwarePatchSetCatalog.experimentalPreset, swapEnd),
            (FirmwarePatchSetCatalog.tvOSPreset, swapEnd), (FirmwarePatchSetCatalog.tvOS4KPreset, swapEnd),
            (FirmwarePatchSetCatalog.homePodMiniPreset, swapEnd), (FirmwarePatchSetCatalog.visionOSPreset, swapEnd),
            (FirmwarePatchSetCatalog.homeViewPreset, homeView),
            (FirmwarePatchSetCatalog.minimalPreset, frameSize), (FirmwarePatchSetCatalog.watchOSPreset, frameSize),
        ]
        #expect(Set(expected.map(\.preset.identifier)) == Set(FirmwarePatchSetCatalog.builtInPresets.map(\.identifier)))
        for (preset, enabled) in expected {
            for (ios, cloudOS) in [("18.1", "18.1"), ("26.0", "26.1"), ("26.6.2", "26.4"), ("27.2", "27.2"), ("27.3.1", "26.4"), ("27.3.1", "27.2"), ("28.0", "28.0")] {
                let plan = try VPhonePatchPlan.resolve(
                    preset: preset, patchSets: FirmwarePatchSetCatalog.bundled,
                    iOSBase: VPhoneVersion(ios), cloudOS: VPhoneVersion(cloudOS),
                )
                #expect(plan.enabled.intersection([swapEnd, homeView, frameSize]) == [enabled], "\(preset.identifier) \(ios) on \(cloudOS)")
            }
        }
    }

    @Test func `iOS 27 point 3 patches WirelessPerception only on cloudOS 26`() throws {
        let cases: [(ios: String, cloudOS: String, wirelessPerception: Bool)] = [
            ("27.3", "26.4", true),
            ("27.3", "27.2", false),
            ("27.3.1", "27.2", false),
            ("27.4", "27.2", false),
            ("27.2", "27.2", false),
            ("27.2", "26.4", false),
            ("27.0.1", "26.4", false),
            ("26.5", "26.4", false),
            ("26.0", "26.1", false),
            ("18.6", "18.6", false),
        ]
        for c in cases {
            let plan = try VPhonePatchPlan.resolve(
                preset: FirmwarePatchSetCatalog.standardPreset,
                patchSets: FirmwarePatchSetCatalog.bundled,
                iOSBase: VPhoneVersion(c.ios), cloudOS: VPhoneVersion(c.cloudOS),
            )
            #expect(
                plan.isEnabled(FirmwareGuestSystemPatchSet.backboardWirelessPerception) == c.wirelessPerception,
                "wirelessperception for iOS \(c.ios) on cloudOS \(c.cloudOS)",
            )
        }
        for preset in [
            FirmwarePatchSetCatalog.tvOSPreset,
            FirmwarePatchSetCatalog.tvOS4KPreset,
            FirmwarePatchSetCatalog.homeViewPreset,
            FirmwarePatchSetCatalog.homePodMiniPreset,
            FirmwarePatchSetCatalog.visionOSPreset,
        ] {
            let plan = try VPhonePatchPlan.resolve(
                preset: preset,
                patchSets: FirmwarePatchSetCatalog.bundled,
                iOSBase: VPhoneVersion("27.3"), cloudOS: VPhoneVersion("26.4"),
            )
            #expect(!plan.isEnabled(FirmwareGuestSystemPatchSet.backboardWirelessPerception), "\(preset.identifier)")
        }
    }

    @Test func `Legacy startup compatibility is opt in and scoped to iOS 16`() throws {
        for id in [FirmwareGuestSystemPatchSet.ios16KeybaglessUI, FirmwareGuestSystemPatchSet.ios16Touchscreen, FirmwareGuestSystemPatchSet.ios16EphemeralStorage, FirmwareGuestSystemPatchSet.ios16Framebuffer, FirmwareGuestSystemPatchSet.ios16Surface, FirmwareGuestSystemPatchSet.ios16MachPorts, FirmwareGuestSystemPatchSet.ios16PortsLookup, FirmwareGuestSystemPatchSet.ios16Desktop, FirmwareGuestSystemPatchSet.ios16Keybag, FirmwareGuestSystemPatchSet.ios16Migration] {
            for version in ["16.6.1", "17.7", "18.6.2", "26.1", "27.1"] {
                for selected in [false, true] {
                    var preset = FirmwarePatchSetCatalog.standardPreset
                    if selected { preset.selection = preset.selection.allowing([id]) }
                    let plan = try VPhonePatchPlan.resolve(
                        preset: preset, patchSets: FirmwarePatchSetCatalog.bundled,
                        iOSBase: VPhoneVersion(version), cloudOS: VPhoneVersion("26.1")
                    )
                    #expect(plan.isEnabled(id) == (selected && version == "16.6.1"))
                }
            }
        }
    }

    @Test func `iOS 17 desktop workaround is opt in and unavailable on other bases`() throws {
        let id = FirmwareGuestSystemPatchSet.ios17Desktop
        for version in ["16.6.1", "17.7", "18.6.2", "26.1", "27.1"] {
            for enabled in [false, true] {
                var preset = FirmwarePatchSetCatalog.standardPreset
                if enabled { preset.selection = preset.selection.allowing([id]) }
                let plan = try VPhonePatchPlan.resolve(
                    preset: preset, patchSets: FirmwarePatchSetCatalog.bundled,
                    iOSBase: VPhoneVersion(version), cloudOS: VPhoneVersion("26.1")
                )
                #expect(plan.isEnabled(id) == (enabled && version == "17.7"))
            }
        }
    }

    @Test func `Local iOS 16 experiment selects older userland boot compatibility without the iOS 17 hook`() throws {
        let plan = try VPhonePatchPlan.resolve(
            preset: FirmwarePatchSetCatalog.standardPreset,
            patchSets: FirmwarePatchSetCatalog.bundled,
            iOSBase: VPhoneVersion("16.6.1"), cloudOS: VPhoneVersion("26.1")
        )
        #expect(plan.isEnabled("dyld-boot-iomfb_swapend"))
        #expect(plan.isEnabled("kernel-boot-thread_guard_violation"))
        #expect(plan.isEnabled(FirmwarePatchSetCatalog.paravirtUserClientsPatch))
        #expect(!plan.isEnabled(FirmwareGuestSystemPatchSet.ios17Desktop))
    }

    @Test func `Experimental iOS 17 selects the older userland boot compatibility patches`() throws {
        let plan = try VPhonePatchPlan.resolve(
            preset: FirmwarePatchSetCatalog.standardPreset,
            patchSets: FirmwarePatchSetCatalog.bundled,
            iOSBase: VPhoneVersion("17.7"), cloudOS: VPhoneVersion("26.1"),
        )
        #expect(plan.isEnabled("dyld-boot-iomfb_swapend"))
        #expect(plan.isEnabled("kernel-boot-thread_guard_violation"))
        #expect(plan.isEnabled(FirmwarePatchSetCatalog.paravirtUserClientsPatch))
        #expect(!plan.isEnabled("dyld-boot-iomfb_force_kern"))
    }

    /// These two were lowered on 27.1 only, so 27.2 and later kept X1 code that
    /// the image itself shows. The image decides now, as for the other plug-ins.
    @Test(arguments: [FirmwareGuestSystemPatchSet.arm64eX1CIBarcode,
                      FirmwareGuestSystemPatchSet.arm64eX1HomePopAccessibility])
    func `Standalone X1 lowering asks the image, not the release, and can be disabled`(identifier: String) throws {
        #expect(FirmwareGuestSystemPatchSet.arm64eX1OptionalImages.contains { $0.identifier == identifier })
        for base in ["26.4", "27.0.1", "27.1", "27.1.1", "27.2", "27.3.1", "28.0"] {
            for blocked in [false, true] {
                var preset = FirmwarePatchSetCatalog.standardPreset
                if blocked {
                    preset.selection = preset.selection.blocking([identifier])
                }
                let plan = try VPhonePatchPlan.resolve(
                    preset: preset,
                    patchSets: FirmwarePatchSetCatalog.bundled,
                    iOSBase: VPhoneVersion(base),
                    cloudOS: VPhoneVersion("26.4"),
                )
                #expect(plan.isEnabled(identifier) == !blocked)
            }
        }
    }

    @Test(arguments: [FirmwareGuestSystemPatchSet.gyroscope, FirmwareGuestSystemPatchSet.accelerometer, FirmwareGuestSystemPatchSet.attitude, FirmwareGuestSystemPatchSet.memoryWarning])
    func `Motion sensors and memory warnings follow selection and their deployment target`(identifier: String) throws {
        for base in ["18.6.2", "26.4", "27.0.1"] {
            let plan = try VPhonePatchPlan.resolve(
                preset: FirmwarePatchSetCatalog.standardPreset,
                patchSets: FirmwarePatchSetCatalog.bundled,
                iOSBase: VPhoneVersion(base), cloudOS: VPhoneVersion("26.4"),
            )
            #expect(plan.isEnabled(identifier))
            var blocked = FirmwarePatchSetCatalog.standardPreset
            blocked.selection = blocked.selection.blocking([identifier])
            let disabled = try VPhonePatchPlan.resolve(
                preset: blocked, patchSets: FirmwarePatchSetCatalog.bundled,
                iOSBase: VPhoneVersion(base), cloudOS: VPhoneVersion("26.4"),
            )
            #expect(!disabled.isEnabled(identifier))
        }
        let unsupportedBases: [VPhoneVersion?] = [nil, VPhoneVersion("17.0")]
        for base in unsupportedBases {
            let plan = try VPhonePatchPlan.resolve(
                preset: FirmwarePatchSetCatalog.standardPreset,
                patchSets: FirmwarePatchSetCatalog.bundled,
                iOSBase: base, cloudOS: VPhoneVersion("26.4"),
            )
            #expect(!plan.isEnabled(identifier))
        }
    }

    @Test func `CoreDevice persona lookup is selected only for iOS 27`() throws {
        for base in ["26.4", "27.0.1", "28.0"] {
            let plan = try VPhonePatchPlan.resolve(
                preset: FirmwarePatchSetCatalog.standardPreset,
                patchSets: FirmwarePatchSetCatalog.bundled,
                iOSBase: VPhoneVersion(base), cloudOS: VPhoneVersion("26.4"),
            )
            #expect(plan.isEnabled(FirmwareGuestSystemPatchSet.installCoordinationPersona) == base.hasPrefix("27."))
        }
    }

    @Test func `AppleFSCompression LZ4 fallback is enabled on iOS 27+ userlands over 26 and 18 kernels only`() throws {
        let patch = FirmwareGuestSystemPatchSet.afscLZ4Fallback
        for (base, cloud, expected) in [
            ("26.6.2", "26.4", false),
            ("27.0.1", "26.4", true),
            ("27.1", "26.4", true),
            ("27.2", "26.4", true),
            ("27.0.1", "18.6", true),
            ("27.2", "27.2", false),
            ("28.0", "26.4", true),
            ("28.0", "27.2", false),
        ] {
            let plan = try VPhonePatchPlan.resolve(
                preset: FirmwarePatchSetCatalog.standardPreset,
                patchSets: FirmwarePatchSetCatalog.bundled,
                iOSBase: VPhoneVersion(base),
                cloudOS: VPhoneVersion(cloud),
            )
            #expect(plan.isEnabled(patch) == expected, "\(base)/\(cloud)")
            let updated = FirmwareGuestPatchResolution.effectiveEnabled(
                planEnabled: [],
                selectionEnabled: plan.enabled,
            )
            #expect(updated.contains(patch) == expected, "\(base)/\(cloud)")
        }

        let blocked = try VPhonePatchPlan.resolve(
            preset: FirmwarePatchSetCatalog.standardPreset,
            patchSets: FirmwarePatchSetCatalog.bundled,
            iOSBase: VPhoneVersion("27.0.1"),
            cloudOS: VPhoneVersion("26.4"),
            blocked: [patch],
        )
        #expect(!blocked.isEnabled(patch))
        #expect(FirmwareGuestPatchResolution.guestPatchesOff(selectionEnabled: blocked.enabled).contains(patch))

        for preset in [
            FirmwarePatchSetCatalog.tvOSPreset,
            FirmwarePatchSetCatalog.tvOS4KPreset,
            FirmwarePatchSetCatalog.homePodMiniPreset,
            FirmwarePatchSetCatalog.homeViewPreset,
            FirmwarePatchSetCatalog.visionOSPreset,
            FirmwarePatchSetCatalog.minimalPreset,
            FirmwarePatchSetCatalog.watchOSPreset,
        ] {
            let plan = try VPhonePatchPlan.resolve(
                preset: preset,
                patchSets: FirmwarePatchSetCatalog.bundled,
                iOSBase: VPhoneVersion("27.0.1"),
                cloudOS: VPhoneVersion("26.4"),
            )
            #expect(!plan.isEnabled(patch), "\(preset.identifier)")
        }
    }

    @Test
    func `Every bundled set has a unique identifier and no duplicate patches`() {
        let setIdentifiers = FirmwarePatchSetCatalog.bundled.map(\.identifier)
        #expect(Set(setIdentifiers).count == setIdentifiers.count)

        let patchIdentifiers = FirmwarePatchSetCatalog.allDeclarations.map(\.identifier)
        #expect(Set(patchIdentifiers).count == patchIdentifiers.count)
    }

    @Test
    func `No patch identifier is a record-site prefix of another`() {
        // Two declarations where one is a site of the other would make record
        // attribution depend on the order they happen to be checked in. The
        // resolver picks the longest, but a catalogue that needs that rule to
        // disambiguate its own patches is a catalogue with a naming mistake. Only
        // a dot starts a site: an underscore continues a snake_case name.
        let identifiers = FirmwarePatchSetCatalog.allDeclarations.map(\.identifier)
        for outer in identifiers {
            for inner in identifiers where inner != outer {
                #expect(!inner.hasPrefix(outer + "."), "\(inner) reads as a site of \(outer)")
            }
        }
    }

    @Test
    func `Every patch identifier names its component, effect and patch`() throws {
        // `{component}-{effect}-{name}`. The effect is derived, not chosen:
        // `boot` for a boot-essential patch, `exp` for one standard leaves off,
        // `cfw` for the rest. A patch that changes either property has to be
        // renamed with it, so the identifier never lies about what it is.
        let shape = try Regex("^[a-z0-9_]+(-[a-z0-9_]+)*-(boot|cfw|exp)-[a-z0-9_]+$")
        let standard = FirmwarePatchSetCatalog.standardPreset
        let standardSets = Set(standard.patchSets.map(\.identifier))
        var seen: Set<String> = []
        for set in FirmwarePatchSetCatalog.bundled {
            // The same rule `fw patches --json` reports as `inPreset`.
            let setInStandard = standardSets.contains(set.identifier)
            for patch in set.patches {
                let identifier = patch.identifier
                #expect(seen.insert(identifier).inserted, "\(identifier) is declared twice")
                #expect(identifier.wholeMatch(of: shape) != nil, "\(identifier) does not match the naming scheme")

                let segments = identifier.split(separator: "-", omittingEmptySubsequences: false)
                guard segments.count >= 3 else { continue }
                let effect = segments[segments.count - 2]
                let inStandard = setInStandard && standard.selection.includes(identifier)
                let expected = patch.bootEssential ? "boot" : (inStandard ? "cfw" : "exp")
                #expect(effect == expected, "\(identifier) should use effect \(expected)")
            }
        }
    }

    @Test
    func `Every patch has a title, and a summary if it is boot-essential`() {
        for patch in FirmwarePatchSetCatalog.allDeclarations {
            #expect(!patch.title.isEmpty, "\(patch.identifier) has no title")
            // The editor shows these beside a checkbox someone may untick. A
            // boot-essential patch without an explanation is a trap.
            if patch.bootEssential {
                #expect(!patch.summary.isEmpty, "\(patch.identifier) is boot-essential with no summary")
            }
        }
    }

    @Test
    func `Every shipped preset resolves on each supported base`() throws {
        for preset in FirmwarePatchSetCatalog.builtInPresets {
            for base in ["18.6.2", "26.0", "26.4", "27.0"] {
                for cloud in ["26.1", "26.4"] {
                    let plan = try VPhonePatchPlan.resolve(
                        preset: preset,
                        patchSets: FirmwarePatchSetCatalog.bundled,
                        iOSBase: VPhoneVersion(base),
                        cloudOS: VPhoneVersion(cloud),
                    )
                    #expect(!plan.enabled.isEmpty)
                    // Nothing a shipped iOS preset does should drop a boot-essential
                    // patch: these are the combinations we claim boot. The tvOS
                    // presets drop exactly the iOS ones an Apple TV has no port of.
                    let tvPresets = [VPhonePatchPreset.homeViewIdentifier, VPhonePatchPreset.tvOSIdentifier, VPhonePatchPreset.tvOS4KIdentifier, VPhonePatchPreset.homePodMiniIdentifier]
                    // `minimal` and `watchos` drop every boot chain patch but
                    // iBEC's and LLB's, and every kernel patch of the two sets
                    // they name only so a machine can turn some on: their system
                    // is customised before the restore instead, onto a stock
                    // kernel.
                    let restoreImagePresets = [VPhonePatchPreset.minimalIdentifier, VPhonePatchPreset.watchOSIdentifier]
                    let droppable = Set(
                        [FirmwareBootChainPatchSet.manifest, FirmwareKernelBasePatchSet.manifest, FirmwareKernelCustomFirmwarePatchSet.manifest]
                            .flatMap { $0.patches.map(\.identifier) },
                    )
                    let expected = if preset.identifier == VPhonePatchPreset.homeViewIdentifier {
                        // HomeView converts its swap under an identifier of its own.
                        plan.isEnabled(FirmwareGuestDisplayPatchSet.homeViewSwapEnd)
                            && Set(plan.droppedBootEssentials).isSubset(of:
                                FirmwarePatchSetCatalog.tvOSBlockedPatches.union([FirmwareGuestDisplayPatchSet.swapEnd]))
                    } else if tvPresets.contains(preset.identifier) {
                        Set(plan.droppedBootEssentials).isSubset(of: FirmwarePatchSetCatalog.tvOSBlockedPatches)
                    } else if restoreImagePresets.contains(preset.identifier) {
                        Set(plan.droppedBootEssentials).isSubset(of: droppable)
                            && Set(plan.droppedBootEssentials).isDisjoint(with: FirmwarePatchSetCatalog.minimalBootChainPatches)
                    } else if preset.identifier == VPhonePatchPreset.visionOSIdentifier {
                        Set(plan.droppedBootEssentials).isSubset(of:
                            Set(FirmwarePatchSetCatalog.allDeclarations.filter { !$0.target.isBootChain }.map(\.identifier))
                                .subtracting(FirmwarePatchSetCatalog.visionOSGuestPatches)
                                .union(Set(FirmwareDeviceTreePatchSet.manifest.patches.map(\.identifier))
                                    .subtracting(FirmwarePatchSetCatalog.visionOSDeviceTreePatches)))
                    } else {
                        plan.droppedBootEssentials.isEmpty
                    }
                    #expect(
                        expected,
                        "\(preset.identifier) on \(base)/\(cloud) drops \(plan.droppedBootEssentials)",
                    )
                }
            }
        }
    }

    @Test
    func `A preset resolves even when no version could be read`() throws {
        // `fw patch` can run against a tree whose manifests it could not parse.
        // Resolution must still succeed; the version-gated patches simply skip.
        let plan = try VPhonePatchPlan.resolve(
            preset: FirmwarePatchSetCatalog.standardPreset,
            patchSets: FirmwarePatchSetCatalog.bundled,
            iOSBase: nil,
            cloudOS: nil,
        )
        #expect(!plan.enabled.isEmpty)
        #expect(!plan.skippedByVersion.isEmpty)
    }

    @Test
    func `Only minimal and its watch form name the restore image, and patch only iBEC, LLB, the device tree and the research board besides`() throws {
        for preset in FirmwarePatchSetCatalog.builtInPresets {
            let namesRestoreImage = preset.patchSets.map(\.identifier).contains(FirmwareRestoreImagePatchSet.identifier)
            let restoreImagePresets = [VPhonePatchPreset.minimalIdentifier, VPhonePatchPreset.watchOSIdentifier]
            #expect(namesRestoreImage == restoreImagePresets.contains(preset.identifier), "\(preset.identifier)")
        }
        let plan = try VPhonePatchPlan.resolve(
            preset: FirmwarePatchSetCatalog.minimalPreset,
            patchSets: FirmwarePatchSetCatalog.bundled,
            iOSBase: VPhoneVersion("26.4"),
            cloudOS: VPhoneVersion("26.4"),
        )
        // The opt-in patches, like the debugserver re-sign, stay off.
        let restoreImage = FirmwareRestoreImagePatchSet.presetPatches
        #expect(!restoreImage.contains(FirmwareRestoreImagePatchSet.debugserver))
        let researchBoard = Set(FirmwareResearchBoardPatchSet.manifest.patches.map(\.identifier))
        // The unsecure-cache gate stays out: the launchd.plist minimal edits is
        // signed and in the trust cache, so the stock launchd_cache_loader takes it.
        #expect(!plan.isEnabled(FirmwareRestoreImagePatchSet.launchdCacheLoader))
        // SPTM's patch is for cloudOS 18 alone, so a 26.4 plan leaves it out.
        let sptm = SPTMSecondaryCPUPatcher.patchIdentifier
        let bootChain = FirmwarePatchSetCatalog.minimalBootChainPatches.subtracting([sptm])
        let allBootChain = Set(FirmwareBootChainPatchSet.manifest.patches.map(\.identifier))
        #expect(FirmwarePatchSetCatalog.minimalBootChainPatches.isSubset(of: allBootChain))
        #expect(plan.skippedByVersion.contains(sptm))
        // minimal and the watch add LLB keeping NVRAM to the shared boot chain.
        let nvram = FirmwarePatchSetCatalog.keptNVRAMPatches
        #expect(nvram.isSubset(of: allBootChain))
        let cloudOS18 = try VPhonePatchPlan.resolve(
            preset: FirmwarePatchSetCatalog.minimalPreset,
            patchSets: FirmwarePatchSetCatalog.bundled,
            iOSBase: VPhoneVersion("18.5"),
            cloudOS: VPhoneVersion("18.5"),
        )
        #expect(cloudOS18.enabled.intersection(allBootChain) == FirmwarePatchSetCatalog.minimalBootChainPatches.union(nvram))
        #expect(plan.enabled == restoreImage.subtracting([FirmwareRestoreImagePatchSet.launchdCacheLoader])
            .union(FirmwarePatchSetCatalog.minimalDeviceTreePatches).union(bootChain).union(nvram).union(researchBoard))
        // A stock LLB does not reach the kernel on an OpenAVB machine: iBEC and
        // LLB stay patched, AVPBooter and iBSS stay stock.
        #expect(plan.enabled.intersection(allBootChain) == bootChain.union(nvram))
        #expect(plan.droppedBootEssentials.allSatisfy { !$0.hasPrefix("ibec-") && !$0.hasPrefix("llb-") })

        let watch = try VPhonePatchPlan.resolve(
            preset: FirmwarePatchSetCatalog.watchOSPreset,
            patchSets: FirmwarePatchSetCatalog.bundled,
            iOSBase: VPhoneVersion("26.4"),
            cloudOS: VPhoneVersion("26.4"),
        )
        #expect(!watch.isEnabled(FirmwareRestoreImagePatchSet.launchdCacheLoader))
        // The cryptex filesystem patcher never applies it to a watch.
        #expect(!watch.isEnabled(FirmwareRestoreImagePatchSet.internalReleaseType))
        #expect(watch.enabled == restoreImage.subtracting([FirmwareRestoreImagePatchSet.launchdCacheLoader,
                                                           FirmwareRestoreImagePatchSet.internalReleaseType])
            .union(FirmwarePatchSetCatalog.watchOSDeviceTreePatches).union(bootChain).union(nvram).union(researchBoard))
        #expect(watch.enabled.intersection(allBootChain) == bootChain.union(nvram))
    }

    @Test(arguments: [
        // iPhone17,3 27.2 on the cloudOS 26.4 beta, 2026-11-24: its cache spans
        // 0x18FC94000, over the stock kernel's 6 GiB shared region.
        ("27.2", "26.4", VPhoneGuestDevice.Family.iPhone, "cloudOS 27.2 (24B115)" as String?),
        // iPad16,1 27.0.1: the cache maps, then launchd aborts. No cloudOS 27.0.
        ("27.0.1", "26.4", .iPad, "standard preset"),
        ("27.2", "27.2", .iPhone, nil),
        ("26.5", "26.4", .iPhone, nil),
        ("27.2", "26.4", .watch, nil),
    ])
    func `minimal refuses an iOS 27 userland on a stock cloudOS 26 kernel`(
        iOSBase: String, cloudOS: String, family: VPhoneGuestDevice.Family, names: String?,
    ) throws {
        let minimal = try VPhonePatchPlan.resolve(
            preset: FirmwarePatchSetCatalog.minimalPreset,
            patchSets: FirmwarePatchSetCatalog.bundled,
            iOSBase: VPhoneVersion(iOSBase),
            cloudOS: VPhoneVersion(cloudOS),
        )
        let refusal = FirmwareRestoreImagePatchSet.cloudOSRefusal(
            plan: minimal, family: family, iOSBase: VPhoneVersion(iOSBase), cloudOS: VPhoneVersion(cloudOS),
        )
        if let names {
            let refusal = try #require(refusal)
            #expect(refusal.contains(names))
        } else {
            #expect(refusal == nil)
        }
    }

    @Test
    func `standard patches the kernel, so it is never refused the cloudOS 26 pairing`() throws {
        let standard = try VPhonePatchPlan.resolve(
            preset: FirmwarePatchSetCatalog.standardPreset,
            patchSets: FirmwarePatchSetCatalog.bundled,
            iOSBase: VPhoneVersion("27.2"),
            cloudOS: VPhoneVersion("26.4"),
        )
        #expect(FirmwareRestoreImagePatchSet.cloudOSRefusal(
            plan: standard, family: .iPhone, iOSBase: VPhoneVersion("27.2"), cloudOS: VPhoneVersion("26.4"),
        ) == nil)
    }

    @Test
    func `minimal gates arm64e.x1 guests on native-X1 silicon and subtype-12 kernel admission`() throws {
        let minimal27 = try VPhonePatchPlan.resolve(
            preset: FirmwarePatchSetCatalog.minimalPreset,
            patchSets: FirmwarePatchSetCatalog.bundled,
            iOSBase: VPhoneVersion("27.2"),
            cloudOS: VPhoneVersion("27.2"),
        )
        #expect(minimal27.isEnabled("kernel-boot-arm64e_x1"))
        #expect(minimal27.isEnabled("devicetree-cfw-ipad_artwork"))
        #expect(FirmwareRestoreImagePatchSet.hostRefusal(
            plan: minimal27, device: .iPhone19_4, hostSupportsNativeX1: true,
        ) == nil)
        let nonX1Refusal = try #require(FirmwareRestoreImagePatchSet.hostRefusal(
            plan: minimal27, device: .iPhone19_4, hostSupportsNativeX1: false,
        ))
        #expect(nonX1Refusal.contains("FEAT_PAuth_LR"))
        #expect(FirmwareRestoreImagePatchSet.hostRefusal(
            plan: minimal27, device: .iPhone17_3, hostSupportsNativeX1: false,
        ) == nil)

        let blockedX1 = try VPhonePatchPlan.resolve(
            preset: FirmwarePatchSetCatalog.minimalPreset,
            patchSets: FirmwarePatchSetCatalog.bundled,
            iOSBase: VPhoneVersion("27.2"),
            cloudOS: VPhoneVersion("27.2"),
            blocked: ["kernel-boot-arm64e_x1"],
        )
        let blockedRefusal = try #require(FirmwareRestoreImagePatchSet.hostRefusal(
            plan: blockedX1, device: .iPhone19_4, hostSupportsNativeX1: true,
        ))
        #expect(blockedRefusal.contains("EBADARCH"))

        let duo26Refusal = try #require(FirmwareRestoreImagePatchSet.cloudOSRefusal(
            plan: minimal27, family: .iPhone, iOSBase: VPhoneVersion("27.2"), cloudOS: VPhoneVersion("26.4"), device: .iPhone19_4,
        ))
        #expect(!duo26Refusal.contains("needs no patch"))
    }

    @Test
    func `The presets naming the restore image set include the audio payload`() throws {
        func enabled(_ preset: VPhonePatchPreset) throws -> Set<String> {
            try VPhonePatchPlan.resolve(
                preset: preset,
                patchSets: FirmwarePatchSetCatalog.bundled,
                iOSBase: VPhoneVersion("26.4"),
                cloudOS: VPhoneVersion("26.4"),
            ).enabled
        }

        let namesRestoreImage: Set<String> = [
            VPhonePatchPreset.minimalIdentifier,
            VPhonePatchPreset.watchOSIdentifier,
        ]
        
        for preset in FirmwarePatchSetCatalog.builtInPresets {
            let resolved = try enabled(preset)
            #expect(
                resolved.contains(FirmwareRestoreImagePatchSet.watchAudio)
                    == namesRestoreImage.contains(preset.identifier),
                "\(preset.identifier)",
            )
        }
    }

    @Test
    func `The watch audio payload stays selected across supported bases`() throws {
        for base in ["26.4", "26.5", "27.0"] {
            let plan = try VPhonePatchPlan.resolve(
                preset: FirmwarePatchSetCatalog.watchOSPreset,
                patchSets: FirmwarePatchSetCatalog.bundled,
                iOSBase: VPhoneVersion(base), cloudOS: VPhoneVersion("26.4"),
            )
            #expect(plan.enabled.contains(FirmwareRestoreImagePatchSet.watchAudio))
        }
    }

    @Test
    func `Userspace debugging resolves on every preset but Apple TV, taking the debugserver its sets deliver`() throws {
        let feature = FirmwarePatchSetCatalog.userspaceDebugging
        let declared = Set(FirmwarePatchSetCatalog.allDeclarations.map(\.identifier))
        #expect(feature.allPatches.isSubset(of: declared))
        let restoreImage = [VPhonePatchPreset.minimalIdentifier, VPhonePatchPreset.watchOSIdentifier]
        // cfw install refuses the debugserver and launchd patches on an Apple TV
        // and on HomeView.
        let appleTV = [VPhonePatchPreset.tvOSIdentifier, VPhonePatchPreset.tvOS4KIdentifier, VPhonePatchPreset.homeViewIdentifier]
        for preset in FirmwarePatchSetCatalog.builtInPresets {
            if appleTV.contains(preset.identifier) {
                #expect(feature.patches(in: preset) == nil, "\(preset.identifier)")
                continue
            }
            let patches = try #require(feature.patches(in: preset), "\(preset.identifier)")
            let debugserver = restoreImage.contains(preset.identifier)
                ? FirmwareRestoreImagePatchSet.debugserver : "system-debugserver-cfw-install"
            #expect(patches.contains(debugserver), "\(preset.identifier)")
            #expect(patches.count == feature.parts.count, "\(preset.identifier)")
            // Allowing them resolves.
            _ = try VPhonePatchPlan.resolve(
                preset: preset,
                patchSets: FirmwarePatchSetCatalog.bundled,
                iOSBase: VPhoneVersion("26.4"),
                cloudOS: VPhoneVersion("26.4"),
                allowed: patches,
            )
        }

        for preset in [FirmwarePatchSetCatalog.minimalPreset, FirmwarePatchSetCatalog.watchOSPreset] {
            let patches = try #require(feature.patches(in: preset))
            for base in ["18.6.2", "26.4"] {
                let plain = try VPhonePatchPlan.resolve(
                    preset: preset,
                    patchSets: FirmwarePatchSetCatalog.bundled,
                    iOSBase: VPhoneVersion(base),
                    cloudOS: VPhoneVersion("26.4"),
                )
                let debugging = try VPhonePatchPlan.resolve(
                    preset: preset,
                    patchSets: FirmwarePatchSetCatalog.bundled,
                    iOSBase: VPhoneVersion(base),
                    cloudOS: VPhoneVersion("26.4"),
                    allowed: patches,
                )
                // The plain preset keeps a stock kernel; the feature adds only its own.
                let kernelSets = [FirmwareKernelBasePatchSet.manifest, FirmwareKernelCustomFirmwarePatchSet.manifest]
                    .flatMap { $0.patches.map(\.identifier) }
                #expect(plain.enabled.isDisjoint(with: kernelSets), "\(preset.identifier) \(base)")
                #expect(debugging.enabled.subtracting(plain.enabled).isSubset(of: patches), "\(preset.identifier) \(base)")
                #expect(debugging.enabled.union(debugging.skippedByVersion).isSuperset(of: patches), "\(preset.identifier) \(base)")
            }
        }
    }

    @Test
    func `Standard turns userspace debugging on whole, so no box is offered there`() throws {
        let preset = FirmwarePatchSetCatalog.standardPreset
        let named = Set(preset.patchSets.map(\.identifier))
        let standard = Set(FirmwarePatchSetCatalog.bundled.filter { named.contains($0.identifier) }
            .flatMap(\.patches).map(\.identifier).filter { preset.selection.includes($0) })
        let patches = try #require(FirmwarePatchSetCatalog.userspaceDebugging.patches(in: preset))
        #expect(patches.isSubset(of: standard), "\(patches.subtracting(standard).sorted())")
    }

    @Test
    func `Standard leaves every manual-only patch off, on every base`() throws {
        for base in ["18.6.2", "26.4", "27.0"] {
            let plan = try VPhonePatchPlan.resolve(
                preset: FirmwarePatchSetCatalog.standardPreset,
                patchSets: FirmwarePatchSetCatalog.bundled,
                iOSBase: VPhoneVersion(base),
                cloudOS: VPhoneVersion("26.4"),
            )
            for identifier in FirmwarePatchSetCatalog.manualOnlyPatches {
                #expect(!plan.isEnabled(identifier), "standard enabled \(identifier) on \(base)")
            }
        }
    }

    @Test
    func `Extended adds the applicable manual patches except device-specific repairs`() throws {
        for base in ["18.6.2", "26.4", "27.0", "27.1", "27.2", "27.3"] {
            let version = VPhoneVersion(base)
            let cloud = VPhoneVersion("26.4")
            let standard = try VPhonePatchPlan.resolve(
                preset: FirmwarePatchSetCatalog.standardPreset,
                patchSets: FirmwarePatchSetCatalog.bundled,
                iOSBase: version,
                cloudOS: cloud,
            )
            let experimental = try VPhonePatchPlan.resolve(
                preset: FirmwarePatchSetCatalog.experimentalPreset,
                patchSets: FirmwarePatchSetCatalog.bundled,
                iOSBase: version,
                cloudOS: cloud,
            )
            let applicableManual = Set(FirmwarePatchSetCatalog.allDeclarations.filter {
                FirmwarePatchSetCatalog.manualOnlyPatches.contains($0.identifier)
                    && $0.identifier != FirmwareGuestSystemPatchSet.homeViewProfileLookup
                    && $0.identifier != FirmwareGuestSystemPatchSet.homeViewDisplayLookups
                    && $0.identifier != FirmwareGuestDisplayPatchSet.homeViewSwapEnd
                    && $0.identifier != FirmwareGuestSystemPatchSet.homeViewCampoDisplay
                    && $0.identifier != FirmwareGuestSystemPatchSet.homeViewNetwork
                    && $0.identifier != FirmwareGuestSystemPatchSet.homeViewWidgetFallback
                    && $0.identifier != FirmwareGuestSystemPatchSet.homeViewHomeGesture
                    && $0.identifier != FirmwareGuestSystemPatchSet.homeViewSetupBypass
                    && $0.identifier != FirmwareGuestSystemPatchSet.homeViewEnvironmentService
                    && $0.identifier != FirmwareGuestSystemPatchSet.visionOSNonfatalServices
                    && $0.identifier != FirmwareGuestSystemPatchSet.visionOSVirtualProduct
                    && $0.identifier != FirmwareGuestSystemPatchSet.visionOSLegacyUXM
                    && $0.identifier != FirmwareGuestSystemPatchSet.visionOSSkipBuddy
                    && $0.identifier != FirmwareGuestSystemPatchSet.visionOSEnvironments
                    && $0.identifier != FirmwareGuestSystemPatchSet.visionOSFramePacing
                    && $0.identifier != FirmwareGuestSystemPatchSet.visionOSMigrationProgress
                    && $0.identifier != FirmwareGuestSystemPatchSet.bluetoothHCITransport
                    && $0.identifier != FirmwareGuestSystemPatchSet.visionOSUXMIPC
                    && !FirmwareGuestSystemPatchSet.visionOSDisplayIPCPatches.contains($0.identifier)
                    && $0.identifier != FirmwareGuestSystemPatchSet.homePodTopCap
                    && $0.identifier != FirmwareGuestSystemPatchSet.homePodSetupBypass
                    && $0.identifier != FirmwareGuestSystemPatchSet.homePodWelcome
                    && $0.identifier != FirmwareGuestSystemPatchSet.homePodSiriSpeech
                    && $0.identifier != FirmwareGuestSystemPatchSet.homePodAudioProduct
                    && $0.identifier != FirmwareGuestSystemPatchSet.homePodOTAUserland
                    && $0.identifier != FirmwareGuestSystemPatchSet.homePodSoundGlow
                    && $0.identifier != FirmwareGuestSystemPatchSet.tvSetupDisplayLookup
                    && $0.identifier != FirmwareGuestSystemPatchSet.tvSetupFocus
                    && $0.identifier != FirmwareGuestSystemPatchSet.tvLocalActivation
                    && $0.identifier != FirmwareGuestSystemPatchSet.tvLegacySetup
                    && $0.identifier != FirmwareGuestSystemPatchSet.homePodCryptexStaging
                    && $0.identifier != FirmwareGuestSystemPatchSet.homePodCryptexClass
                    && $0.identifier != FirmwareGuestSystemPatchSet.homePodAdHocInstall
                    && $0.identifier != "llb-exp-nvram_scrub_bypass"
                    // The thread_set_state chain relaxations are blocked in every
                    // preset, experimental included, so each is a deliberate choice.
                    && $0.identifier != "kernel-exp-frida_tss_clause_exception"
                    && $0.identifier != "kernel-exp-frida_tss_clause_audit"
                    && $0.identifier != "kernel-exp-frida_tss_clause_debug_flavors"
                    // libvmapplekrw is strictly opt-in across every shipped preset.
                    && $0.identifier != FirmwareKernelKRWPatchSet.kernelKext
                    && $0.identifier != FirmwareKernelKRWPatchSet.guestTools
                    && $0.applicability.matches(iOSBase: version, cloudOS: cloud)
            }.map(\.identifier))
            #expect(experimental.enabled.subtracting(standard.enabled) == applicableManual)
            #expect(standard.enabled.subtracting(experimental.enabled).isEmpty)
            #expect(experimental.isEnabled(FirmwareGuestSystemPatchSet.settingsRootRows))
            #expect(experimental.isEnabled(FirmwareGuestSystemPatchSet.settingsSoftwareUpdate))
        }
    }

    @Test
    func `The two patches pinned by release are off everywhere else`() throws {
        // These two were flags once (`--force-exc-guard`, `--force-dsc-maxslide`).
        // They are now pinned to the release that needs them, so a base that does
        // not need them never gets them from a preset.
        let pinned = ["kernel-boot-thread_guard_violation": 18, "dyld-boot-maxslide": 27]
        for (identifier, requiredMajor) in pinned {
            for base in [18, 26, 27] {
                let plan = try VPhonePatchPlan.resolve(
                    preset: FirmwarePatchSetCatalog.experimentalPreset,
                    patchSets: FirmwarePatchSetCatalog.bundled,
                    iOSBase: VPhoneVersion("\(base).0"),
                    cloudOS: VPhoneVersion("26.4"),
                )
                #expect(
                    plan.isEnabled(identifier) == (base == requiredMajor),
                    "\(identifier) on iOS \(base) should be \(base == requiredMajor)",
                )
            }
        }
    }

    @Test
    func `Standard opens the paravirtual user clients on every base`() throws {
        // A daemon has to reach the paravirtual GPU: cameracaptured prewarms its
        // shaders at boot and crash-loops without it. Before 27 that is the narrow
        // allowlist; on 27 the broad gate is boot-essential and opens everything, so
        // the narrow patch skips by version there rather than being blocked.
        let narrow = FirmwarePatchSetCatalog.paravirtUserClientsPatch
        let broad = "kernel-boot-iouc_sandbox_gate"
        #expect(!FirmwarePatchSetCatalog.manualOnlyPatches.contains(narrow))
        #expect(FirmwarePatchSetCatalog.standardPreset.selection.includes(narrow))
        for base in ["18.6.2", "26.0", "26.4", "26.6.2", "27.0"] {
            for cloud in ["26.1", "26.4"] {
                let plan = try VPhonePatchPlan.resolve(
                    preset: FirmwarePatchSetCatalog.standardPreset,
                    patchSets: FirmwarePatchSetCatalog.bundled,
                    iOSBase: VPhoneVersion(base),
                    cloudOS: VPhoneVersion(cloud),
                )
                let is27 = base.hasPrefix("27.")
                #expect(plan.isEnabled(narrow) == !is27, "\(narrow) on \(base)/\(cloud)")
                #expect(plan.skippedByVersion.contains(narrow) == is27, "\(narrow) on \(base)/\(cloud)")
                #expect(plan.isEnabled(broad) == is27, "\(broad) on \(base)/\(cloud)")
            }
        }
    }

    @Test
    func `Standard turns ProMotion on, on every base`() throws {
        let patch = FirmwarePatchSetCatalog.proMotionPatch
        #expect(!FirmwarePatchSetCatalog.manualOnlyPatches.contains(patch))
        #expect(FirmwarePatchSetCatalog.standardPreset.selection.includes(patch))
        for base in ["18.6.2", "26.0", "26.4", "26.6.2", "27.0"] {
            for cloud in ["26.1", "26.4"] {
                let plan = try VPhonePatchPlan.resolve(
                    preset: FirmwarePatchSetCatalog.standardPreset,
                    patchSets: FirmwarePatchSetCatalog.bundled,
                    iOSBase: VPhoneVersion(base),
                    cloudOS: VPhoneVersion(cloud),
                )
                #expect(plan.isEnabled(patch), "\(patch) on \(base)/\(cloud)")
            }
        }
        // A VM that blocks it runs at 60 Hz.
        let blocked = try VPhonePatchPlan.resolve(
            preset: FirmwarePatchSetCatalog.standardPreset,
            patchSets: FirmwarePatchSetCatalog.bundled,
            iOSBase: VPhoneVersion("27.0"),
            cloudOS: VPhoneVersion("26.4"),
            blocked: [patch],
        )
        #expect(!blocked.isEnabled(patch))
        // vphone-hv reads the same choice, under every name that a machine can have recorded.
        let names = FirmwarePatchSetCatalog.renamedPatches.filter { $0.value == patch }.map(\.key) + [patch]
        #expect(VPhoneDisplayRefreshRate.proMotionPatches == Set(names))
    }

    @Test
    func `Standard enables persistent GPU caches while explicit blocks and tvOS stay off`() throws {
        let patch = FirmwarePatchSetCatalog.paravirtTask3Patch
        let guest = FirmwareGuestSystemPatchSet.metalCacheReuse
        let standard = try VPhonePatchPlan.resolve(
            preset: FirmwarePatchSetCatalog.standardPreset,
            patchSets: FirmwarePatchSetCatalog.bundled,
            iOSBase: VPhoneVersion("27.0.1"), cloudOS: VPhoneVersion("26.4"),
        )
        #expect(standard.isEnabled(patch))
        #expect(standard.isEnabled(guest))
        // Existing records use the experimental identifier. A saved opt-out
        // must still win when the preset now turns the renamed patch on.
        let blocked = try VPhonePatchPlan.resolve(
            preset: FirmwarePatchSetCatalog.standardPreset,
            patchSets: FirmwarePatchSetCatalog.bundled,
            iOSBase: VPhoneVersion("27.0.1"), cloudOS: VPhoneVersion("26.4"),
            blocked: Set(FirmwarePatchSetCatalog.currentIdentifiers(["kernel-exp-paravirt_gpu_task3"])),
        )
        #expect(!blocked.isEnabled(patch))
        // cloudOS 26.1–26.3 request binary version 238 (< 245) and lack the
        // 26.4+ task-initializer anchors; cloudOS 26.4+ enable Task3 (patched
        // on 26.4–26.x, recognized in place on 27.2+).
        for (iOS, cloudOS) in [("18.6.2", "26.1"), ("26.2", "26.2"), ("26.3.1", "26.3")] {
            let plan = try VPhonePatchPlan.resolve(
                preset: FirmwarePatchSetCatalog.standardPreset,
                patchSets: FirmwarePatchSetCatalog.bundled,
                iOSBase: VPhoneVersion(iOS), cloudOS: VPhoneVersion(cloudOS),
            )
            #expect(!plan.isEnabled(patch))
        }
        for (iOS, cloudOS) in [("26.6.2", "26.5"), ("26.6.2", "26.6"), ("27.2", "27.2")] {
            let plan = try VPhonePatchPlan.resolve(
                preset: FirmwarePatchSetCatalog.standardPreset,
                patchSets: FirmwarePatchSetCatalog.bundled,
                iOSBase: VPhoneVersion(iOS), cloudOS: VPhoneVersion(cloudOS),
            )
            #expect(plan.isEnabled(patch))
        }
        for preset in [FirmwarePatchSetCatalog.tvOSPreset, FirmwarePatchSetCatalog.tvOS4KPreset, FirmwarePatchSetCatalog.homePodMiniPreset] {
            let plan = try VPhonePatchPlan.resolve(
                preset: preset, patchSets: FirmwarePatchSetCatalog.bundled,
                iOSBase: VPhoneVersion("27.0"), cloudOS: VPhoneVersion("26.4"),
            )
            #expect(!plan.isEnabled(patch))
            #expect(!plan.isEnabled(guest))
        }
    }

    @Test func `GLES depth and cache dependencies follow selection across OS versions`() throws {
        let patches: Set<String> = [
            FirmwareGuestSystemPatchSet.glesDepthClip,
            FirmwareGuestSystemPatchSet.paravirtGPUCompilerCache,
            FirmwareGuestSystemPatchSet.metalCacheReuseKey,
        ]
        for base in ["16.6.1", "17.7", "18.6.2", "26.4", "26.6.2", "27.1", "28.0", "unknown"] {
            for cloud in ["26.1", "26.4", "27.0", "unknown"] {
                let plan = try VPhonePatchPlan.resolve(
                    preset: FirmwarePatchSetCatalog.standardPreset,
                    patchSets: FirmwarePatchSetCatalog.bundled,
                    iOSBase: VPhoneVersion(base), cloudOS: VPhoneVersion(cloud),
                )
                #expect(plan.enabled.isSuperset(of: patches), "\(base)/\(cloud)")
                #expect(plan.skippedByVersion.isDisjoint(with: patches))
                let updated = FirmwareGuestPatchResolution.effectiveEnabled(
                    planEnabled: [], selectionEnabled: plan.enabled,
                )
                #expect(updated.isSuperset(of: patches), "Old boot plans must not suppress the guest correction")
                #expect(FirmwareGuestPatchResolution.missingGLESDepthDependencies(
                    enabled: updated, previouslyApplied: [],
                ).isEmpty)
                #expect(FirmwareGuestPatchResolution.missingCompilerCacheDependencies(enabled: updated).isEmpty)
                for patch in patches {
                    let blocked = try VPhonePatchPlan.resolve(
                        preset: FirmwarePatchSetCatalog.standardPreset,
                        patchSets: FirmwarePatchSetCatalog.bundled,
                        iOSBase: VPhoneVersion(base), cloudOS: VPhoneVersion(cloud),
                        blocked: [patch],
                    )
                    #expect(!blocked.isEnabled(patch))
                    #expect(FirmwareGuestPatchResolution.guestPatchesOff(selectionEnabled: blocked.enabled).contains(patch))
                    #expect(!FirmwareGuestPatchResolution.effectiveEnabled(
                        planEnabled: patches, selectionEnabled: blocked.enabled,
                    ).contains(patch))
                    if patch == FirmwareGuestSystemPatchSet.glesDepthClip {
                        #expect(FirmwareGuestPatchResolution.missingGLESDepthDependencies(
                            enabled: blocked.enabled, previouslyApplied: patches,
                        ).isEmpty, "Reverting depth still requires the compiler refresh and cache identity")
                    }
                }
                let excludedFamilies = ["tvos", "tvos-4k", "homepod-mini", "homeview", "visionos"]
                for preset in FirmwarePatchSetCatalog.builtInPresets where excludedFamilies.contains(preset.identifier) {
                    let excluded = try VPhonePatchPlan.resolve(
                        preset: preset, patchSets: FirmwarePatchSetCatalog.bundled,
                        iOSBase: VPhoneVersion(base), cloudOS: VPhoneVersion(cloud),
                    )
                    #expect(excluded.enabled.isDisjoint(with: patches), "\(preset.identifier): \(base)/\(cloud)")
                }
            }
        }
    }

    @Test(arguments: [FirmwareGuestSystemPatchSet.glesUpperLeft, FirmwareGuestSystemPatchSet.metalVertexIDFormat,
                     FirmwareGuestSystemPatchSet.glesPrimitiveRestart, FirmwareGuestSystemPatchSet.glesPointDraw,
                     FirmwareGuestSystemPatchSet.glesBlitOrientation, FirmwareGuestSystemPatchSet.paravirtGPUIndexOffset,
                     FirmwareGuestSystemPatchSet.paravirtGPUPrimitiveRestart])
    func `GPU driver corrections are left to the driver, not to a release`(patch: String) throws {
        for base in ["26.4", "26.5", "26.6", "26.6.2", "26.7", "27.0.1", "27.1", "27.3.1", "unknown"] {
            for cloud in ["26.1", "26.4", "26.5", "27.2", "28.0", "unknown"] {
                let plan = try VPhonePatchPlan.resolve(
                    preset: FirmwarePatchSetCatalog.standardPreset,
                    patchSets: FirmwarePatchSetCatalog.bundled,
                    iOSBase: VPhoneVersion(base), cloudOS: VPhoneVersion(cloud),
                )
                #expect(plan.isEnabled(patch), "\(base)/\(cloud)")
                let updated = FirmwareGuestPatchResolution.effectiveEnabled(
                    planEnabled: [], selectionEnabled: plan.enabled,
                )
                #expect(updated.contains(patch), "A guest update must include new patches absent from the boot plan")
            }
        }
        let blocked = try VPhonePatchPlan.resolve(
            preset: FirmwarePatchSetCatalog.standardPreset,
            patchSets: FirmwarePatchSetCatalog.bundled,
            iOSBase: VPhoneVersion("26.6.2"), cloudOS: VPhoneVersion("26.4"),
            blocked: [patch],
        )
        #expect(!blocked.isEnabled(patch))
        #expect(FirmwareGuestPatchResolution.guestPatchesOff(selectionEnabled: blocked.enabled).contains(patch))
        #expect(!FirmwareGuestPatchResolution.effectiveEnabled(
            planEnabled: [patch], selectionEnabled: blocked.enabled,
        ).contains(patch))
        for preset in [FirmwarePatchSetCatalog.tvOSPreset, FirmwarePatchSetCatalog.tvOS4KPreset,
                       FirmwarePatchSetCatalog.homePodMiniPreset, FirmwarePatchSetCatalog.homeViewPreset,
                       FirmwarePatchSetCatalog.visionOSPreset, FirmwarePatchSetCatalog.watchOSPreset] {
            for (base, cloud) in [("26.6.2", "26.4"), ("27.3.1", "27.2")] {
                let plan = try VPhonePatchPlan.resolve(
                    preset: preset, patchSets: FirmwarePatchSetCatalog.bundled,
                    iOSBase: VPhoneVersion(base), cloudOS: VPhoneVersion(cloud),
                )
                #expect(!plan.isEnabled(patch), "\(preset.identifier)")
            }
        }
    }

    @Test
    func `The legacy GPU transport follows the measured OS pairs`() throws {
        let patch = FirmwareGuestSystemPatchSet.ios18GPUTransport
        for base in ["17.6", "17.7", "18.1", "18.5", "18.6", "18.6.2", "18.7.2", "26.1", "unknown"] {
            for cloud in ["18.6", "26.1", "26.4", "unknown"] {
                let plan = try VPhonePatchPlan.resolve(
                    preset: FirmwarePatchSetCatalog.standardPreset,
                    patchSets: FirmwarePatchSetCatalog.bundled,
                    iOSBase: VPhoneVersion(base), cloudOS: VPhoneVersion(cloud),
                )
                let supported = ["17.7", "18.6", "18.6.2"].contains(base) && cloud == "26.1"
                #expect(plan.isEnabled(patch) == supported, "\(base)/\(cloud)")
            }
        }
        for preset in [FirmwarePatchSetCatalog.tvOSPreset, FirmwarePatchSetCatalog.tvOS4KPreset,
                       FirmwarePatchSetCatalog.homePodMiniPreset, FirmwarePatchSetCatalog.homeViewPreset] {
            let plan = try VPhonePatchPlan.resolve(
                preset: preset, patchSets: FirmwarePatchSetCatalog.bundled,
                iOSBase: VPhoneVersion("18.6.2"), cloudOS: VPhoneVersion("26.1"),
            )
            #expect(!plan.isEnabled(patch), "\(preset.identifier)")
        }
    }

    @Test
    func `Astronomy background fallback is gated to iOS 17.7 and cloudOS 26.1`() throws {
        let patch = FirmwareGuestSystemPatchSet.ios17AstronomyBackground
        let catalog = FirmwarePatchSetCatalog.bundled
        for (base, cloud, expected) in [
            ("17.7", "26.1", true),
            ("17.7", "26.4", false),
            ("18.6.2", "26.1", false),
        ] {
            let plan = try VPhonePatchPlan.resolve(
                preset: FirmwarePatchSetCatalog.standardPreset, patchSets: catalog,
                iOSBase: VPhoneVersion(base), cloudOS: VPhoneVersion(cloud),
            )
            #expect(plan.isEnabled(patch) == expected, "\(base)/\(cloud)")
        }
        let blocked = try VPhonePatchPlan.resolve(
            preset: FirmwarePatchSetCatalog.standardPreset, patchSets: catalog,
            iOSBase: VPhoneVersion("17.7"), cloudOS: VPhoneVersion("26.1"),
            blocked: [patch],
        )
        #expect(!blocked.isEnabled(patch))
    }

    @Test
    func `Safari software rendering is scoped to the affected iOS and cloudOS pair`() throws {
        let patch = FirmwareGuestSystemPatchSet.ios18SafariSoftwareRendering
        for (base, cloud, expected) in [
            ("18.6.2", "26.1", true),
            ("18.6", "26.1", true),
            ("18.5", "26.1", false),
            ("18.7.2", "26.1", false),
            ("18.6.2", "18.6", false),
            ("18.6.2", "26.4", false),
            ("26.1", "26.1", false),
        ] {
            let plan = try VPhonePatchPlan.resolve(
                preset: FirmwarePatchSetCatalog.standardPreset,
                patchSets: FirmwarePatchSetCatalog.bundled,
                iOSBase: VPhoneVersion(base), cloudOS: VPhoneVersion(cloud),
            )
            #expect(plan.isEnabled(patch) == expected, "\(base)/\(cloud)")
        }
        let blocked = try VPhonePatchPlan.resolve(
            preset: FirmwarePatchSetCatalog.standardPreset,
            patchSets: FirmwarePatchSetCatalog.bundled,
            iOSBase: VPhoneVersion("18.6.2"), cloudOS: VPhoneVersion("26.1"),
            blocked: [patch],
        )
        #expect(!blocked.isEnabled(patch))
        #expect(FirmwareGuestPatchResolution.guestPatchesOff(selectionEnabled: blocked.enabled).contains(patch))
        for preset in [FirmwarePatchSetCatalog.tvOSPreset, FirmwarePatchSetCatalog.tvOS4KPreset,
                       FirmwarePatchSetCatalog.homePodMiniPreset, FirmwarePatchSetCatalog.homeViewPreset,
                       FirmwarePatchSetCatalog.visionOSPreset] {
            let plan = try VPhonePatchPlan.resolve(
                preset: preset, patchSets: FirmwarePatchSetCatalog.bundled,
                iOSBase: VPhoneVersion("18.6.2"), cloudOS: VPhoneVersion("26.1"),
            )
            #expect(!plan.isEnabled(patch), "\(preset.identifier)")
        }
    }

    @Test
    func `Standard names the GLES renderer on every base while tvOS stays off`() throws {
        let patch = FirmwarePatchSetCatalog.paravirtGLESPatch
        #expect(!FirmwarePatchSetCatalog.manualOnlyPatches.contains(patch))
        for base in ["18.6.2", "26.4", "26.6.2", "27.0.1"] {
            for cloud in ["26.1", "26.4"] {
                let plan = try VPhonePatchPlan.resolve(
                    preset: FirmwarePatchSetCatalog.standardPreset,
                    patchSets: FirmwarePatchSetCatalog.bundled,
                    iOSBase: VPhoneVersion(base), cloudOS: VPhoneVersion(cloud),
                )
                #expect(plan.isEnabled(patch), "\(patch) on \(base)/\(cloud)")
            }
        }
        for preset in [FirmwarePatchSetCatalog.tvOSPreset, FirmwarePatchSetCatalog.tvOS4KPreset, FirmwarePatchSetCatalog.homePodMiniPreset] {
            let plan = try VPhonePatchPlan.resolve(
                preset: preset, patchSets: FirmwarePatchSetCatalog.bundled,
                iOSBase: VPhoneVersion("27.0"), cloudOS: VPhoneVersion("26.4"),
            )
            #expect(!plan.isEnabled(patch))
        }
    }

    @Test
    func `Standard enables VirtIO memory balloon on every base while tvOS and visionOS stay off`() throws {
        let patch = FirmwarePatchSetCatalog.virtioBalloonPatch
        #expect(!FirmwarePatchSetCatalog.manualOnlyPatches.contains(patch))
        for base in ["18.6.2", "26.4", "26.6.2", "27.0.1", "27.2"] {
            for cloud in ["26.1", "26.4", "27.2"] {
                let plan = try VPhonePatchPlan.resolve(
                    preset: FirmwarePatchSetCatalog.standardPreset,
                    patchSets: FirmwarePatchSetCatalog.bundled,
                    iOSBase: VPhoneVersion(base), cloudOS: VPhoneVersion(cloud),
                )
                #expect(plan.isEnabled(patch), "\(patch) on \(base)/\(cloud)")
            }
        }
        let blocked = try VPhonePatchPlan.resolve(
            preset: FirmwarePatchSetCatalog.standardPreset,
            patchSets: FirmwarePatchSetCatalog.bundled,
            iOSBase: VPhoneVersion("27.0.1"), cloudOS: VPhoneVersion("26.4"),
            blocked: [patch],
        )
        #expect(!blocked.isEnabled(patch))
        for preset in [
            FirmwarePatchSetCatalog.tvOSPreset,
            FirmwarePatchSetCatalog.tvOS4KPreset,
            FirmwarePatchSetCatalog.homeViewPreset,
            FirmwarePatchSetCatalog.homePodMiniPreset,
            FirmwarePatchSetCatalog.visionOSPreset,
            FirmwarePatchSetCatalog.minimalPreset,
            FirmwarePatchSetCatalog.watchOSPreset,
        ] {
            let plan = try VPhonePatchPlan.resolve(
                preset: preset, patchSets: FirmwarePatchSetCatalog.bundled,
                iOSBase: VPhoneVersion("27.0.1"), cloudOS: VPhoneVersion("26.4"),
            )
            #expect(!plan.isEnabled(patch), "\(preset.identifier)")
        }
    }

    @Test
    func `A renamed patch maps to one the catalogue declares`() {
        let declared = Set(FirmwarePatchSetCatalog.allDeclarations.map(\.identifier))
        for (old, new) in FirmwarePatchSetCatalog.renamedPatches {
            #expect(!declared.contains(old), "\(old) is still declared")
            #expect(declared.contains(new), "\(old) maps to \(new), which nothing declares")
        }
        // Records using an old identifier, possibly beside its replacement,
        // read as the new one, once, in place.
        #expect(
            FirmwarePatchSetCatalog.currentIdentifiers([
                "kernel-exp-hv_vmm",
                "kernel-exp-display_refresh_120hz",
                FirmwarePatchSetCatalog.proMotionPatch,
                "kernel-exp-paravirt_gpu_task3",
                FirmwarePatchSetCatalog.paravirtTask3Patch,
            ]) == ["kernel-exp-hv_vmm", FirmwarePatchSetCatalog.proMotionPatch, FirmwarePatchSetCatalog.paravirtTask3Patch],
        )
    }

    /// Records, presets and options outlive a patch that another one covers, or
    /// that is gone. None of its names may make a plan fail.
    @Test
    func `A merged or withdrawn patch is still readable`() {
        let declared = Set(FirmwarePatchSetCatalog.allDeclarations.map(\.identifier))
        for (old, new) in FirmwarePatchSetCatalog.mergedPatches {
            #expect(!declared.contains(old), "\(old) is still declared")
            #expect(declared.contains(new), "\(old) maps to \(new), which nothing declares")
        }
        #expect(declared.isDisjoint(with: FirmwarePatchSetCatalog.withdrawnPatches))

        let old = [
            "kernel-boot-dounmount", "kernel-boot-bsd_init_auth", "kernel-boot-bsd_init_rootvp",
            "kernel-boot-amfi_execve", "kernel-boot-post_validation_unsigned", "kernel-boot-syscallmask", "kernel-boot-kcall10",
        ]
        #expect(FirmwarePatchSetCatalog.currentIdentifiers(old) == [
            "kernel-boot-bsd_init_rootvp", "kernel-boot-cred_label_update_execve", "kernel-boot-post_validation",
            "kernel-boot-kcall10",
        ])
        // Leaving off one of two that wrote the same must not leave off the other.
        #expect(FirmwarePatchSetCatalog.currentExcludedIdentifiers(old) == ["kernel-boot-bsd_init_rootvp", "kernel-boot-kcall10"])
    }

    @Test
    func `A preset and options that name old patches resolve`() throws {
        var allowing = FirmwarePatchSetCatalog.standardPreset
        allowing.selection = .allow(["kernel-boot-dounmount", "kernel-boot-syscallmask", "kernel-boot-bsd_init_auth", "kernel-boot-kcall10"])
        var blocking = FirmwarePatchSetCatalog.standardPreset
        blocking.selection = .block(["kernel-boot-dounmount", "kernel-boot-syscallmask", "kernel-boot-bsd_init_auth", "kernel-boot-kcall10"])
        for (preset, rootvp, kcall) in [(allowing, true, true), (blocking, true, false)] {
            let pipeline = FirmwarePipeline(
                vmDirectory: FileManager.default.temporaryDirectory, variant: .jb, verbose: false, preset: preset,
                blockedPatches: ["kernel-boot-amfi_execve"], allowedPatches: ["kernel-boot-dounmount"],
            )
            let plan = try #require(try pipeline.resolvePlan(iOSBase: VPhoneVersion("27.0.1"), cloudOS: VPhoneVersion("26.4")))
            #expect(plan.isEnabled("kernel-boot-bsd_init_rootvp") == rootvp)
            #expect(plan.isEnabled("kernel-boot-kcall10") == kcall)
        }
    }

    @Test
    func `Frida gates retain the measured cloudOS 26.1 syscall filter exception`() throws {
        for cloud in ["26.1", "26.4"] {
            let plan = try VPhonePatchPlan.resolve(
                preset: FirmwarePatchSetCatalog.experimentalPreset,
                patchSets: FirmwarePatchSetCatalog.bundled,
                iOSBase: VPhoneVersion("26.4"),
                cloudOS: VPhoneVersion(cloud),
            )
            // The patches 26.4 can carry that this preset still selects, which is
            // the comparison both halves of this test are about: everything applies
            // on 26.4 and only the syscall filter on 26.1. The thread_set_state
            // chain relaxations are blocked here like everywhere else, and the MACF
            // one is declared for cloudOS 27, so neither is in either set.
            let experimentalBlocks: Set<String> =
                if case let .block(blocked) = FirmwarePatchSetCatalog.experimentalPreset.selection { blocked } else { [] }
            let on = FirmwareKernelFridaPatchSet.manifest.patches
                .filter { $0.applicability.matches(iOSBase: VPhoneVersion("26.4"), cloudOS: VPhoneVersion("26.4")) }
                .filter { !experimentalBlocks.contains($0.identifier) }
                .allSatisfy { plan.isEnabled($0.identifier) }
            #expect(on == (cloud == "26.4"))
            #expect(plan.isEnabled("kernel-exp-frida_syscall_filter_off"))
            let standard = try VPhonePatchPlan.resolve(
                preset: FirmwarePatchSetCatalog.standardPreset, patchSets: FirmwarePatchSetCatalog.bundled,
                iOSBase: VPhoneVersion("16.6.1"), cloudOS: VPhoneVersion(cloud)
            )
            #expect(!standard.isEnabled("kernel-exp-frida_syscall_filter_off"))
        }
    }

    @Test
    func `The hv_vmm_present patches move together, and only experimental has them`() throws {
        // Three patches, one behaviour: the kernel OID rename, the shared-cache
        // mangle and the watchdogd cache patch. A plan holding some without the
        // rest is broken — the rename alone breaks the graphics and ML paths and
        // panics watchdogd, the others alone do nothing — and all together brick a
        // freshly restored 26.4 guest, which is why standard has none. See
        // FirmwareKernelHypervisorPatchSet.
        let pair = FirmwarePatchSetCatalog.hypervisorConcealmentPatches
        #expect(pair.count == 3)
        for identifier in pair {
            let declaration = try #require(
                FirmwarePatchSetCatalog.allDeclarations.first { $0.identifier == identifier },
                "\(identifier) is not declared by any bundled set",
            )
            // Not boot-essential: standard drops both, and a shipped preset that
            // drops a boot-essential patch warns on every run.
            #expect(!declaration.bootEssential)
        }
        for base in ["18.6.2", "26.4", "27.0"] {
            for cloud in ["26.1", "26.4"] {
                for preset in FirmwarePatchSetCatalog.builtInPresets {
                    let plan = try VPhonePatchPlan.resolve(
                        preset: preset,
                        patchSets: FirmwarePatchSetCatalog.bundled,
                        iOSBase: VPhoneVersion(base),
                        cloudOS: VPhoneVersion(cloud),
                    )
                    let on = pair.filter { plan.isEnabled($0) }
                    #expect(
                        on.isEmpty || on == pair,
                        "\(preset.identifier) on \(base)/\(cloud) enabled only \(on)",
                    )
                    #expect(on.isEmpty == (preset.identifier != "experimental"))
                }
            }
        }
    }

    @Test
    func `Every set's manifest survives a plist round trip`() throws {
        for manifest in FirmwarePatchSetCatalog.bundled {
            let decoded = try VPhonePatchSetManifest.decode(manifest.encodedPlist())
            #expect(decoded == manifest, "\(manifest.identifier) did not round trip")
        }
    }

    @Test
    func `Every built-in preset survives a plist round trip`() throws {
        for preset in FirmwarePatchSetCatalog.builtInPresets {
            #expect(try VPhonePatchPreset.decode(preset.encodedPlist()) == preset)
        }
    }

    @Test
    func `The shipped preset plists match the built-in copies`() throws {
        // The bundle reads the plists; a dev build falls back to the Swift copies.
        // They have to agree, or a VM built from an Xcode build and a VM built from
        // a staged bundle would get different patches.
        let directory = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // PatchSets
            .deletingLastPathComponent() // FirmwarePatcherTests
            .deletingLastPathComponent() // VPhoneCommand
            .deletingLastPathComponent() // VPhoneExecutable/VPhoneCommand
            .appendingPathComponent("VPhoneVirtualization/Resources/patches_presets", isDirectory: true)
        let shipped = try VPhonePatchPreset.readAll(fromDirectory: directory)
        #expect(shipped.count == FirmwarePatchSetCatalog.builtInPresets.count)
        for builtIn in FirmwarePatchSetCatalog.builtInPresets {
            let match = shipped.first { $0.identifier == builtIn.identifier }
            if match != builtIn, let match,
               case let .block(shippedBlocked) = match.selection,
               case let .block(builtInBlocked) = builtIn.selection {
                let missing = builtInBlocked.subtracting(shippedBlocked).sorted()
                let extra = shippedBlocked.subtracting(builtInBlocked).sorted()
                #expect(match == builtIn, "\(builtIn.identifier).plist differs from the built-in copy — plist missing: \(missing), plist extra: \(extra)")
            } else {
                #expect(match == builtIn, "\(builtIn.identifier).plist differs from the built-in copy")
            }
        }
    }

    @Test
    func `Bluetooth HCI transport is declared, manual only and blocked in every Block preset`() throws {
        let id = FirmwareGuestSystemPatchSet.bluetoothHCITransport
        let declaration = try #require(FirmwarePatchSetCatalog.allDeclarations.first { $0.identifier == id })
        #expect(declaration.target == .guestExecutable(path: "/usr/sbin/bluetoothd"))
        #expect(declaration.applicability.matches(iOSBase: VPhoneVersion("26.0"), cloudOS: VPhoneVersion("26.0")))
        #expect(declaration.applicability.matches(iOSBase: VPhoneVersion("27.0.1"), cloudOS: VPhoneVersion("27.0")))
        #expect(!declaration.applicability.matches(iOSBase: VPhoneVersion("18.6"), cloudOS: VPhoneVersion("26.0")))
        #expect(FirmwarePatchSetCatalog.manualOnlyPatches.contains(id))
        for preset in FirmwarePatchSetCatalog.builtInPresets {
            #expect(!preset.selection.includes(id), "\(preset.identifier) selects \(id)")
            if case let .block(blocked) = preset.selection {
                #expect(blocked.contains(id), "\(preset.identifier) does not block \(id)")
            }
        }
        let standard = try VPhonePatchPlan.resolve(
            preset: FirmwarePatchSetCatalog.standardPreset,
            patchSets: FirmwarePatchSetCatalog.bundled,
            iOSBase: VPhoneVersion("27.0"),
            cloudOS: VPhoneVersion("27.0"),
        )
        #expect(!standard.isEnabled(id))
    }

    @Test
    func `libvmapplekrw kext and guest tools are strictly opt-in in every shipped preset and resolve when allowed`() throws {
        let krwPatches: Set<String> = [
            FirmwareKernelKRWPatchSet.kernelKext,
            FirmwareKernelKRWPatchSet.guestTools,
        ]
        #expect(krwPatches.isSubset(of: FirmwarePatchSetCatalog.manualOnlyPatches))
        for preset in FirmwarePatchSetCatalog.builtInPresets {
            #expect(preset.patchSets.contains(.bundled(FirmwareKernelKRWPatchSet.identifier)), "\(preset.identifier) omits libvmapplekrw set")
            for (base, cloud) in [("26.4", "26.4"), ("27.2", "27.2")] {
                let defaultPlan = try VPhonePatchPlan.resolve(
                    preset: preset,
                    patchSets: FirmwarePatchSetCatalog.bundled,
                    iOSBase: VPhoneVersion(base),
                    cloudOS: VPhoneVersion(cloud),
                )
                #expect(defaultPlan.enabled.isDisjoint(with: krwPatches), "\(preset.identifier) enabled libvmapplekrw by default")
                let allowedPlan = try VPhonePatchPlan.resolve(
                    preset: preset,
                    patchSets: FirmwarePatchSetCatalog.bundled,
                    iOSBase: VPhoneVersion(base),
                    cloudOS: VPhoneVersion(cloud),
                    allowed: krwPatches,
                )
                #expect(allowedPlan.enabled.isSuperset(of: krwPatches), "\(preset.identifier) did not resolve allowed libvmapplekrw patches")
            }
        }
    }

    @Test
    func `only an iPhone or iPad guest takes libvmapplekrw`() {
        let enabled: Set = [FirmwareKernelKRWPatchSet.guestTools]
        for family in [VPhoneGuestDevice.Family.iPhone, .iPad] {
            #expect(FirmwareKernelKRWPatchSet.guestRefusal(enabled: enabled, family: family) == nil)
        }
        for family in [VPhoneGuestDevice.Family.watch, .appleTV, .homePod, .vision, .homeView] {
            #expect(FirmwareKernelKRWPatchSet.guestRefusal(enabled: enabled, family: family)?.contains("--krw") == true)
            #expect(FirmwareKernelKRWPatchSet.guestRefusal(enabled: [FirmwareResearchBoardPatchSet.kernelMix], family: family) == nil)
        }
    }

    @Test
    func `a template with libvmapplekrw serves only those who ask for it, and one without it only the rest`() {
        let both = Set(FirmwareKernelKRWPatchSet.patches), half: Set = [FirmwareKernelKRWPatchSet.kernelKext]
        for wanted in [[], half, both] {
            for built in [[], half, both] {
                let conflict = FirmwareKernelKRWPatchSet.templateConflict(requested: wanted, enabled: built.union(["kernel-other"]))
                #expect((conflict == nil) == (wanted == built))
            }
        }
        #expect(FirmwareKernelKRWPatchSet.templateConflict(requested: both, enabled: [])?.contains("without") == true)
        #expect(FirmwareKernelKRWPatchSet.templateConflict(requested: [], enabled: both)?.contains("was not given") == true)
    }

    @Test
    func `libvmapplekrw is asked for by --krw or by a preset that turns it on`() throws {
        let patches = FirmwareKernelKRWPatchSet.patches, kext = FirmwareKernelKRWPatchSet.kernelKext
        for preset in FirmwarePatchSetCatalog.builtInPresets {
            var own = preset
            own.selection = own.selection.allowing([kext])
            for (preset, blocked, allowed) in [(preset, [], []), (preset, [], patches), (preset, [kext], patches), (own, [], []), (own, [kext], [])] {
                let plan = try VPhonePatchPlan.resolve(
                    preset: preset, patchSets: FirmwarePatchSetCatalog.bundled, iOSBase: VPhoneVersion("26.4"), cloudOS: VPhoneVersion("26.4"),
                    blocked: Set(blocked), allowed: Set(allowed),
                )
                #expect(FirmwareKernelKRWPatchSet.requested(preset: preset, blocked: blocked, allowed: allowed) == plan.enabled.intersection(patches))
            }
        }
        var without = FirmwarePatchSetCatalog.standardPreset
        without.patchSets.removeAll { $0 == .bundled(FirmwareKernelKRWPatchSet.identifier) }
        #expect(FirmwareKernelKRWPatchSet.requested(preset: without, allowed: patches).isEmpty)
    }

    @Test
    func `explicit preset without libvmapplekrw patch set is refused with --krw even when cloning from a template`() {
        let patches = FirmwareKernelKRWPatchSet.patches
        var without = FirmwarePatchSetCatalog.standardPreset
        without.identifier = "custom-no-krw"
        without.patchSets.removeAll { $0 == .bundled(FirmwareKernelKRWPatchSet.identifier) }

        // Explicit --preset omitting the KRW set + matching --template + --krw must be refused,
        // otherwise requested() returns [] and --krw would be silently ignored.
        let withTemplateRefusal = FirmwareKernelKRWPatchSet.presetRefusal(
            allowedPatches: patches,
            preset: without,
            hasTemplate: true,
            hasExplicitPreset: true,
        )
        #expect(withTemplateRefusal?.hasPrefix("--krw: ") == true)
        #expect(withTemplateRefusal?.contains(FirmwareKernelKRWPatchSet.kernelKext) == true)

        // Without --template, still refused.
        let withoutTemplateRefusal = FirmwareKernelKRWPatchSet.presetRefusal(
            allowedPatches: patches,
            preset: without,
            hasTemplate: false,
            hasExplicitPreset: true,
        )
        #expect(withoutTemplateRefusal == withTemplateRefusal)

        // Without an explicit --preset, --template defers to templateConflict against the template's plan.
        #expect(FirmwareKernelKRWPatchSet.presetRefusal(
            allowedPatches: patches,
            preset: without,
            hasTemplate: true,
            hasExplicitPreset: false,
        ) == nil)

        // Without --krw, or with a preset carrying the KRW set, no refusal.
        #expect(FirmwareKernelKRWPatchSet.presetRefusal(
            allowedPatches: [],
            preset: without,
            hasTemplate: true,
            hasExplicitPreset: true,
        ) == nil)
        #expect(FirmwareKernelKRWPatchSet.presetRefusal(
            allowedPatches: patches,
            preset: FirmwarePatchSetCatalog.standardPreset,
            hasTemplate: true,
            hasExplicitPreset: true,
        ) == nil)
    }

    @Test
    func `libvmapplekrw feature is offered on iPhone and iPad presets only and resolves when allowed`() throws {
        let feature = FirmwarePatchSetCatalog.kernelReadWrite
        #expect(FirmwarePatchSetCatalog.features.contains(feature))
        let declared = Set(FirmwarePatchSetCatalog.allDeclarations.map(\.identifier))
        #expect(feature.allPatches.isSubset(of: declared))
        let expected = Set(FirmwareKernelKRWPatchSet.patches)
        let allowedPresets: Set<String> = [
            VPhonePatchPreset.standardIdentifier,
            FirmwarePatchSetCatalog.experimentalPreset.identifier,
            VPhonePatchPreset.minimalIdentifier,
        ]
        for preset in FirmwarePatchSetCatalog.builtInPresets {
            if allowedPresets.contains(preset.identifier) {
                let patches = try #require(feature.patches(in: preset), "\(preset.identifier)")
                #expect(patches == expected, "\(preset.identifier)")
                #expect(feature.isAvailable(in: preset), "\(preset.identifier)")
                let defaultPlan = try VPhonePatchPlan.resolve(
                    preset: preset,
                    patchSets: FirmwarePatchSetCatalog.bundled,
                    iOSBase: VPhoneVersion("26.4"),
                    cloudOS: VPhoneVersion("26.4"),
                )
                #expect(defaultPlan.enabled.isDisjoint(with: patches), "\(preset.identifier) should leave libvmapplekrw off by default")
                let enabledPlan = try VPhonePatchPlan.resolve(
                    preset: preset,
                    patchSets: FirmwarePatchSetCatalog.bundled,
                    iOSBase: VPhoneVersion("26.4"),
                    cloudOS: VPhoneVersion("26.4"),
                    allowed: patches,
                )
                #expect(enabledPlan.enabled.isSuperset(of: patches), "\(preset.identifier) did not enable libvmapplekrw when allowed")
            } else {
                #expect(feature.patches(in: preset) == nil, "\(preset.identifier) should not offer libvmapplekrw")
                #expect(!feature.isAvailable(in: preset), "\(preset.identifier)")
            }
        }
    }

    @Test
    func `Standard comes first in a picker`() {
        #expect(FirmwarePatchSetCatalog.builtInPresets.first?.isStandard == true)
    }

    @Test
    func `No bundled set is external, so root cfw install never loads a file`() {
        for preset in FirmwarePatchSetCatalog.builtInPresets {
            #expect(!preset.usesExternalPatchSets)
        }
    }
}
