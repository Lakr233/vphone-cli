@testable import FirmwarePatcher
import Foundation
import Testing

struct VerboseCustomFirmwareDebug {
    @Test(.enabled(if: PatchInput.has("raw_payloads/kernelcache.bin"), PatchInput.missing))
    func `debug failing patches`() throws {
        let data = try Data(contentsOf: PatchInput.directory.appendingPathComponent("raw_payloads/kernelcache.bin"))
        let patcher = KernelCustomFirmwarePatcher(data: data, verbose: true)

        // Initialize patcher state (same as findAll() but without running patches)
        patcher.parseMachO()
        patcher.buildADRPIndex()
        patcher.buildBLIndex()
        patcher.buildSymbolTable()
        patcher.findPanic()

        print("=== HOOK CRED LABEL ===")
        let r1 = patcher.patchHookCredLabelUpdateExecve()
        print("Result: \(r1)")

        print("\n=== TASK CONVERSION ===")
        let r2 = patcher.patchTaskConversionEvalInternal()
        print("Result: \(r2)")

        print("\n=== BSD INIT AUTH ===")
        let r3 = patcher.patchBsdInitAuth()
        print("Result: \(r3)")

        print("\n=== IOUC MACF ===")
        let r4 = patcher.patchIoucFailedMacf()
        print("Result: \(r4)")
    }
}
