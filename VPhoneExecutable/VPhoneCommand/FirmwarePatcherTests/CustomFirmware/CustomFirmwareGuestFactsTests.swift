@testable import FirmwarePatcher
import Foundation
import Testing
import VPhoneCoreKit
import VPhonePatchKit

/// What decides whether a guest gets a family's patch, now that no release does.
@Suite("Guest facts for the family patches")
struct CustomFirmwareGuestFactsTests {
    private static func withSystem(
        _ apps: [(folder: String, info: [String: Any]?, executable: String?)], _ body: (VPhoneConfinedDirectory) throws -> Void,
    ) throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("vphone-guest-facts-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        for app in apps {
            let bundle = root.appendingPathComponent("Applications/\(app.folder)")
            try FileManager.default.createDirectory(at: bundle, withIntermediateDirectories: true)
            if let info = app.info {
                try PropertyListSerialization.data(fromPropertyList: info, format: .binary, options: 0)
                    .write(to: bundle.appendingPathComponent("Info.plist"))
            }
            if let executable = app.executable {
                try Data("code".utf8).write(to: bundle.appendingPathComponent(executable))
            }
        }
        try body(VPhoneConfinedDirectory(root: root.path))
    }

    private static func info(_ identifier: String, executable: String?) -> [String: Any] {
        var info = ["CFBundleIdentifier": identifier]
        info["CFBundleExecutable"] = executable
        return info
    }

    @Test
    func `an app is found by its bundle identifier, whatever its folder is called`() throws {
        let siri = CustomFirmwareGuestApplication.siri
        for name in ["Siri AI", "Campo", "Another Name"] {
            try Self.withSystem([
                ("Other.app", Self.info("com.apple.other", executable: "Other"), "Other"),
                ("NoInfo.app", nil, nil),
                ("\(name).app", Self.info(siri, executable: name), name),
            ]) { system in
                let app = try #require(try CustomFirmwareGuestApplication.find(bundleIdentifier: siri, in: system))
                #expect(app.bundle == "Applications/\(name).app")
                #expect(app.executable == "Applications/\(name).app/\(name)")
            }
        }
    }

    @Test
    func `no app, two apps or one without its program are told apart`() throws {
        let siri = CustomFirmwareGuestApplication.siri
        try Self.withSystem([]) { try #expect(CustomFirmwareGuestApplication.find(bundleIdentifier: siri, in: $0) == nil) }
        try Self.withSystem([("Other.app", Self.info("com.apple.other", executable: "Other"), "Other")]) {
            try #expect(CustomFirmwareGuestApplication.find(bundleIdentifier: siri, in: $0) == nil)
        }
        let app = Self.info(siri, executable: "Siri")
        try Self.withSystem([("A.app", app, "Siri"), ("B.app", app, "Siri")]) { system in
            #expect(throws: PatcherError.self) { try CustomFirmwareGuestApplication.find(bundleIdentifier: siri, in: system) }
        }
        for (executable, file) in [("Siri", nil), (nil, "Siri"), ("../Siri", "Siri")] as [(String?, String?)] {
            try Self.withSystem([("A.app", Self.info(siri, executable: executable), file)]) { system in
                #expect(throws: PatcherError.self) { try CustomFirmwareGuestApplication.find(bundleIdentifier: siri, in: system) }
            }
        }
    }

    @Test
    func `each HomeView shell feature asks the cache for the names it hooks`() throws {
        #expect(Set(CustomFirmwareHomeViewShell.names.keys) == [
            FirmwareGuestSystemPatchSet.homeViewNetwork, FirmwareGuestSystemPatchSet.homeViewWidgetFallback,
            FirmwareGuestSystemPatchSet.homeViewHomeGesture,
        ])
        func missed(_ feature: String, _ cache: SyntheticDyldCache) throws -> Set<String> {
            try cache.withDirectory {
                try Set(CustomFirmwareHomeViewShell.unsupported([feature], in: DyldSharedCacheChunkSet(directory: $0)).keys)
            }
        }
        for (feature, names) in CustomFirmwareHomeViewShell.names {
            #expect(try missed(feature, .init(images: [.init(installName: "/usr/lib/libshell.dylib", strings: names)])).isEmpty)
            // A longer string that ends or starts with the name is another name.
            let last = try #require(names.last)
            for replacement in [[], ["x" + last], [last + "x"]] {
                let strings = names.dropLast() + replacement
                let cache = SyntheticDyldCache(images: [.init(installName: "/usr/lib/libshell.dylib", strings: Array(strings))])
                #expect(try missed(feature, cache) == [feature])
            }
        }
    }

    /// 24V690 has eight of the names only in a read-only mapping of another
    /// subcache, which a search beside the code did not see.
    @Test(arguments: [1, 3, 5])
    func `the names count in every mapping of every subcache`(protection: Int) throws {
        let features = Set(CustomFirmwareHomeViewShell.names.keys)
        let names = CustomFirmwareHomeViewShell.names.values.flatMap(\.self)
        let code = SyntheticDyldCache.Image(installName: "/usr/lib/libshell.dylib", strings: ["CWFInterface"])
        try SyntheticDyldCache(images: [code], names: names, namesProtection: protection).withDirectory { directory in
            let missed = try CustomFirmwareHomeViewShell.unsupported(features, in: DyldSharedCacheChunkSet(directory: directory))
            #expect(missed.isEmpty, "\(missed)")
        }
        // One name less leaves out the feature that hooks it, and says which.
        let network = FirmwareGuestSystemPatchSet.homeViewNetwork
        for name in ["setEventID:", "setEventHandler:"] {
            try SyntheticDyldCache(
                images: [code], names: names.filter { $0 != name }, namesProtection: protection,
            ).withDirectory { directory in
                let missed = try CustomFirmwareHomeViewShell.unsupported(features, in: DyldSharedCacheChunkSet(directory: directory))
                #expect(Set(missed.keys) == [network])
                #expect(missed[network]?.description.contains("hooks \(name), which") == true)
            }
        }
    }

    @Test
    func `a BreadBoard the library does not fit keeps its lookups`() throws {
        let features = Set(CustomFirmwareHomeViewShell.names.keys)
        var steps: [Set<String>] = [], settled: [Set<String>] = []
        let whole = try CustomFirmwareHomeViewShell.compose(features, prior: [], settle: { settled.append($0) }) {
            steps.append($0)
        }
        #expect(whole == nil)
        #expect(steps == [features] && settled == [features])

        (steps, settled) = ([], [])
        let alone = try CustomFirmwareHomeViewShell.compose(features, prior: features, settle: { settled.append($0) }) { library in
            steps.append(library)
            guard !library.isEmpty else { return }
            var other = HomeViewHeaderTests.executable()
            other[32] = 0x26 // LC_FUNCTION_STARTS, so there is no command to reuse
            try CustomFirmwareInjectDylib.prepareHomeViewHeader(&other)
        }
        #expect("\(try #require(alone))".contains("no empty data-in-code command"))
        #expect(steps == [features, []] && settled == [[]])

        // Its files could not be completed: the program is written again without.
        (steps, settled) = ([], [])
        let incomplete = try CustomFirmwareHomeViewShell.compose(features, prior: [], settle: { kept in
            settled.append(kept)
            if !kept.isEmpty { throw PatcherError.fileNotFound("policy") }
        }) { steps.append($0) }
        #expect(incomplete != nil)
        #expect(steps == [features, []] && settled == [features, []])

        (steps, settled) = ([], [])
        let off = try CustomFirmwareHomeViewShell.compose([], prior: features, settle: { settled.append($0) }) { steps.append($0) }
        #expect(off == nil)
        #expect(steps == [[]] && settled == [[]])
    }

    /// The program on disk is the one from before the install then: a new guest
    /// keeps none of the files, an older one those of the features it had.
    @Test
    func `a BreadBoard that cannot be written keeps only what it had`() throws {
        struct Unreadable: Error {}
        struct Full: Error {}
        let features = Set(CustomFirmwareHomeViewShell.names.keys)
        for prior in [[], [FirmwareGuestSystemPatchSet.homeViewNetwork], features] {
            var settled: [Set<String>] = []
            #expect(throws: Unreadable.self) {
                _ = try CustomFirmwareHomeViewShell.compose(features, prior: prior, settle: { settled.append($0) }) { _ in
                    throw Unreadable()
                }
            }
            #expect(settled == [prior])
        }
        // Files that could not be taken back are named beside the cause.
        let error = #expect(throws: PatcherError.self) {
            _ = try CustomFirmwareHomeViewShell.compose([], prior: [], settle: { _ in throw Full() }) { _ in throw Unreadable() }
        }
        #expect(error?.description.contains("Unreadable") == true && error?.description.contains("Full") == true)
    }
}
