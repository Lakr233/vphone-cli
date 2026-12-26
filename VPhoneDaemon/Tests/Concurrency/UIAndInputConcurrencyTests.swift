import Foundation
import IcliKit
import IcliPrivate
import Vision
import VphonedNative

enum GuestAPI {
    static let interfaceLock = NSRecursiveLock()

    static func string(_ params: [String: Any], _ key: String) throws -> String {
        guard let value = params[key] as? String, !value.isEmpty else {
            throw GuestAPIError.invalidRequest(key)
        }
        return value
    }

    static func optionalString(_ params: [String: Any], _ key: String) -> String? {
        guard let value = params[key] as? String, !value.isEmpty else { return nil }
        return value
    }

    static func number(_ params: [String: Any], _ key: String, default fallback: Double = .nan) -> Double {
        (params[key] as? NSNumber)?.doubleValue ?? fallback
    }

    static func requiredNumber(_ params: [String: Any], _ key: String) throws -> Double {
        let value = number(params, key)
        guard value.isFinite else { throw GuestAPIError.invalidRequest(key) }
        return value
    }

    static func bool(_ params: [String: Any], _ key: String, default fallback: Bool = false) -> Bool {
        GuestMethodArea.flag(params, key, default: fallback)
    }

    static func touchPhaseCode(_ phase: TouchPhase) -> Int32 {
        switch phase { case .down: 0; case .move: 1; case .up: 3 }
    }

    static func nestedHierarchy(_: [String: Any]) throws -> [String: Any] { [:] }
    static func executeElement(_: InterfaceMethod, _: [String: Any]) throws -> [String: Any] { [:] }
}

private func semanticLayout() -> [String: Any] {
    let bounds: [String: Any] = ["x": 0, "y": 0, "width": 393, "height": 852]
    return ["available": true, "geometry_available": true, "monitors": [[
        "available": true, "geometry_available": true, "monitor_source": "default_main", "display_id": 1,
        "bounds": bounds, "reference_bounds": bounds, "point_scale": 3, "interface_orientation": 1,
        "elements_available": true, "elements_truncated": false,
        "application_scenes": [["bundle_id": "com.example.app", "identifier": "app-scene",
                                "frame": bounds, "reference_frame": bounds]],
    ]]]
}

private final class AtomicFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false

    var isSet: Bool {
        get { lock.withLock { value } }
        set { lock.withLock { value = newValue } }
    }
}

private final class EventLog: @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [String] = []
    private var unlockDigits = 0

    func recordType(_ ch: Character) {
        lock.withLock { entries.append("T:\(ch)") }
    }

    func recordPasscodeDigit(_ usage: Int) -> Int {
        lock.withLock {
            entries.append("P:\(usage)")
            unlockDigits += 1
            return unlockDigits
        }
    }

    var snapshot: [String] { lock.withLock { entries } }
}

@main
enum UIAndInputConcurrencyTests {
    static func main() throws {
        _ = VNRecognizeTextRequest.self
        LayoutWitness.layout = semanticLayout()
        SemanticInputWitness.foreground = ["bundle_id": "com.example.app", "verified": true]
        SemanticInputWitness.apps = [["bundle_id": "com.example.app", "pid": 42]]
        SemanticInputWitness.axPID = 42
        SemanticInputWitness.elements = [["role": "button", "label": "OK", "x": 100.0, "y": 100.0]]
        IcliAXWitness.elements = { appElementsJSON() }

        uiWaitDoesNotBlockConcurrentTreeOrOCR()
        concurrentOCRAndDescribeSerializeWithoutBlockingTree()
        uiWaitAbortsWhenClientDisconnects()
        typingAndPasscodeUnlockDoNotInterleave()
        typingStopsWhenClientDisconnects()
        passcodeFreeUnlockStopsWhenClientDisconnects()
        print("ui.wait lock release, OCR serialization, typing/unlock serialization, and disconnect cancellation tests passed")
    }

    private static func uiWaitDoesNotBlockConcurrentTreeOrOCR() {
        let waitStarted = DispatchSemaphore(value: 0)
        let waitDone = DispatchSemaphore(value: 0)
        Thread {
            waitStarted.signal()
            _ = try? GuestAPI.executeInterface(.uiWait, ["text": "NeverAppears", "timeout_ms": 1200])
            waitDone.signal()
        }.start()
        waitStarted.wait()
        Thread.sleep(forTimeInterval: 0.1)

        let treeStart = ProcessInfo.processInfo.systemUptime
        let tree = try? GuestAPI.executeInterface(.uiTree, [:])
        let treeElapsedMS = Int((ProcessInfo.processInfo.systemUptime - treeStart) * 1000)
        precondition(tree != nil, "ui.tree must succeed during ui.wait")
        precondition(treeElapsedMS < 350, "ui.tree was stalled for \(treeElapsedMS)ms during ui.wait")

        let ocrStart = ProcessInfo.processInfo.systemUptime
        let ocr = try? GuestAPI.executeInterface(.uiOcr, [:])
        let ocrElapsedMS = Int((ProcessInfo.processInfo.systemUptime - ocrStart) * 1000)
        precondition(ocr != nil, "ui.ocr must succeed during ui.wait")
        precondition(ocrElapsedMS < 350, "ui.ocr was stalled for \(ocrElapsedMS)ms during ui.wait")

        waitDone.wait()
    }

    private static func concurrentOCRAndDescribeSerializeWithoutBlockingTree() {
        // 1) Two concurrent ui.ocr calls serialize under ocrLock, while ui.tree stays unblocked.
        ConcurrencyInputState.shared.resetOCRProbe(delaySeconds: 0.14)
        let firstEntered = DispatchSemaphore(value: 0)
        ConcurrencyInputState.shared.onOCREnter = {
            firstEntered.signal()
        }

        let group = DispatchGroup()
        for _ in 0 ..< 2 {
            group.enter()
            DispatchQueue.global().async {
                _ = try? GuestAPI.executeInterface(.uiOcr, [:])
                group.leave()
            }
        }
        firstEntered.wait()

        let treeStart = ProcessInfo.processInfo.systemUptime
        let tree = try? GuestAPI.executeInterface(.uiTree, [:])
        let treeElapsedMS = Int((ProcessInfo.processInfo.systemUptime - treeStart) * 1000)
        precondition(tree != nil, "ui.tree must succeed during ui.ocr")
        precondition(treeElapsedMS < 80, "ui.tree was blocked for \(treeElapsedMS)ms during ui.ocr")

        group.wait()
        let ocrPeak = ConcurrencyInputState.shared.maxConcurrentOCR
        precondition(ocrPeak == 1, "concurrent ui.ocr calls overlapped (peak=\(ocrPeak))")

        // 2) ui.ocr and ui.describe also share ocrLock so Vision sessions never stack.
        ConcurrencyInputState.shared.resetOCRProbe(delaySeconds: 0.14)
        ConcurrencyInputState.shared.onOCREnter = nil
        let pair = DispatchGroup()
        pair.enter()
        DispatchQueue.global().async {
            _ = try? GuestAPI.executeInterface(.uiOcr, [:])
            pair.leave()
        }
        pair.enter()
        DispatchQueue.global().async {
            _ = try? GuestAPI.executeInterface(.uiDescribe, [:])
            pair.leave()
        }
        pair.wait()
        let pairPeak = ConcurrencyInputState.shared.maxConcurrentOCR
        precondition(pairPeak == 1, "ui.ocr and ui.describe overlapped (peak=\(pairPeak))")

        ConcurrencyInputState.shared.resetOCRProbe(delaySeconds: 0)
    }

    private static func uiWaitAbortsWhenClientDisconnects() {
        let disconnected = AtomicFlag()
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.15) {
            disconnected.isSet = true
        }
        let start = ProcessInfo.processInfo.systemUptime
        do {
            _ = try GuestRequestContext.withCancellation({ disconnected.isSet }) {
                try GuestAPI.executeInterface(.uiWait, ["text": "NeverAppears", "timeout_ms": 5000])
            }
            preconditionFailure("ui.wait must throw when client disconnects")
        } catch let error as GuestAPIError {
            precondition(error.description.contains("disconnected"), "unexpected error: \(error)")
        } catch {
            preconditionFailure("unexpected error type: \(error)")
        }
        let elapsed = ProcessInfo.processInfo.systemUptime - start
        precondition(elapsed < 1.0, "ui.wait took too long to notice disconnect: \(elapsed)s")
    }

    private static func typingAndPasscodeUnlockDoNotInterleave() {
        let log = EventLog()
        ConcurrencyInputState.shared.onTypeChar = { ch in
            log.recordType(ch)
            Thread.sleep(forTimeInterval: 0.03)
        }
        ConcurrencyInputState.shared.onHidPress = { _, usage in
            if log.recordPasscodeDigit(usage) >= 4 {
                ConcurrencyInputState.shared.isLocked = false
            }
        }
        ConcurrencyInputState.shared.isLocked = true
        ConcurrencyInputState.shared.hasPasscode = true

        let group = DispatchGroup()
        group.enter()
        DispatchQueue.global().async {
            _ = try? GuestScreenUnlock.unlock(passcode: "1234", timeout: 5)
            group.leave()
        }
        Thread.sleep(forTimeInterval: 1.02)
        group.enter()
        DispatchQueue.global().async {
            _ = try? GuestAPI.executeInput(.inputType, ["text": "abcdef", "delay_ms": 30])
            group.leave()
        }
        group.wait()

        let events = log.snapshot
        precondition(events.count == 10, "expected 4 passcode digits + 6 typed chars, got \(events)")
        let kinds = events.map { $0.hasPrefix("T:") ? "T" : "P" }
        var transitions = 0
        for index in 1 ..< kinds.count where kinds[index] != kinds[index - 1] {
            transitions += 1
        }
        precondition(transitions == 1, "passcode digits and typing interleaved: \(events)")
    }

    private static func typingStopsWhenClientDisconnects() {
        let disconnected = AtomicFlag()
        let typed = EventLog()
        ConcurrencyInputState.shared.onTypeChar = { ch in
            typed.recordType(ch)
            if typed.snapshot.count >= 2 {
                disconnected.isSet = true
            }
        }
        do {
            _ = try GuestRequestContext.withCancellation({ disconnected.isSet }) {
                try GuestAPI.executeInput(.inputType, ["text": "abcdefghij", "delay_ms": 10])
            }
            preconditionFailure("input.type must throw once stopped by client disconnect")
        } catch let error as GuestAPIError {
            precondition(error.description.contains("disconnected"))
        } catch {
            preconditionFailure("unexpected error type: \(error)")
        }
        precondition(typed.snapshot.count == 2, "input.type must stop immediately after disconnect (sent \(typed.snapshot.count))")
    }

    private static func passcodeFreeUnlockStopsWhenClientDisconnects() {
        let disconnected = AtomicFlag()
        ConcurrencyInputState.shared.isLocked = true
        ConcurrencyInputState.shared.hasPasscode = false
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.12) {
            disconnected.isSet = true
        }
        let start = ProcessInfo.processInfo.systemUptime
        do {
            _ = try GuestRequestContext.withCancellation({ disconnected.isSet }) {
                try GuestScreenUnlock.unlock(passcode: nil, timeout: 5)
            }
            preconditionFailure("cancelled passcode-free unlock must fail")
        } catch let error as GuestAPIError {
            precondition(error.description.contains("disconnected"), "unexpected error: \(error)")
        } catch {
            preconditionFailure("unexpected error type: \(error)")
        }
        let elapsed = ProcessInfo.processInfo.systemUptime - start
        precondition(elapsed < 1.0, "cancelled unlock did not stop promptly: \(elapsed)s")
        ConcurrencyInputState.shared.isLocked = false
    }
}
