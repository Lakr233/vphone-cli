import AppKit
import Observation

// MARK: - Observing

/// Keeps views in step with `@Observable` models.
///
/// `observe` runs its closure at once and again after any model property the
/// closure read has changed. Changes made in one turn of the run loop are
/// applied together. The owner is held weakly and handed to the closure, so
/// the closure must use that argument rather than capture `self`.
@MainActor
public protocol VPhoneObserving: AnyObject {}

extension NSResponder: VPhoneObserving {}

public extension VPhoneObserving where Self: NSResponder {
    /// Applies model state to views now and after every change to what
    /// `apply` reads. `apply` must not write what it reads.
    func observe(_ apply: @escaping @MainActor (Self) -> Void) {
        VPhoneObservationStore.of(self).add(VPhoneObservation { [weak self] in
            guard let self else { return .ended }
            apply(self)
            return .tracked(nil)
        })
    }

    /// Calls `perform` with the new value each time `value` changes, and with
    /// the first one when `initial` is set. What `perform` reads is not
    /// observed, so it may write to the model.
    func observeChange<Value: Equatable>(
        of value: @escaping @MainActor (Self) -> Value,
        initial: Bool = false,
        perform: @escaping @MainActor (Self, Value) -> Void,
    ) {
        var last: Value?
        VPhoneObservationStore.of(self).add(VPhoneObservation { [weak self] in
            guard let self else { return .ended }
            let current = value(self)
            let changed = last.map { $0 != current } ?? initial
            last = current
            guard changed else { return .tracked(nil) }
            return .tracked { [weak self] in
                if let self {
                    perform(self, current)
                }
            }
        })
    }

    /// Ends every observation this object started.
    func stopObserving() {
        VPhoneObservationStore.of(self).removeAll()
    }
}

// MARK: - Observation

@MainActor
final class VPhoneObservation {
    enum Outcome {
        /// Work to do once tracking has ended. A tracking scope nested in
        /// another adds its reads to the outer one, so this cannot run inside.
        case tracked((@MainActor () -> Void)?)
        /// The owner is gone.
        case ended
    }

    private let body: @MainActor () -> Outcome
    private var isActive = true

    init(_ body: @escaping @MainActor () -> Outcome) {
        self.body = body
    }

    func run() {
        guard isActive else { return }
        // `onChange` fires once, before the new value is stored; the next run
        // is a turn later, when every change of this turn has been made.
        let outcome = withObservationTracking {
            body()
        } onChange: { [weak self] in
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self?.run() }
            }
        }
        switch outcome {
        case let .tracked(followUp): followUp?()
        case .ended: isActive = false
        }
    }

    func invalidate() {
        isActive = false
    }
}

@MainActor
private final class VPhoneObservationStore: NSObject {
    private static var key: UInt8 = 0
    private var observations: [VPhoneObservation] = []

    static func of(_ owner: AnyObject) -> VPhoneObservationStore {
        if let store = objc_getAssociatedObject(owner, &key) as? VPhoneObservationStore {
            return store
        }
        let store = VPhoneObservationStore()
        objc_setAssociatedObject(owner, &key, store, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        return store
    }

    func add(_ observation: VPhoneObservation) {
        observations.append(observation)
        observation.run()
    }

    func removeAll() {
        for observation in observations {
            observation.invalidate()
        }
        observations = []
    }
}
