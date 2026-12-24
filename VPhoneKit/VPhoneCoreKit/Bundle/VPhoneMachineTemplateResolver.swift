import Foundation

/// Decides, over one `vm create`, whether a template it found is cloned,
/// upgraded offline first, or replaced by a new build.
///
/// An upgrade locks the template's identifiers itself, and `flock` makes a
/// second lock of the same process wait like one of another process. So a
/// create that holds a template lock must never start one: it would wait for
/// itself for ever.
public struct VPhoneMachineTemplateResolver {
    /// What the running bundle says about a template.
    public struct State: Sendable {
        public var staleReasons: [String]
        public var canUpgrade: Bool
        /// Built with a newer bundle, or not readable: never replaced.
        public var isProtected: Bool

        public var isStale: Bool {
            !staleReasons.isEmpty
        }

        public init(staleReasons: [String] = [], canUpgrade: Bool = false, isProtected: Bool = false) {
            self.staleReasons = staleReasons
            self.canUpgrade = canUpgrade
            self.isProtected = isProtected
        }
    }

    private let library: VPhoneLibrary
    private let allowsUpgrade: Bool
    private let evaluate: (VPhoneMachineTemplate) -> State
    private let upgradableMatch: (VPhoneMachineTemplateKey) -> VPhoneMachineTemplate?
    private let upgrade: (VPhoneMachineTemplate) throws -> VPhoneMachineTemplate
    private let log: (String) -> Void
    /// Upgrades that failed in this run: not tried again.
    private var failedUpgrades: Set<String> = []

    /// `upgradableMatch` finds a template with another identifier that an
    /// upgrade turns into the one for the key.
    public init(
        library: VPhoneLibrary,
        allowsUpgrade: Bool,
        evaluate: @escaping (VPhoneMachineTemplate) -> State,
        upgradableMatch: @escaping (VPhoneMachineTemplateKey) -> VPhoneMachineTemplate?,
        upgrade: @escaping (VPhoneMachineTemplate) throws -> VPhoneMachineTemplate,
        log: @escaping (String) -> Void = { print($0) },
    ) {
        self.library = library
        self.allowsUpgrade = allowsUpgrade
        self.evaluate = evaluate
        self.upgradableMatch = upgradableMatch
        self.upgrade = upgrade
        self.log = log
    }

    /// The template for `key`, or one an upgrade would turn into it.
    public func candidate(for key: VPhoneMachineTemplateKey) throws -> VPhoneMachineTemplate? {
        try VPhoneMachineTemplates.template(for: key, in: library) ?? upgradableMatch(key)
    }

    /// The template to clone, or nil when `candidate` is outdated and a new
    /// build has to replace it. Throws for a template that must not be
    /// replaced, and for an outdated one when upgrades are switched off.
    ///
    /// `lock` is the template lock the caller holds, nil when it holds none.
    /// With a lock nothing is upgraded.
    public mutating func usable(
        _ candidate: VPhoneMachineTemplate,
        holding lock: VPhoneMachineTemplateLock?,
    ) throws -> VPhoneMachineTemplate? {
        let identifier = candidate.identifier
        let state = evaluate(candidate)
        let stale = VPhoneMachineTemplateError.stale(identifier: identifier, reasons: state.staleReasons)
        if state.isProtected {
            throw stale
        }
        guard state.canUpgrade else {
            return state.isStale ? replaced(candidate, state) : used(candidate)
        }
        guard allowsUpgrade else {
            if state.isStale {
                throw stale
            }
            log("[+] Using template \(identifier) (--no-template-upgrade)")
            return candidate
        }
        if failedUpgrades.contains(identifier) {
            // The failure was reported when it happened.
            return state.isStale ? nil : used(candidate)
        }
        guard lock == nil else {
            return state.isStale ? replaced(candidate, state) : used(candidate)
        }
        do {
            return try used(upgrade(candidate))
        } catch {
            failedUpgrades.insert(identifier)
            if state.isStale {
                log("warning: offline template upgrade failed (\(error)); rebuilding replacement template before swapping it in")
                return nil
            }
            log("warning: offline template upgrade failed (\(error)); cloning existing template \(identifier)")
            return candidate
        }
    }

    private func used(_ template: VPhoneMachineTemplate) -> VPhoneMachineTemplate {
        log("[+] Using template \(template.identifier), built \(template.record.created.formatted(.iso8601))")
        return template
    }

    private func replaced(_ template: VPhoneMachineTemplate, _ state: State) -> VPhoneMachineTemplate? {
        log("warning: template \(template.identifier) is outdated (\(state.staleReasons.joined(separator: "; "))); "
            + "building replacement template before swapping it in")
        return nil
    }
}
