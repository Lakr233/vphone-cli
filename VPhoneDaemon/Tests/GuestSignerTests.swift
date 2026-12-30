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

        func sign(_ url: URL, identifier: String?) {
            let err: UnsafeMutablePointer<CChar>?
            if let identifier {
                err = url.path.withCString { path in
                    identifier.withCString { id in
                        vpGuestSignBinary(path, nil, nil, id)
                    }
                }
            } else {
                err = url.path.withCString { path in
                    vpGuestSignBinary(path, nil, nil, nil)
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

        func verifySignature(_ url: URL) throws {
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

        try verifySignature(demo)
        print("ok   codesign verifies the default guest signature")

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

        // 4. The installer's second pass signs framework binaries without an explicit identifier.
        let dylib = fixture.deletingLastPathComponent().appendingPathComponent("hello-dylib")
        let framework = tempDir.appendingPathComponent("ExampleKit")
        try fm.copyItem(at: dylib, to: framework)
        let frameworkID = "com.example.ExampleKit"
        _ = try VPhoneSigner.sign(fileAt: framework, options: .init(identifier: frameworkID, style: .ldid))
        sign(framework, identifier: nil)
        let signedID = try VPhoneSigner.identifier(ofFileAt: framework)
        expect(signedID == frameworkID, "expected framework signing to preserve \(frameworkID)")
        try verifySignature(framework)
        print("ok   codesign verifies the re-signed framework binary with its original identifier")
    }
}
