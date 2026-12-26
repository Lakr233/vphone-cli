import Foundation

nonisolated(unsafe) var failures = 0
nonisolated(unsafe) var checks = 0

func expect(_ condition: Bool, _ message: @autoclosure () -> String, line: Int = #line) {
    checks += 1
    if !condition {
        failures += 1
        print("FAIL line \(line): \(message())")
    }
}

func expectEqual<T: Equatable>(_ actual: T, _ expected: T, _ message: String = "", line: Int = #line) {
    expect(actual == expected, "\(message) expected \(expected), got \(actual)", line: line)
}

func caughtCode(_ body: () throws -> Void) -> String? {
    do {
        try body()
        return nil
    } catch let error as GuestAPIError {
        return error.code
    } catch {
        return nil
    }
}

struct Fixture {
    let root: URL
    let library: String
    let marker: String

    init() throws {
        root = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("ssl-killswitch-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        library = root.appendingPathComponent("usr/lib/libsslbypass.dylib").path
        marker = root.appendingPathComponent("var/db/vphone/ssl-bypass.plist").path
    }

    func installLibrary() throws {
        let parent = URL(fileURLWithPath: library).deletingLastPathComponent()
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        try Data("fixture dylib".utf8).write(to: URL(fileURLWithPath: library))
    }

    func remove() { try? FileManager.default.removeItem(at: root) }
}

func noRespring() -> [String: Any] {
    ["error": "unexpected respring"]
}

func statusReportsCapabilityAndStoredState() throws {
    let fixture = try Fixture()
    defer { fixture.remove() }
    var status = GuestSSLKillswitch.status(libraryPath: fixture.library, markerPath: fixture.marker)
    expectEqual(status["present"] as? Bool, false, "a missing dylib is unavailable")
    expectEqual(status["controllable"] as? Bool, true, "this daemon exposes the setter")
    expectEqual(status["enabled"] as? Bool, false, "a missing marker fails closed")

    try fixture.installLibrary()
    try FileManager.default.createDirectory(at: URL(fileURLWithPath: fixture.marker).deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data("not a plist".utf8).write(to: URL(fileURLWithPath: fixture.marker))
    status = GuestSSLKillswitch.status(libraryPath: fixture.library, markerPath: fixture.marker)
    expectEqual(status["present"] as? Bool, true, "the installed dylib is reported")
    expectEqual(status["enabled"] as? Bool, false, "a malformed marker fails closed")

    let enabled = try PropertyListSerialization.data(fromPropertyList: ["Enabled": true], format: .xml, options: 0)
    try enabled.write(to: URL(fileURLWithPath: fixture.marker))
    status = GuestSSLKillswitch.status(libraryPath: fixture.library, markerPath: fixture.marker)
    expectEqual(status["enabled"] as? Bool, true, "the stored enabled state is read")
}

func setValidatesInputAndAvailability() throws {
    let fixture = try Fixture()
    defer { fixture.remove() }
    expectEqual(caughtCode {
        _ = try GuestSSLKillswitch.set([:], libraryPath: fixture.library, markerPath: fixture.marker, respring: noRespring)
    }, "invalid_param", "enabled is required")
    expectEqual(caughtCode {
        _ = try GuestSSLKillswitch.set(["enabled": 1], libraryPath: fixture.library, markerPath: fixture.marker, respring: noRespring)
    }, "invalid_param", "a number is not a JSON boolean")
    expectEqual(caughtCode {
        _ = try GuestSSLKillswitch.set(["enabled": "yes"], libraryPath: fixture.library, markerPath: fixture.marker, respring: noRespring)
    }, "invalid_param", "a string is not a boolean")
    expectEqual(caughtCode {
        _ = try GuestSSLKillswitch.set(["enabled": true], libraryPath: fixture.library, markerPath: fixture.marker, respring: noRespring)
    }, "unavailable", "a missing dylib cannot be enabled")
    expect(!FileManager.default.fileExists(atPath: fixture.marker), "a refused change writes no marker")
}

func setPersistsAndRespringsOnlyOnChange() throws {
    let fixture = try Fixture()
    defer { fixture.remove() }
    try fixture.installLibrary()
    var respringCount = 0
    let respring = {
        respringCount += 1
        return ["method": "fixture"]
    }

    let enabled = try GuestSSLKillswitch.set(["enabled": true], libraryPath: fixture.library, markerPath: fixture.marker, respring: respring)
    expectEqual(enabled["present"] as? Bool, true)
    expectEqual(enabled["controllable"] as? Bool, true)
    expectEqual(enabled["enabled"] as? Bool, true)
    expectEqual(enabled["changed"] as? Bool, true)
    expectEqual(enabled["respring"] as? [String: String], ["method": "fixture"])
    expectEqual(respringCount, 1, "the first enablement restarts app processes")
    let attributes = try FileManager.default.attributesOfItem(atPath: fixture.marker)
    expectEqual(attributes[.posixPermissions] as? Int, 0o644, "injected apps can read the marker")
    expectEqual(GuestSSLKillswitch.status(libraryPath: fixture.library, markerPath: fixture.marker)["enabled"] as? Bool, true)

    let unchanged = try GuestSSLKillswitch.set(["enabled": true], libraryPath: fixture.library, markerPath: fixture.marker, respring: respring)
    expectEqual(unchanged["changed"] as? Bool, false)
    expect(unchanged["respring"] == nil, "an unchanged setting does not respring")
    expectEqual(respringCount, 1)

    let disabled = try GuestSSLKillswitch.set(["enabled": false], libraryPath: fixture.library, markerPath: fixture.marker, respring: respring)
    expectEqual(disabled["enabled"] as? Bool, false)
    expectEqual(disabled["changed"] as? Bool, true)
    expectEqual(respringCount, 2, "disabling also restarts app processes")
    expectEqual(GuestSSLKillswitch.status(libraryPath: fixture.library, markerPath: fixture.marker)["enabled"] as? Bool, false)
}

func setReturnsRespringFailureWithTheSavedState() throws {
    let fixture = try Fixture()
    defer { fixture.remove() }
    try fixture.installLibrary()
    let result = try GuestSSLKillswitch.set(["enabled": true], libraryPath: fixture.library, markerPath: fixture.marker) {
        ["error": "SpringBoard did not restart"]
    }
    expectEqual(result["enabled"] as? Bool, true, "the saved state is not hidden")
    expectEqual((result["respring"] as? [String: Any])?["error"] as? String, "SpringBoard did not restart")
}

@main
enum SSLKillswitchTests {
    static func main() {
        do {
            try statusReportsCapabilityAndStoredState()
            try setValidatesInputAndAvailability()
            try setPersistsAndRespringsOnlyOnChange()
            try setReturnsRespringFailureWithTheSavedState()
        } catch {
            expect(false, "test threw \(error)")
        }
        print("\(checks) checks, \(failures) failures")
        exit(failures == 0 ? 0 : 1)
    }
}
