import Foundation
@testable import VPhoneCoreKit

// MARK: - ROM fixture

extension VPhoneResources {
    /// The bytes of the OpenAVB stand-in: any image with OpenAVB's console
    /// prefix is OpenAVB.
    static let openAVBStandIn = Data("OpenAVB stand-in....OpenBootROM: SEP bootstrap complete\n".utf8)
    /// The bytes of the OpenSEP stand-in: any image without Apple's version
    /// string is OpenSEP.
    static let openSEPStandIn = Data("OpenSEP stand-in\n".utf8)

    /// A resources folder under `root` with small stand-ins for the bundle's
    /// OpenAVB and OpenSEP, for tests that create machines. A test process
    /// does not run from a bundle, so `VPhoneResources.resolve()` finds no ROM.
    static func romFixture(in root: URL) throws -> VPhoneResources {
        let base = root.appendingPathComponent("Resources", isDirectory: true)
        let fm = FileManager.default
        try fm.createDirectory(at: base.appendingPathComponent("OpenAVB"), withIntermediateDirectories: true)
        try fm.createDirectory(at: base.appendingPathComponent("OpenSEP"), withIntermediateDirectories: true)
        try openAVBStandIn.write(to: base.appendingPathComponent("OpenAVB/OpenAVB.bin"))
        try openSEPStandIn.write(to: base.appendingPathComponent("OpenSEP/OpenSEP.bin"))
        return VPhoneResources(base: base)
    }
}
