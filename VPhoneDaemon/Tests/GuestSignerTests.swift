import Darwin
import Foundation
import VPhoneSign

@main
struct GuestSignerTests {
    static func main() throws {
        guard CommandLine.arguments.count == 2 else {
            fputs("usage: guest-signer-tests <hello-arm64-fixture>\n", stderr)
            exit(2)
        }

        let fixture = URL(fileURLWithPath: CommandLine.arguments[1])
        let fm = FileManager.default
        let tempDir = fm.temporaryDirectory.appendingPathComponent("guest-signer-tests-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempDir) }

        func copyFixture(named name: String) throws -> URL {
            let destination = tempDir.appendingPathComponent(name)
            try fm.copyItem(at: fixture, to: destination)
            return destination
        }

        func sign(_ url: URL, identifier: String?, appleAdHoc: Bool = false) {
            let err: UnsafeMutablePointer<CChar>?
            if let identifier {
                err = url.path.withCString { path in
                    identifier.withCString { id in
                        vpGuestSignBinary(path, nil, nil, id, appleAdHoc)
                    }
                }
            } else {
                err = url.path.withCString { path in
                    vpGuestSignBinary(path, nil, nil, nil, appleAdHoc)
                }
            }
            if let err {
                let message = String(cString: err)
                free(err)
                fail("vpGuestSignBinary(\(url.lastPathComponent), identifier: \(identifier ?? "nil")) failed: \(message)")
            }
        }

        func expect(_ condition: @autoclosure () -> Bool, _ message: String) {
            if !condition() { fail(message) }
        }

        func fail(_ message: String) -> Never {
            fputs("FAIL: \(message)\n", stderr)
            exit(1)
        }

        func verifySignature(_ url: URL, appleAdHoc: Bool) throws {
            let slices = try VPhoneSignBlobs(fileAt: url).slices
            expect(!slices.isEmpty, "missing slices for \(url.lastPathComponent)")
            for slice in slices {
                guard let directory = slice[0], directory.count >= 16 else { fail("missing CodeDirectory") }
                let flags = directory.withUnsafeBytes {
                    UInt32(bigEndian: $0.loadUnaligned(fromByteOffset: 12, as: UInt32.self))
                }
                expect(flags == (appleAdHoc ? 2 : 0), "unexpected flags for \(url.lastPathComponent)")
                expect(appleAdHoc ? slice[0x10000]?.count == 8 : slice[0x10000] == nil, "unexpected CMS slot")
            }
            guard appleAdHoc else { return }
            let verify = Process()
            verify.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
            verify.arguments = ["--verify", "--strict", url.path]
            try verify.run()
            verify.waitUntilExit()
            expect(verify.terminationStatus == 0, "codesign verification failed for \(url.lastPathComponent)")
        }

        // 1. Explicit identifier is written to CodeDirectory instead of executable basename.
        let demo = try copyFixture(named: "DemoExec")
        sign(demo, identifier: "com.example.demo")
        let demoID = try VPhoneSigner.identifier(ofFileAt: demo)
        expect(demoID == "com.example.demo", "expected explicit identifier com.example.demo, got \(demoID ?? "nil")")
        print("ok   explicit identifier is written to CodeDirectory")

        try verifySignature(demo, appleAdHoc: false)

        // 2. Passing nil or empty string preserves an existing CodeDirectory identifier.
        let helper = try copyFixture(named: "HelperExec")
        sign(helper, identifier: "com.example.existing")
        sign(helper, identifier: nil)
        let helperAfterNil = try VPhoneSigner.identifier(ofFileAt: helper)
        expect(helperAfterNil == "com.example.existing", "expected nil identifier to preserve com.example.existing, got \(helperAfterNil ?? "nil")")
        sign(helper, identifier: "")
        let helperAfterEmpty = try VPhoneSigner.identifier(ofFileAt: helper)
        expect(helperAfterEmpty == "com.example.existing", "expected empty identifier to preserve com.example.existing, got \(helperAfterEmpty ?? "nil")")
        print("ok   nil and empty identifiers preserve an existing identifier")

        // 3. Unsigned binary with no identifier falls back to executable basename.
        let plain = try copyFixture(named: "PlainHelper")
        let strip = Process()
        strip.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
        strip.arguments = ["--remove-signature", plain.path]
        try strip.run()
        strip.waitUntilExit()
        expect(strip.terminationStatus == 0, "codesign --remove-signature failed with \(strip.terminationStatus)")
        let beforePlainID = try VPhoneSigner.identifier(ofFileAt: plain)
        expect(beforePlainID == nil, "expected PlainHelper to start unsigned, got \(beforePlainID ?? "nil")")
        sign(plain, identifier: nil)
        let plainID = try VPhoneSigner.identifier(ofFileAt: plain)
        expect(plainID == "PlainHelper", "expected unsigned fallback PlainHelper, got \(plainID ?? "nil")")
        print("ok   unsigned binary falls back to executable basename")

        // 4. Only a web extension in PlugIns should select Apple ad hoc signing.
        let plugins = tempDir.appendingPathComponent("PlugIns")
        func hasWebExtension() -> Bool {
            tempDir.path.withCString { vpHasSafariWebExtension($0) }
        }
        func addPlugin(_ name: String, point: String, format: PropertyListSerialization.PropertyListFormat) throws {
            let bundle = plugins.appendingPathComponent(name)
            try fm.createDirectory(at: bundle, withIntermediateDirectories: true)
            let info = ["NSExtension": ["NSExtensionPointIdentifier": point]]
            let data = try PropertyListSerialization.data(fromPropertyList: info, format: format, options: 0)
            try data.write(to: bundle.appendingPathComponent("Info.plist"))
        }
        expect(!hasWebExtension(), "app without PlugIns should keep the default style")
        let webPoint = "com.apple.Safari.web-extension"
        try addPlugin("Ignored.bundle", point: webPoint, format: .xml)
        try addPlugin("Blocker.appex", point: "com.apple.Safari.content-blocker", format: .binary)
        try addPlugin("Share.appex", point: "com.apple.share-services", format: .xml)
        let ordinary = hasWebExtension()
        expect(!ordinary, "non-web extensions must keep the default style")

        // The second pass signs framework binaries without an explicit identifier.
        let dylib = fixture.deletingLastPathComponent().appendingPathComponent("hello-dylib")
        let framework = tempDir.appendingPathComponent("ExampleKit")
        try fm.copyItem(at: dylib, to: framework)
        let frameworkID = "com.example.ExampleKit"
        _ = try VPhoneSigner.sign(fileAt: framework, options: .init(identifier: frameworkID, style: .ldid))
        sign(framework, identifier: nil, appleAdHoc: ordinary)
        try verifySignature(framework, appleAdHoc: false)

        try addPlugin("Web.appex", point: webPoint, format: .binary)
        let safari = hasWebExtension()
        expect(safari, "missed Safari web extension in a mixed bundle")
        let web = try copyFixture(named: "WebExec")
        sign(demo, identifier: "com.example.demo", appleAdHoc: safari)
        sign(web, identifier: "com.example.demo.web", appleAdHoc: safari)
        sign(framework, identifier: nil, appleAdHoc: safari)
        for file in [demo, web, framework] {
            try verifySignature(file, appleAdHoc: true)
        }
        let signedID = try VPhoneSigner.identifier(ofFileAt: framework)
        expect(signedID == frameworkID, "expected framework signing to preserve \(frameworkID)")
        try addPlugin("Web.appex", point: webPoint, format: .xml)
        expect(hasWebExtension(), "missed XML web extension declaration")
        print("ok   only Safari web extension hosts and their embedded code use Apple ad hoc signatures")
    }
}
