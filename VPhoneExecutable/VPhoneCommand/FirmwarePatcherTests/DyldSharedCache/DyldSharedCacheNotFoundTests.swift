// DyldSharedCacheNotFoundTests.swift — What the shared cache finders say when their target is not there.
//
// "The symbol is absent" has two causes: a userland that never had the code,
// and a release that renamed it. The finders took the second for the first and
// reported success, so a guest booted without a patch that the install had
// listed as applied. Each finder must now name a fact for the first and throw
// for the second.

@testable import FirmwarePatcher
import Foundation
import Testing
import VPhonePatchKit

struct DyldSharedCacheNotFoundTests {
    private static let bystander = SyntheticDyldCache.Image(
        installName: "/usr/lib/libSystem.B.dylib", strings: ["a string of no interest"],
        functions: [("_unrelated", ARM64.retab)],
    )

    private static func cache(_ installName: String, strings: [String] = []) -> SyntheticDyldCache {
        SyntheticDyldCache(images: [bystander, .init(installName: installName, strings: strings)])
    }

    private static func isMiss(_ error: any Error) -> Bool {
        guard case PatcherError.patchSiteNotFound = error else { return false }
        return FirmwarePatchMiss.reason(for: error).hasPrefix("the finder did not match")
    }

    private static func fact(_ outcome: FirmwareGuestPatchOutcome) -> String? {
        guard case let .notNeeded(fact) = outcome else { return nil }
        return fact
    }

    // MARK: - Lockdown Mode

    @Test
    func `A renamed Lockdown Mode block is a miss while something reads its sysctl`() throws {
        let sysctl = DyldSharedCacheLockdownModePatcher.sysctl
        try Self.cache("/usr/lib/system/libsystem_darwin.dylib", strings: [sysctl]).withDirectory { directory in
            #expect { try DyldSharedCacheLockdownModePatcher.patch(chunksDirectory: directory, log: nil) }
                throws: { Self.isMiss($0) }
        }
    }

    @Test
    func `A userland that never reads the Lockdown Mode sysctl needs no patch`() throws {
        // HomePod and visionOS 27.3.1 have the function without the block, and
        // name only the older sysctl.
        try Self.cache("/usr/lib/dyld", strings: ["security.mac.lockdown_mode_state"]).withDirectory { directory in
            let outcome = try DyldSharedCacheLockdownModePatcher.patch(chunksDirectory: directory, log: nil)
            #expect(Self.fact(outcome.guestOutcome)?.contains(DyldSharedCacheLockdownModePatcher.sysctl) == true)
        }
    }

    // MARK: - lsd

    @Test
    func `A renamed registration check is a miss while its entitlement is asked for`() throws {
        try Self.cache("/System/Library/Frameworks/CoreServices.framework/CoreServices", strings: [
            "com.apple.private.coreservices.lsaw", DyldSharedCacheLSDEmbeddedRegPatcher.entitlement,
        ]).withDirectory { directory in
            #expect { try DyldSharedCacheLSDEmbeddedRegPatcher.patch(chunksDirectory: directory, log: nil) }
                throws: { Self.isMiss($0) }
        }
    }

    @Test
    func `A LaunchServices without the registration check needs no patch`() throws {
        try Self.cache("/System/Library/Frameworks/CoreServices.framework/CoreServices").withDirectory { directory in
            let report = try DyldSharedCacheLSDEmbeddedRegPatcher.patch(chunksDirectory: directory, log: nil)
            #expect(Self.fact(report.guestOutcome)?.contains(DyldSharedCacheLSDEmbeddedRegPatcher.entitlement) == true)
        }
    }

    // MARK: - XPC

    /// The function is there on every release; only the assertion makes it
    /// abort.
    private static func libxpc(symbol: String, asserts: Bool) -> SyntheticDyldCache {
        SyntheticDyldCache(images: [bystander, .init(
            installName: "/usr/lib/system/libxpc.dylib",
            strings: asserts ? [
                "assertion failure: \"\(DyldSharedCacheXPCLWCRPatcher.assertion)\" -> %llu",
            ] : ["LWCR invalid: %s"],
            functions: [(symbol, ARM64.pacibsp + ARM64.nop + ARM64.retab)],
        )])
    }

    @Test(arguments: [DyldSharedCacheXPCLWCRPatcher.symbol, "__xpc_token_matches_lwcr"])
    func `An asserting libxpc without the known matcher is a miss`(symbol: String) throws {
        try Self.libxpc(symbol: symbol, asserts: true).withDirectory { directory in
            #expect { try DyldSharedCacheXPCLWCRPatcher.apply(chunksDirectory: directory, log: nil) }
                throws: { Self.isMiss($0) }
        }
    }

    @Test(arguments: [DyldSharedCacheXPCLWCRPatcher.symbol, "__xpc_token_matches_lwcr"])
    func `A libxpc that does not assert needs no patch`(symbol: String) throws {
        try Self.libxpc(symbol: symbol, asserts: false).withDirectory { directory in
            let outcome = try DyldSharedCacheXPCLWCRPatcher.apply(chunksDirectory: directory, log: nil)
            #expect(Self.fact(outcome.guestOutcome)?.contains("does not assert") == true)
            #expect(outcome.records.isEmpty)
        }
    }

    // MARK: - libmis

    @Test
    func `A libmis without its naming literal is a miss`() throws {
        try Self.cache(DyldSharedCacheMISTrustAuthPatcher.image, strings: ["reworded"]).withDirectory { directory in
            #expect { try DyldSharedCacheMISTrustAuthPatcher.patch(chunksDirectory: directory, log: nil) }
                throws: { Self.isMiss($0) }
        }
    }

    @Test
    func `A cache without libmis needs no patch`() throws {
        // The path alone, as a client that opens the library would name it.
        try Self.cache("/usr/lib/libother.dylib", strings: [DyldSharedCacheMISTrustAuthPatcher.image])
            .withDirectory { directory in
                let report = try DyldSharedCacheMISTrustAuthPatcher.patch(chunksDirectory: directory, log: nil)
                #expect(Self.fact(report.guestOutcome)?.contains("not in this shared cache") == true)
            }
    }

    // MARK: - AppleFSCompression and TextRecognition

    @Test
    func `A cache without the compression or recognition image needs neither patch`() throws {
        try Self.cache("/usr/lib/libother.dylib").withDirectory { directory in
            let compression = try DyldSharedCacheAFSCLZ4FallbackPatcher.patch(chunksDirectory: directory, log: nil)
            #expect(Self.fact(compression.outcome) == "AppleFSCompression is not in this shared cache")
            let recognition = try DyldSharedCacheTextRecognitionANEPatcher.patch(chunksDirectory: directory, log: nil)
            #expect(Self.fact(recognition.outcome) == "TextRecognition is not in this shared cache")
        }
    }

    @Test
    func `An image without the known function is a miss`() throws {
        try Self.cache(DyldSharedCacheAFSCLZ4FallbackPatcher.imagePath).withDirectory { directory in
            #expect(throws: (any Error).self) {
                try DyldSharedCacheAFSCLZ4FallbackPatcher.patch(chunksDirectory: directory, log: nil)
            }
        }
        try Self.cache(DyldSharedCacheTextRecognitionANEPatcher.imagePath).withDirectory { directory in
            #expect(throws: (any Error).self) {
                try DyldSharedCacheTextRecognitionANEPatcher.patch(chunksDirectory: directory, log: nil)
            }
        }
    }

    // MARK: - hv_vmm

    private typealias HypervisorPatcher = DyldSharedCacheHypervisorVirtualMachinePatcher

    @Test
    func `The hypervisor sysctl is renamed in an image and recognised on the next run`() throws {
        try Self.cache("/usr/lib/libMobileGestalt.dylib", strings: [HypervisorPatcher.sysctl])
            .withDirectory { directory in
                let first = try HypervisorPatcher.patch(chunksDirectory: directory, log: nil)
                #expect(first.guestOutcome == .applied)
                let second = try HypervisorPatcher.patch(chunksDirectory: directory, log: nil)
                #expect(second.guestOutcome == .alreadyInPlace)
            }
    }

    @Test
    func `A cache where only blacklisted images ask for the hypervisor needs no patch`() throws {
        let blacklisted = try #require(HypervisorPatcher.dontPatchInstallNames.first)
        try Self.cache(blacklisted, strings: [HypervisorPatcher.sysctl]).withDirectory { directory in
            let result = try HypervisorPatcher.patch(chunksDirectory: directory, log: nil)
            #expect(Self.fact(result.guestOutcome)?.contains("must keep the real answer") == true)
        }
        try Self.cache(blacklisted).withDirectory { directory in
            let result = try HypervisorPatcher.patch(chunksDirectory: directory, log: nil)
            #expect(Self.fact(result.guestOutcome)?.contains("nothing in this shared cache") == true)
        }
    }

    @Test
    func `A hypervisor sysctl that no image owns is a miss and nothing is written`() throws {
        var cache = Self.cache("/usr/lib/libMobileGestalt.dylib", strings: [HypervisorPatcher.sysctl])
        cache.strayStrings = [HypervisorPatcher.sysctl]
        try cache.withDirectory { directory in
            let chunk = directory.appendingPathComponent(SyntheticDyldCache.chunkName)
            let before = try Data(contentsOf: chunk)
            #expect { try HypervisorPatcher.patch(chunksDirectory: directory, log: nil) }
                throws: { Self.isMiss($0) }
            #expect(try Data(contentsOf: chunk) == before)
        }
    }

    @Test
    func `A hypervisor sysctl held only inside other text is a miss`() throws {
        try Self.cache("/usr/lib/libMobileGestalt.dylib", strings: ["sysctl \(HypervisorPatcher.sysctl) failed"])
            .withDirectory { directory in
                #expect { try HypervisorPatcher.patch(chunksDirectory: directory, log: nil) }
                    throws: { Self.isMiss($0) }
            }
    }

    // MARK: - The line between the verb and the install

    @Test
    func `The install reads the fact from the output of the verb`() {
        let outcome = FirmwareGuestPatchOutcome.notNeeded("libexample\nis not in this shared cache")
        let line = outcome.notNeededLine
        #expect(line?.contains("\n") == false)
        let output = "  [.] 77 chunk(s)\n\(line ?? "")\n"
        #expect(FirmwareGuestPatchOutcome.notNeededFact(inOutput: output) == "libexample is not in this shared cache")
        #expect(FirmwareGuestPatchOutcome.applied.notNeededLine == nil)
        #expect(FirmwareGuestPatchOutcome.alreadyInPlace.notNeededLine == nil)
        #expect(FirmwareGuestPatchOutcome.notNeededFact(inOutput: "      [=] already patched; not needed: x\n") == nil)
    }
}
