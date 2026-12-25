import CryptoKit
@testable import FirmwarePatcher
import Foundation
import Testing
import VPhonePatchKit

/// What a visionOS guest's own programs say about the patches the releases
/// used to decide.
@Suite("visionOS programs")
struct CustomFirmwareVisionOSTests {
    private typealias Progress = CustomFirmwareVisionOSMigrationProgress
    private typealias Pacing = CustomFirmwareVisionOSFramePacing
    private typealias Display = CustomFirmwareVisionOSVirtualProduct

    // MARK: - Migration progress

    private struct Migrator {
        var strings = [Progress.withoutWindowMessage, Progress.withWindowMessage]
        /// Instructions in front, so the branch is at no fixed place.
        var padding = 3
        var slot: UInt32 = 0x30
        var otherSlot: UInt32 = 0x30
        var branches = 1
        var pointersAreOffsets = true

        /// The branch, the store it can go to and the first log of the short path.
        var branch: Int { padding + 2 }
        var short: Int { branch + branches + 6 }
        var store: Int { short + 3 }

        func data() throws -> Data {
            let copy = self
            return try SyntheticProgram(
                imports: ["_objc_msgSend", "_DMLogFunc"], strings: strings, pointersAreOffsets: pointersAreOffsets,
            ) { try copy.code($0) }.data()
        }

        private func code(_ layout: SyntheticProgram.Layout) throws -> Data {
            var code = Data()
            for _ in 0 ..< padding { code += ARM64.nop }
            code += try layout.call("_objc_msgSend", at: padding) // count of the plug-ins
            code += ARM64Encoder.encodeMovX(rd: 26, rm: 0)
            for index in 0 ..< branches {
                code += try #require(ARM64Encoder.encodeCompareBranch(
                    nonzero: false, register: 0, from: (branch + index) * 4, to: short * 4, width64: true,
                ))
            }
            let shown = branch + branches
            code += try layout.load(strings.count > 1 ? strings[1] : strings[0], at: shown)
            code += try layout.call("_DMLogFunc", at: shown + 2)
            code += try layout.call("_objc_msgSend", at: shown + 3) // the window's incident
            code += try #require(ARM64Encoder.encodeStrXUnsignedOffset(rt: 0, rn: 31, offset: slot))
            code += try #require(ARM64Encoder.encodeB(from: (shown + 5) * 4, to: (store + 2) * 4))
            code += try layout.load(strings[0], at: short)
            code += try layout.call("_DMLogFunc", at: short + 2)
            code += try #require(ARM64Encoder.encodeStrXUnsignedOffset(rt: 31, rn: 31, offset: otherSlot))
            code += try #require(ARM64Encoder.encodeB(from: (store + 1) * 4, to: (store + 2) * 4))
            return code + ARM64.ret
        }
    }

    @Test(arguments: [(3, true), (40, false)])
    func `the migrator's own messages name the branch in any build`(padding: Int, pointersAreOffsets: Bool) throws {
        let migrator = Migrator(padding: padding, pointersAreOffsets: pointersAreOffsets)
        var data = try migrator.data()
        let original = data
        #expect(try Progress.patch(&data, dryRun: true) == .wouldPatch && data == original)
        #expect(try Progress.patch(&data) == .patched)

        let offset = 0x1000 + migrator.branch * 4
        #expect(data.subdata(in: offset ..< offset + 4)
            == ARM64Encoder.encodeB(from: migrator.branch * 4, to: migrator.store * 4))
        #expect(original.indices.allSatisfy { index in
            original[index] == data[index] || (offset ..< offset + 4).contains(index) || SyntheticProgram.textHash.contains(index)
        })
        let once = data
        #expect(try Progress.patch(&data) == .alreadyPatched && data == once)
    }

    @Test
    func `a migrator whose window is not told apart is refused unchanged`() throws {
        let refused = try [
            Migrator(strings: [Progress.withWindowMessage]).data(),
            Migrator(strings: [Progress.withoutWindowMessage, "Showing another window"]).data(),
            Migrator(otherSlot: 0x38).data(),
            Migrator(branches: 2).data(),
        ]
        for program in refused {
            var data = program
            #expect(throws: PatcherError.self) { try Progress.patch(&data) }
            #expect(data == program)
        }
    }

    // MARK: - Frame pacing

    /// `subs x9, x0, x8; ldr x10, [x19, #8]; sdiv x9, x9, x10; madd x9, x10, x9, x10`,
    /// checked with Xcode's assembler.
    private static let integerPeriods: [UInt32] = [0xEB08_0009, 0xF940_066A, 0x9ACA_0D29, 0x9B09_2949]

    private static func wakeboardd(
        _ words: [UInt32] = integerPeriods, clock: String = "_mach_absolute_time", symbols: [String] = [Pacing.queueSymbol],
    ) throws -> Data {
        try SyntheticProgram(imports: [clock], functions: symbols.map { ($0, 2) }) { layout in
            var code = try ARM64.nop + ARM64.nop + layout.call(clock, at: 2)
            code += ARM64.encodeU32(0xF940_0A68) // ldr x8, [x19, #16]
            for word in words { code += ARM64.encodeU32(word) }
            return code + ARM64.ret
        }.data()
    }

    @Test
    func `a wakeboardd that divides whole periods needs no pacing correction`() throws {
        let fact = try #require(try Pacing.notNeededFact(in: Self.wakeboardd()))
        #expect(fact.contains("integer division"))
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("vphone-wakeboardd-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: file) }
        try Self.wakeboardd().write(to: file)
        #expect(try Pacing.patch(at: file) == .notNeeded(fact))
        #expect(try Data(contentsOf: file) == Self.wakeboardd())
    }

    @Test
    func `a wakeboardd that rounds, or cannot be read, is no proof`() throws {
        let words = Self.integerPeriods
        for program in try [
            Self.wakeboardd(words + [0x9E68_0009]), // fcvtps x9, d0
            Self.wakeboardd([words[0], words[1], words[3]]),
            Self.wakeboardd(Array(words.dropLast())),
            Self.wakeboardd(clock: "_mach_continuous_time"),
            Self.wakeboardd(symbols: ["_rt_v201_other"]),
            Self.wakeboardd(symbols: [Pacing.queueSymbol, Pacing.dequeueSymbol]),
        ] {
            #expect(Pacing.notNeededFact(in: program) == nil)
            var data = program
            #expect(throws: PatcherError.self) { try Pacing.patch(&data) }
            #expect(data == program)
        }
    }

    // MARK: - Virtual product

    private static func identifier(_ byte: UInt8) -> Data { Data(repeating: byte, count: 20) }

    /// MobileGestalt's table: `{identifier, flags, type, 0}`, with other constants around it.
    private static func table(_ products: [(identifier: Data, flags: UInt32, type: UInt32)]) -> Data {
        products.reduce(Data(repeating: 0xFF, count: 64)) {
            $0 + $1.identifier + ARM64.encodeU32($1.flags) + ARM64.encodeU32($1.type) + ARM64.encodeU32(0)
        } + Data(repeating: 0xFF, count: 64)
    }

    /// wakeboardd's choice of display: a pivot of its binary search, then the
    /// product types it knows.
    private static func chooser(_ types: [UInt32], calls: Int = 1) throws -> Data {
        try SyntheticProgram(imports: [Display.productTypeSymbol]) { layout in
            var code = Data(), index = 0
            func add(_ instruction: Data?) throws { try code += #require(instruction); index += 1 }
            func compare(_ type: UInt32, _ condition: ARM64Condition) throws {
                try add(ARM64Encoder.encodeMovzW(rd: 8, imm16: UInt16(truncatingIfNeeded: type)))
                try add(ARM64Encoder.encodeMovkW(rd: 8, imm16: UInt16(type >> 16), shift: 16))
                try add(ARM64Encoder.encodeCmpX(rn: 0, rm: 8))
                try add(ARM64Encoder.encodeBCond(from: index * 4, to: index * 4 + 8, condition: condition))
            }
            for _ in 0 ..< calls {
                try add(layout.call(Display.productTypeSymbol, at: index))
                try compare(0x9053_2C42, .gt)
                for type in types { try compare(type, .eq) }
                try add(ARM64.ret)
            }
            return code
        }.data()
    }

    private static let machine: UInt32 = 0xE474_C033, headset: UInt32 = 0x5FE6_906A
    private static let own = (Display.virtualMachineProductID, UInt32(1), machine)

    @Test
    func `the product is the virtual one of the table that wakeboardd has a display for`() throws {
        let displays = try Display.displayedTypes(in: Self.chooser([Self.headset, 0x1234_5678]))
        #expect(displays == [Self.headset, 0x1234_5678])
        let table = Self.table([
            (Self.identifier(1), 0, Self.headset), (Self.identifier(2), 1, 0x1234_5678), Self.own, (Self.identifier(3), 1, 0x1111_1111),
        ])
        let products = try Display.products(in: table)
        #expect(products.count == 4)
        #expect(try Display.choose(from: products, displays: displays) == .product(Self.identifier(2)))
    }

    @Test
    func `several products are settled only by the one Home was seen on`() throws {
        let displays: Set<UInt32> = [1, 2]
        let known = (Display.knownProductID, UInt32(1), UInt32(2))
        let products = try Display.products(in: Self.table([Self.own, (Self.identifier(1), 1, 1), known]))
        #expect(try Display.choose(from: products, displays: displays) == .product(Display.knownProductID))
        let unknown = try Display.products(in: Self.table([Self.own, (Self.identifier(1), 1, 1), (Self.identifier(2), 1, 2)]))
        #expect(throws: PatcherError.self) { try Display.choose(from: unknown, displays: displays) }
        // Known, but this wakeboardd shows it nowhere.
        #expect(throws: PatcherError.self) { try Display.choose(from: products, displays: [3]) }
        guard case .notNeeded = try Display.choose(from: products, displays: [Self.machine]) else {
            Issue.record("the machine's own product has a display")
            return
        }
    }

    @Test
    func `another table layout or another choice of display is refused`() throws {
        for table in [
            Self.table([(Self.identifier(1), 1, 1), (Self.identifier(2), 1, 2)]),
            Self.table([Self.own]),
            Self.table([Self.own, Self.own]),
            Self.table([(Display.virtualMachineProductID, 7, Self.machine), (Self.identifier(1), 1, 1)]),
            Display.virtualMachineProductID,
        ] {
            #expect(throws: PatcherError.self) { try Display.products(in: table) }
        }
        #expect(throws: PatcherError.self) { try Display.displayedTypes(in: Self.chooser([])) }
        #expect(throws: PatcherError.self) { try Display.displayedTypes(in: Self.chooser([1], calls: 2)) }
        #expect(throws: PatcherError.self) { try Display.displayedTypes(in: Self.wakeboardd()) }
    }

    @Test
    func `both files are read from the guest`() throws {
        let gestalt = SyntheticProgram(constants: Self.table([Self.own, (Self.identifier(9), 1, 0x1234_5678)])) { _ in ARM64.ret }
        let wakeboardd = try Self.chooser([0x1234_5678])
        let image = SyntheticDyldCache.Image(installName: Display.mobileGestalt, contents: { try gestalt.data(at: $0) })
        try SyntheticDyldCache(images: [image]).withDirectory { directory in
            let chunks = try DyldSharedCacheChunkSet(directory: directory)
            #expect(try Display.find(wakeboardd: wakeboardd, in: chunks) == .product(Self.identifier(9)))
        }
        try SyntheticDyldCache(images: [.init(installName: "/usr/lib/libother.dylib")]).withDirectory { directory in
            let chunks = try DyldSharedCacheChunkSet(directory: directory)
            #expect(throws: (any Error).self) { try Display.find(wakeboardd: wakeboardd, in: chunks) }
        }
    }

    // MARK: - launchd's cache

    @Test
    func `the services launchd's cache publishes come from its jobs`() {
        let cache: PlistDict = [
            "LaunchDaemons": ["/a.plist": ["MachServices": ["com.example.a": true]], "/b.plist": ["Label": "b"]],
            "LaunchAngels": ["/c.plist": ["MachServices": ["com.example.c": ["HideUntilCheckIn": true]]]],
            "Version": 3,
        ]
        #expect(CustomFirmwareDaemons.publishedServices(inLaunchdCache: cache) == ["com.example.a", "com.example.c"])
        #expect(CustomFirmwareDaemons.publishedServices(inLaunchdCache: ["Version": 3]).isEmpty)
    }

    @Test
    func `headset jobs without a panic policy need nothing, and no headset job is refused`() throws {
        let polaris = "/System/Library/LaunchDaemons/com.apple.polarisd.plist"
        var cache: PlistDict = ["LaunchDaemons": [polaris: ["Label": "com.apple.polarisd"]]]
        let original = cache
        #expect(CustomFirmwareDaemons.visionOSJobsWithoutPanicPolicy(in: cache) == [
            "com.apple.polarisd": "the job has no panic policy",
            "com.apple.realitycamerad": "launchd has no such job",
            "com.apple.realitycoprocessorloaderd": "launchd has no such job",
            "com.apple.arkitd": "launchd has no such job",
        ])
        var journal: PlistDict = [:]
        #expect(try CustomFirmwareDaemons.visionOSNonfatalServices(cache: &cache, journal: &journal, enabled: true).isEmpty)
        #expect(journal.isEmpty && NSDictionary(dictionary: cache).isEqual(to: original))

        var other: PlistDict = ["LaunchDaemons": ["/other.plist": ["Label": "other"]]]
        #expect(throws: (any Error).self) {
            try CustomFirmwareDaemons.visionOSNonfatalServices(cache: &other, journal: &journal, enabled: true)
        }
        #expect(try CustomFirmwareDaemons.visionOSNonfatalServices(cache: &other, journal: &journal, enabled: false).isEmpty)
        var unreadable: PlistDict = ["LaunchDaemons": ["another format"]]
        #expect(throws: (any Error).self) {
            try CustomFirmwareDaemons.visionOSNonfatalServices(cache: &unreadable, journal: &journal, enabled: true)
        }
    }

    /// The policies of 27.3.1's launchd cache, where every one of the four jobs
    /// has one, arkitd's behind a feature flag.
    @Test
    func `the headset jobs of 27_3_1 lose their panic policy and get it back`() throws {
        func path(_ label: String) -> String { "/System/Library/LaunchDaemons/\(label).plist" }
        let spawn = "com.apple.private.spawn-panic-crash-behavior"
        let policies: [String: PlistDict] = [
            "com.apple.polarisd": ["_PanicOnCrash": true, spawn: true],
            "com.apple.realitycamerad": ["_PanicOnCrash": true, spawn: true],
            "com.apple.realitycoprocessorloaderd": ["_PanicOnCrash": true],
            "com.apple.arkitd": ["_PanicOnCrash": [
                "#IfFeatureFlagEnabled": "ARKitCore/arkitd_panic_on_crash",
                "#Then": ["PanicOnConsecutiveCrash": true, "PanicOnCrashDeadline": 60], "#Else": false,
            ] as PlistDict],
        ]
        var jobs = PlistDict()
        for (label, policy) in policies { jobs[path(label)] = policy.merging(["Label": label]) { first, _ in first } }
        // logd and backboardd have one too, for repeated crashes; those stay.
        jobs[path("com.apple.logd")] = ["Label": "com.apple.logd", "_PanicOnCrash": ["PanicOnConsecutiveCrash": true]] as PlistDict
        var cache: PlistDict = ["LaunchDaemons": jobs]
        let original = cache
        #expect(CustomFirmwareDaemons.visionOSJobsWithoutPanicPolicy(in: cache).isEmpty)
        var journal = PlistDict()
        let changed = try CustomFirmwareDaemons.visionOSNonfatalServices(cache: &cache, journal: &journal, enabled: true)
        #expect(Set(changed) == Set(policies.keys))
        #expect(CustomFirmwareDaemons.visionOSJobsWithoutPanicPolicy(in: cache).count == 4)
        let left = try #require(cache["LaunchDaemons"] as? PlistDict)
        #expect(left.compactMap { ($0.value as? PlistDict)?["_PanicOnCrash"] }.count == 1)
        _ = try CustomFirmwareDaemons.visionOSNonfatalServices(cache: &cache, journal: &journal, enabled: false)
        #expect(NSDictionary(dictionary: cache).isEqual(to: original))
    }
}
