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
        for (feature, names) in CustomFirmwareHomeViewShell.names {
            try SyntheticDyldCache(images: [.init(installName: "/usr/lib/libshell.dylib", strings: names)]).withDirectory {
                try CustomFirmwareHomeViewShell.require(feature, in: DyldSharedCacheChunkSet(directory: $0))
            }
            // A longer string that ends or starts with the name is another name.
            let last = try #require(names.last)
            for replacement in [[], ["x" + last], [last + "x"]] {
                let strings = names.dropLast() + replacement
                try SyntheticDyldCache(images: [.init(installName: "/usr/lib/libshell.dylib", strings: Array(strings))]).withDirectory { directory in
                    let chunks = try DyldSharedCacheChunkSet(directory: directory)
                    #expect(throws: PatcherError.self) { try CustomFirmwareHomeViewShell.require(feature, in: chunks) }
                }
            }
        }
    }
}
