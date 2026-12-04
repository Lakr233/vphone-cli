import Testing
@testable import VPhoneCoreKit

struct VPhoneBluetoothFlagsTests {
    private func resolve(_ hw: Bool = false, _ noHw: Bool = false, _ cap: Bool = false, _ noCap: Bool = false) throws -> (hardware: Bool?, capture: Bool?) {
        try VPhoneBluetoothFlags.resolve(hardware: hw, noHardware: noHw, capture: cap, noCapture: noCap)
    }

    @Test func `no flags resolve to nil`() throws {
        let r = try resolve()
        #expect(r.hardware == nil)
        #expect(r.capture == nil)
    }

    @Test func `hardware flags alone`() throws {
        #expect(try resolve(true).hardware == true)
        #expect(try resolve(true).capture == nil)
        #expect(try resolve(false, true).hardware == false)
    }

    @Test func `capture flags alone`() throws {
        #expect(try resolve(false, false, true).capture == true)
        #expect(try resolve(false, false, true).hardware == nil)
        #expect(try resolve(false, false, false, true).capture == false)
    }

    @Test func `both hardware flags are refused with exact text`() {
        #expect(throws: VPhoneBluetoothFlags.Conflict(description: "--hardware-bluetooth and --no-hardware-bluetooth cannot be combined.")) {
            try resolve(true, true)
        }
    }

    @Test func `both capture flags are refused with exact text`() {
        #expect(throws: VPhoneBluetoothFlags.Conflict(description: "--bluetooth-capture and --no-bluetooth-capture cannot be combined.")) {
            try resolve(false, false, true, true)
        }
    }
}
