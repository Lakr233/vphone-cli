import Foundation
import Testing
@testable import VPhoneCoreKit

/// The template key: which requests may share one template.
struct MachineTemplateKeyTests {
    static func key(
        formatVersion: Int = VPhoneMachineTemplateKey.currentFormatVersion,
        device: String = "iPhone17,3",
        bootChain: String = "abc",
        series: String = "",
        restoreRevision: Int? = nil,
        disk: UInt64 = 64,
        slimming: VPhoneMachineTemplateSlimming = .none,
    ) -> VPhoneMachineTemplateKey {
        VPhoneMachineTemplateKey(
            formatVersion: formatVersion,
            device: device,
            iOSVersion: "27.0",
            iOSBuild: "24A435",
            cloudOSVersion: "26.4",
            cloudOSBuild: "23E5207q",
            patchPreset: "standard",
            bootChainPlanDigest: bootChain,
            bundleSeries: series,
            restoreRevision: restoreRevision,
            diskSizeGB: disk,
            slimming: slimming,
        )
    }

    // MARK: - Identifier

    @Test func `the format 3 identifier is pinned to the canonical description`() {
        // Format 3 omits bundle series and includes restore revision.
        let key = Self.key()
        #expect(key.canonicalDescription == """
        format=3
        device=iPhone17,3
        ios=27.0/24A435
        cloudos=26.4/23E5207q
        preset=standard
        bootchain=abc
        restore=1
        disk=64
        trim=none
        setup=0
        services=none
        service-groups=
        removed-apps=
        """)
        #expect(VPhoneMachineTemplateKey.isIdentifier(key.identifier))
        // Bundle series does not affect format-3 identifiers.
        let otherSeries = Self.key(series: "3.9")
        #expect(otherSeries.identifier == key.identifier)
    }

    @Test func `the legacy format 2 identifier remains pinned to its canonical description`() {
        // Computed outside Swift: printf '<canonical description>' | shasum -a 256 | cut -c1-12.
        // Legacy format-2 templates on disk must continue to resolve the same identifier.
        let key = Self.key(formatVersion: 2, series: "2.8")
        #expect(key.canonicalDescription == """
        format=2
        device=iPhone17,3
        ios=27.0/24A435
        cloudos=26.4/23E5207q
        preset=standard
        bootchain=abc
        series=2.8
        disk=64
        trim=none
        setup=0
        services=none
        service-groups=
        removed-apps=
        """)
        #expect(key.identifier == "d56595ee396f")
        #expect(VPhoneMachineTemplateKey.isIdentifier(key.identifier))
    }

    @Test func `equal keys share an identifier whatever order their lists came in`() {
        let a = Self.key(slimming: .init(removedApps: ["com.apple.tv", "com.apple.news"]))
        let b = Self.key(slimming: .init(removedApps: ["com.apple.news", "com.apple.tv", "com.apple.tv"]))
        #expect(a == b)
        #expect(a.identifier == b.identifier)
    }

    @Test func `every field changes the identifier`() {
        let base = Self.key()
        var variants: [VPhoneMachineTemplateKey] = []
        func vary(_ change: (inout VPhoneMachineTemplateKey) -> Void) {
            var copy = base
            change(&copy)
            variants.append(copy)
        }
        vary { $0.formatVersion = 2; $0.bundleSeries = "2.8"; $0.restoreRevision = 0 }
        vary { $0.device = "iPad16,1" }
        vary { $0.iOSVersion = "27.0.1" }
        vary { $0.iOSBuild = "24A446" }
        vary { $0.cloudOSVersion = "26.5" }
        vary { $0.cloudOSBuild = "23F1" }
        vary { $0.patchPreset = "experimental" }
        vary { $0.bootChainPlanDigest = "abd" }
        vary { $0.restoreRevision = 2 }
        vary { $0.diskSizeGB = 128 }
        vary { $0.slimming.trimTier = "standard" }
        vary { $0.slimming.setupBoot = true }
        vary { $0.slimming.serviceProfile = "trimmed" }
        vary { $0.slimming.serviceGroups = ["accounts"] }
        vary { $0.slimming.removedApps = ["com.apple.tv"] }

        let identifiers = Set(variants.map(\.identifier) + [base.identifier])
        #expect(identifiers.count == variants.count + 1)
        for variant in variants {
            #expect(!base.differences(from: variant).isEmpty, "\(variant.canonicalDescription)")
        }
        #expect(base.differences(from: base).isEmpty)
    }

    @Test func `identifier shape`() {
        #expect(VPhoneMachineTemplateKey.isIdentifier("0123456789ab"))
        for bad in ["", "0123456789a", "0123456789abc", "0123456789AB", "0123456789ag", ".templates/x", "../../etc/x"] {
            #expect(!VPhoneMachineTemplateKey.isIdentifier(bad), "\(bad)")
        }
    }

    // MARK: - Plan digest

    @Test func `plan digest ignores order and duplicates and sees parameters`() {
        let digest = VPhoneMachineTemplateKey.planDigest(bootChainPatches: ["b", "a", "a"], parameters: ["k": "v"])
        #expect(digest == "bacbaaea391f4545d0d261fdeffa3b17a4761a5f4ad244db481c50cbc5b61236")
        #expect(digest == VPhoneMachineTemplateKey.planDigest(bootChainPatches: ["a", "b"], parameters: ["k": "v"]))
        #expect(digest != VPhoneMachineTemplateKey.planDigest(bootChainPatches: ["a", "b"], parameters: ["k": "w"]))
        #expect(digest != VPhoneMachineTemplateKey.planDigest(bootChainPatches: ["a"], parameters: ["k": "v"]))
        #expect(digest != VPhoneMachineTemplateKey.planDigest(bootChainPatches: ["a", "b"], parameters: [:]))
        #expect(digest == VPhoneMachineTemplateKey.planDigest(bootChainPatches: ["a", "b"], overrides: [], parameters: ["k": "v"]))
        let withOverride = VPhoneMachineTemplateKey.planDigest(
            bootChainPatches: ["a", "b"],
            overrides: ["block:kernel-foo", "allow:txm-bar"],
            parameters: ["k": "v"],
        )
        #expect(withOverride != digest)
        #expect(withOverride == VPhoneMachineTemplateKey.planDigest(
            bootChainPatches: ["b", "a"],
            overrides: ["allow:txm-bar", "block:kernel-foo", "allow:txm-bar"],
            parameters: ["k": "v"],
        ))
    }

    // MARK: - Bundle version ordering

    @Test func `bundle version comparison orders releases and prereleases without downgrading`() {
        #expect(VPhoneBundleVersion.compare("3.3.3", "3.3.3") == .orderedSame)
        #expect(VPhoneBundleVersion.compare("3.4.0", "3.3.3") == .orderedDescending)
        #expect(VPhoneBundleVersion.compare("3.3.301", "3.3.3") == .orderedDescending)
        #expect(VPhoneBundleVersion.compare("3.3.3", "3.4.0") == .orderedAscending)
        #expect(VPhoneBundleVersion.compare("2.19.0", "3.3.3") == .orderedAscending)
        #expect(VPhoneBundleVersion.compare("3.3.3", "3.3.3-local.ab12cd34") == .orderedDescending)
        #expect(VPhoneBundleVersion.compare("3.3.3-local.ab12cd34", "3.3.3") == .orderedAscending)
        #expect(VPhoneBundleVersion.compare("3.3.3-local.ab12cd34", "3.3.3-local.ab12cd34") == .orderedSame)
        // Different local tags on the same numeric version are incomparable.
        #expect(VPhoneBundleVersion.compare("3.3.3-local.aaaa", "3.3.3-local.bbbb") == nil)
        #expect(VPhoneBundleVersion.compare("3.4.0-local.aaaa", "3.3.3") == .orderedDescending)
        #expect(VPhoneBundleVersion.isNewer("3.4.0", than: "3.3.3"))
        #expect(!VPhoneBundleVersion.isNewer("3.3.3", than: "3.4.0"))
        #expect(!VPhoneBundleVersion.isNewer("3.3.3", than: "3.3.3"))
        #expect(VPhoneBundleVersion.compare("invalid", "3.3.3") == nil)
    }

    // MARK: - Series

    @Test func `bundle series is the first two numbers`() {
        #expect(VPhoneMachineTemplateKey.series(ofBundleVersion: "2.8.0") == "2.8")
        #expect(VPhoneMachineTemplateKey.series(ofBundleVersion: "2.8.1") == "2.8")
        #expect(VPhoneMachineTemplateKey.series(ofBundleVersion: "2.8.0-local.ab12cd34") == "2.8")
        #expect(VPhoneMachineTemplateKey.series(ofBundleVersion: "2.10") == "2.10")
        for bad in ["", "2", "2.", "x.y", "-local.2.8"] {
            #expect(VPhoneMachineTemplateKey.series(ofBundleVersion: bad) == nil, "\(bad)")
        }
    }

    // MARK: - Request

    @Test func `a request conflicts only in the key fields it names differently`() {
        let key = Self.key()
        #expect(VPhoneMachineTemplateRequest().conflicts(with: key).isEmpty)
        #expect(VPhoneMachineTemplateRequest(device: "iPhone17,3", patchPreset: "standard", diskSizeGB: 64)
            .conflicts(with: key).isEmpty)

        let conflicts = VPhoneMachineTemplateRequest(device: "iPad16,1", patchPreset: "experimental", diskSizeGB: 128)
            .conflicts(with: key)
        #expect(conflicts.count == 3)
        #expect(conflicts[0].hasPrefix("--device iPad16,1"))
        #expect(conflicts[1].hasPrefix("--preset experimental"))
        #expect(conflicts[2].hasPrefix("--disk-size 128"))

        let slimmed = VPhoneTemplateSlimmingRequest.defaultSlimming
        #expect(VPhoneMachineTemplateRequest(slimming: .none).conflicts(with: key).isEmpty)
        let slimming = VPhoneMachineTemplateRequest(slimming: slimmed).conflicts(with: key)
        #expect(slimming.count == 1)
        #expect(slimming.first?.contains("slimming switches") == true)
    }

    @Test func `a format 1 key without service groups still reads`() throws {
        // What P2 wrote: no ServiceGroups in the slimming dictionary.
        let plist = """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0"><dict>
        <key>RemovedApps</key><array/><key>ServiceProfile</key><string>none</string>
        <key>SetupBoot</key><false/><key>TrimTier</key><string>none</string>
        </dict></plist>
        """
        let slimming = try PropertyListDecoder().decode(VPhoneMachineTemplateSlimming.self, from: Data(plist.utf8))
        #expect(slimming == .none)
    }

    // MARK: - Coding

    @Test func `a record survives Template plist`() throws {
        let record = VPhoneMachineTemplateRecord(
            key: Self.key(slimming: .init(trimTier: "standard")),
            created: Date(timeIntervalSince1970: 1_800_000_000),
            builtWithBundleVersion: "2.8.0",
            bootChainBundleVersion: "2.8.0-local.ab12cd34",
            sourceMachine: "src",
            frozen: true,
            frozenAt: Date(timeIntervalSince1970: 1_800_000_100),
            steps: .init(snapshotDeleted: true, trimTier: "standard"),
        )
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .xml
        let data = try encoder.encode(record)
        #expect(try PropertyListDecoder().decode(VPhoneMachineTemplateRecord.self, from: data) == record)
        #expect(record.identifier == record.key.identifier)
        let text = String(decoding: data, as: UTF8.self)
        for field in ["Identifier", "Key", "Frozen", "Steps", "SnapshotDeleted", "TrimTier", "BootChainPlanDigest"] {
            #expect(text.contains("<key>\(field)</key>"), "\(field)")
        }
    }

    // MARK: - Expected identifier (adopt --expect)

    @Test func `the expected identifier passes, in either case`() {
        let key = Self.key(slimming: VPhoneTemplateSlimmingRequest.defaultSlimming)
        #expect(key.mismatch(expecting: key.identifier) == nil)
        #expect(key.mismatch(expecting: key.identifier.uppercased()) == nil)
    }

    @Test func `an app the setup boot left behind is named as the difference`() throws {
        // B1: find keyed the request by ten removed apps; the setup boot left
        // Find My, so the machine's records give nine.
        let requested = Self.key(slimming: VPhoneTemplateSlimmingRequest.defaultSlimming)
        var adopted = requested
        adopted.slimming.removedApps.removeAll { $0 == "com.apple.findmy" }
        let mismatch = try #require(adopted.mismatch(expecting: requested.identifier))
        #expect(mismatch.identifier == adopted.identifier)
        #expect(mismatch.expected == requested.identifier)
        #expect(mismatch.expectedKey == requested)
        #expect(mismatch.differences == ["removed apps: expected com.apple.findmy removed too, the machine still has it"])
        #expect(mismatch.description.contains(adopted.identifier))
        #expect(mismatch.description.contains(requested.identifier))
        #expect(mismatch.description.contains("com.apple.findmy"))
    }

    @Test func `other slimming differences are recovered and named`() throws {
        let requested = Self.key(slimming: VPhoneMachineTemplateSlimming(
            trimTier: VPhoneTemplateSlimmingRequest.defaultTrimTier,
            setupBoot: true,
            serviceProfile: "trimmed",
            serviceGroups: ["accounts"],
            removedApps: ["com.apple.news", "com.apple.tv"],
        ))
        let adopted = Self.key(slimming: VPhoneMachineTemplateSlimming(
            trimTier: "none",
            setupBoot: true,
            serviceProfile: "none",
            removedApps: ["com.apple.news", "com.apple.Home"],
        ))
        let mismatch = try #require(adopted.mismatch(expecting: requested.identifier))
        #expect(mismatch.expectedKey == requested)
        #expect(mismatch.differences.contains("trim tier: \(VPhoneTemplateSlimmingRequest.defaultTrimTier) → none"))
        #expect(mismatch.differences.contains("service profile: trimmed → none"))
        #expect(mismatch.differences.contains("service groups: accounts → none"))
        #expect(mismatch.differences.contains("removed apps: expected com.apple.tv removed too, the machine still has it"))
        #expect(mismatch.differences.contains("removed apps: the machine also lacks com.apple.Home, which was not expected"))
    }

    @Test func `a known key outside slimming is named, an unknown one is described`() throws {
        let adopted = Self.key(restoreRevision: 2)
        let elsewhere = Self.key(restoreRevision: 1, disk: 128)
        let known = try #require(adopted.mismatch(expecting: elsewhere.identifier, known: [Self.key(device: "iPad16,1"), elsewhere]))
        #expect(known.expectedKey == elsewhere)
        #expect(known.differences == ["restore revision: 1 → 2", "disk size: 128 GB → 64 GB"])

        // Not in the library and not a slimming variant: the hash cannot be
        // undone, so the machine's own key is spelled out to compare.
        let unknown = try #require(adopted.mismatch(expecting: elsewhere.identifier))
        #expect(unknown.expectedKey == nil)
        #expect(unknown.differences.isEmpty)
        #expect(unknown.description.contains("is not known here"))
        #expect(unknown.description.contains("restore=2"))
        #expect(unknown.description.contains("removed-apps="))
    }
}
