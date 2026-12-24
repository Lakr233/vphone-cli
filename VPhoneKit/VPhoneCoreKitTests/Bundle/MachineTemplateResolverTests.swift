import Foundation
import Testing
@testable import VPhoneCoreKit

/// What `vm create` does with a template it finds, above all while it holds
/// the template's lock.
struct MachineTemplateResolverTests {
    private struct UpgradeFailure: Error {}

    private typealias State = VPhoneMachineTemplateResolver.State

    /// A library with one template, and what a create does with it. `upgrade`
    /// takes the locks the way `VPhoneTemplateUpgrader` does, then fails.
    private final class Fixture: @unchecked Sendable {
        let root: URL
        let library: VPhoneLibrary
        let template: VPhoneMachineTemplate
        let key = MachineTemplateKeyTests.key()
        private let guarded = NSLock()
        private var upgradeCount = 0
        private var lines: [String] = []

        var upgrades: Int {
            guarded.withLock { upgradeCount }
        }

        var log: [String] {
            guarded.withLock { lines }
        }

        init(templateKey: VPhoneMachineTemplateKey) throws {
            let fm = FileManager.default
            root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try fm.createDirectory(at: root, withIntermediateDirectories: true)
            library = VPhoneLibrary(root: root.appendingPathComponent("machines"))
            let machine = try VPhoneBundleOperations.create(
                .init(name: "src", cpuCount: 4, memoryMB: 4096, diskSizeGB: 1),
                in: library,
                resources: .romFixture(in: root),
            )
            try Data([0xD1]).write(to: machine.url.appendingPathComponent("Disk.img"))
            template = try VPhoneMachineTemplates.adopt(
                machineNamed: "src",
                in: library,
                record: VPhoneMachineTemplateRecord(key: templateKey, builtWithBundleVersion: "3.3.3", sourceMachine: "src"),
            )
        }

        func resolver(_ state: State, allowsUpgrade: Bool = true) -> VPhoneMachineTemplateResolver {
            VPhoneMachineTemplateResolver(
                library: library,
                allowsUpgrade: allowsUpgrade,
                evaluate: { _ in state },
                upgradableMatch: { [template] _ in template },
                upgrade: { [self] template in
                    guarded.withLock { upgradeCount += 1 }
                    var locks: [VPhoneMachineTemplateLock] = []
                    defer { locks.forEach { $0.release() } }
                    for identifier in Set([template.identifier, key.identifier]).sorted() {
                        try locks.append(VPhoneMachineTemplates.lock(identifier, in: library, wait: true))
                    }
                    throw UpgradeFailure()
                },
                log: { [self] line in guarded.withLock { lines.append(line) } },
            )
        }

        func cleanUp() {
            try? FileManager.default.removeItem(at: root)
        }
    }

    private final class Box<Value>: @unchecked Sendable {
        var value: Value?
    }

    /// Runs `body` on a thread of its own and gives up after ten seconds: a
    /// wait in `flock` cannot be cancelled, and would block the whole suite.
    private func answer<Value>(_ body: @escaping @Sendable () throws -> Value) throws -> Value {
        let box = Box<Result<Value, any Error>>()
        let done = DispatchSemaphore(value: 0)
        Thread.detachNewThread {
            box.value = Result { try body() }
            done.signal()
        }
        try #require(done.wait(timeout: .now() + 10) == .success, "waits for a lock its own process holds")
        return try #require(box.value).get()
    }

    // MARK: - Under the lock

    @Test func `a failed upgrade of a 3.3 template ends in a build, not in a wait for the create's own lock`() throws {
        let fixture = try Fixture(templateKey: MachineTemplateKeyTests.key(formatVersion: 2, series: "3.3"))
        defer { fixture.cleanUp() }
        let key = fixture.key
        #expect(fixture.template.identifier != key.identifier)

        // The order of `vm create`: before the download, after it, under the lock.
        let lock = Box<VPhoneMachineTemplateLock>()
        defer { lock.value?.release() }
        let found = try answer { () -> [String?] in
            var resolver = fixture.resolver(State(staleReasons: ["template key format 2"], canUpgrade: true))
            var found: [String?] = []
            for _ in 0 ..< 2 {
                let candidate = try #require(try resolver.candidate(for: key))
                try found.append(resolver.usable(candidate, holding: nil)?.identifier)
            }
            lock.value = try VPhoneMachineTemplates.lock(key.identifier, in: fixture.library, wait: false)
            let candidate = try #require(try resolver.candidate(for: key))
            try found.append(resolver.usable(candidate, holding: lock.value)?.identifier)
            return found
        }
        #expect(found == [nil, nil, nil])
        #expect(fixture.upgrades == 1)
        #expect(fixture.log.count == 1)
    }

    @Test(arguments: [2, VPhoneMachineTemplateKey.currentFormatVersion])
    func `a template that turns up under the lock is never upgraded there`(formatVersion: Int) throws {
        let fixture = try Fixture(templateKey: MachineTemplateKeyTests.key(
            formatVersion: formatVersion,
            series: formatVersion == 2 ? "3.3" : "",
        ))
        defer { fixture.cleanUp() }
        let lock = try VPhoneMachineTemplates.lock(fixture.key.identifier, in: fixture.library, wait: false)
        defer { lock.release() }
        func used(_ state: State) throws -> String? {
            try answer {
                var resolver = fixture.resolver(state)
                return try resolver.usable(fixture.template, holding: lock)?.identifier
            }
        }

        // Outdated: the build replaces it. Only behind the bundle: cloned as it is.
        #expect(try used(State(staleReasons: ["old"], canUpgrade: true)) == nil)
        #expect(try used(State(canUpgrade: true)) == fixture.template.identifier)
        #expect(try used(State()) == fixture.template.identifier)
        #expect(fixture.upgrades == 0)
    }

    // MARK: - Without the lock

    @Test func `a template that is only behind the bundle is cloned when its upgrade fails`() throws {
        let fixture = try Fixture(templateKey: MachineTemplateKeyTests.key())
        defer { fixture.cleanUp() }
        var resolver = fixture.resolver(State(canUpgrade: true))
        #expect(try resolver.usable(fixture.template, holding: nil)?.identifier == fixture.template.identifier)
        #expect(try resolver.usable(fixture.template, holding: nil)?.identifier == fixture.template.identifier)
        #expect(fixture.upgrades == 1)
    }

    @Test func `a protected template and one that may not be upgraded are never replaced, with the lock or without`() throws {
        let fixture = try Fixture(templateKey: MachineTemplateKeyTests.key())
        defer { fixture.cleanUp() }
        let lock = try VPhoneMachineTemplates.lock(fixture.key.identifier, in: fixture.library, wait: false)
        defer { lock.release() }
        let refusal = VPhoneMachineTemplateError.stale(identifier: fixture.template.identifier, reasons: ["old"])
        for held in [nil, lock] {
            var newer = fixture.resolver(State(staleReasons: ["old"], isProtected: true))
            #expect(throws: refusal) { try newer.usable(fixture.template, holding: held) }
            var switchedOff = fixture.resolver(State(staleReasons: ["old"], canUpgrade: true), allowsUpgrade: false)
            #expect(throws: refusal) { try switchedOff.usable(fixture.template, holding: held) }
            var current = fixture.resolver(State(canUpgrade: true), allowsUpgrade: false)
            #expect(try current.usable(fixture.template, holding: held)?.identifier == fixture.template.identifier)
        }
        #expect(fixture.upgrades == 0)
    }
}
