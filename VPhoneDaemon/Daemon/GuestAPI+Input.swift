import CoreFoundation
import Foundation
import IcliKit

// MARK: - Buttons, Text, Gestures

extension GuestAPI {
    /// Text, gestures, keys, element taps and passcode entry share one turn so
    /// two callers never interleave keystrokes or passcode digits.
    static let inputTurn = GuestTurn()

    static func acquireInputTurn(timeout: TimeInterval = 30) throws {
        try inputTurn.acquire(
            timeout: timeout,
            busyMessage: "another input call is running; try again",
            goneMessage: "the client disconnected before input ran",
        )
    }

    static func releaseInputTurn() {
        inputTurn.release()
    }

    /// Gesture coordinates are screen points, as `device.screen` reports them.
    static func executeInput(_ m: InputMethod, _ params: [String: Any]) throws -> [String: Any] {
        try acquireInputTurn()
        defer { releaseInputTurn() }
        switch m {
        case .inputButton:
            return try pressButton(string(params, "name"))
        case .inputKey:
            return try pressKey(string(params, "name"))
        case .inputType:
            var stopped = false
            var result = try typeText(string(params, "text"), delayMS: number(params, "delay_ms", default: 30)) {
                if GuestRequestContext.isCancelled {
                    stopped = true
                    return true
                }
                return false
            }
            if stopped {
                throw GuestAPIError.operationFailed("input.type stopped because the client disconnected")
            }
            result["stopped"] = nil // icli's addition, for callers that can stop it
            return result
        case .inputPaste:
            return try pasteText(string(params, "text"))
        case .inputTap:
            let x = try requiredNumber(params, "x"), y = try requiredNumber(params, "y")
            return try withActivePointGeometry { try tap(x: x, y: y) }
        case .inputDoubleTap:
            let x = try requiredNumber(params, "x"), y = try requiredNumber(params, "y")
            let interval = number(params, "interval", default: 0.1)
            return try withActivePointGeometry { try doubleTap(x: x, y: y, interval: interval) }
        case .inputLongPress:
            let x = try requiredNumber(params, "x"), y = try requiredNumber(params, "y")
            let seconds = number(params, "seconds", default: 1)
            return try withActivePointGeometry { try longPress(x: x, y: y, seconds: seconds) }
        case .inputSwipe:
            guard let from = params["from"] as? [NSNumber], from.count == 2,
                  let to = params["to"] as? [NSNumber], to.count == 2
            else {
                throw GuestAPIError.invalidRequest("from and to must be [x, y] pairs")
            }
            let x1 = from[0].doubleValue, y1 = from[1].doubleValue
            let x2 = to[0].doubleValue, y2 = to[1].doubleValue
            let seconds = number(params, "seconds", default: 0.3)
            let steps = (params["steps"] as? NSNumber)?.intValue ?? 20
            return try withActivePointGeometry { try swipe(x1: x1, y1: y1, x2: x2, y2: y2, seconds: seconds, steps: steps) }
        case .inputDrag:
            guard let rows = params["points"] as? [[NSNumber]], rows.count >= 2,
                  rows.allSatisfy({ $0.count == 2 })
            else {
                throw GuestAPIError.invalidRequest("points must be at least two [x, y] pairs")
            }
            let points = rows.map { ($0[0].doubleValue, $0[1].doubleValue) }
            let seconds = number(params, "seconds", default: 0.5), hold = number(params, "hold", default: 0.5)
            let steps = (params["steps"] as? NSNumber)?.intValue ?? 20
            _ = try withActivePointGeometry { try drag(points: points, seconds: seconds, hold: hold, steps: steps) }
            // `points` is the name of this count before `count`; kept for older clients.
            return ["count": rows.count, "points": rows.count]
        case .inputTouchSequence:
            guard let events = params["events"] as? [[String: Any]] else {
                throw GuestAPIError.invalidRequest("events must be an array of {phase, x, y, delay_ms}")
            }
            let json = try String(decoding: JSONSerialization.data(withJSONObject: events), as: UTF8.self)
            let parsed = try TouchEvent.list(fromJSON: json)
            let normalized = bool(params, "normalized", default: true)
            if normalized { return try touchSequence(parsed, normalized: true) }
            return try withActivePointGeometry { try touchSequence(parsed, normalized: false) }
        }
    }

    // MARK: - Accessibility and OCR

    /// Serializes Vision text recognition (`ui.ocr` and `ui.describe`) so
    /// concurrent callers do not stack multiple Vision recognition sessions
    /// (~110 MiB each), while keeping `ui.ocr` off `interfaceLock`.
    /// Lock order when both are needed (`ui.describe`): `interfaceLock` -> `ocrLock`.
    static let ocrLock = NSLock()

    /// `observed` for `input.*` calls with `observe: true`. `executeInterface` takes `interfaceLock` itself.
    static func liveObservation(
        frontmost: () throws -> [String: Any] = { frontmostApp() },
        tree: () throws -> [String: Any] = { try executeInterface(.uiTree, ["visible_only": true, "max_elements": 500]) },
    ) throws -> [String: Any] {
        try GuestMethodArea.observation(frontmost: frontmost, tree: tree)
    }

    static func executeInterface(_ m: InterfaceMethod, _ params: [String: Any]) throws -> [String: Any] {
        switch m {
        case .uiOcr:
            try requireTextRecognition()
            return try ocrLock.withLock {
                try GuestTextRecognition.explained {
                    try recognizeScreen(
                        languages: params["languages"] as? [String] ?? ["en-US"],
                        minConfidence: Float(number(params, "min_confidence", default: 0.3)),
                    )
                }
            }
        case .uiWait, .uiWaitGone:
            // Checked here so the refusal names timeout_ms in milliseconds;
            // IcliKit's own check speaks in seconds. Each poll locks
            // `interfaceLock` only around its AX query, never while sleeping.
            let timeout = number(params, "timeout_ms", default: 10000)
            guard timeout.isFinite, (0 ... 60000).contains(timeout) else {
                throw GuestAPIError.invalidRequest("timeout_ms must be 0–60000")
            }
            return try waitForSemanticElement(selector(params), appear: m == .uiWait, timeout: timeout / 1000)
        case .uiTapElement:
            // Resolves under `interfaceLock`, then releases it before taking
            // `inputTurn` so interface and input locks are never nested.
            return try tapSemanticElement(selector(params))
        case .uiTree, .accessibilityTree:
            return try interfaceLock.withLock {
                if let value = params["nested"] {
                    guard let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else {
                        throw GuestAPIError.invalidRequest("nested must be a boolean", hint: "true or false")
                    }
                }
                if bool(params, "nested") {
                    return try nestedHierarchy(params)
                }
                return try semanticElements(
                    maxElements: (params["max_elements"] as? NSNumber)?.intValue ?? 500,
                    visibleOnly: bool(params, "visible_only", default: true),
                    clickableOnly: bool(params, "clickable_only"),
                    limit: (params["limit"] as? NSNumber)?.intValue,
                )
            }
        case .uiElementAt:
            return try interfaceLock.withLock {
                try elementAtForeground(x: requiredNumber(params, "x"), y: requiredNumber(params, "y"))
            }
        case .uiDescribe:
            return try interfaceLock.withLock {
                try requireTextRecognition()
                return try ocrLock.withLock {
                    try describeForeground()
                }
            }
        case .uiElementActivate, .uiElementFocus, .uiElementSetValue, .uiElementAttributes:
            return try interfaceLock.withLock {
                try executeElement(m, params)
            }
        }
    }

    /// IcliKit's OCR is Vision's, which watchOS does not ship: vphoned links
    /// it weakly, so its classes are nil on a watch.
    private static func requireTextRecognition() throws {
        guard NSClassFromString("VNRecognizeTextRequest") != nil else {
            throw GuestAPIError.unavailable("Text recognition needs Vision, which this guest does not have")
        }
    }

    private static func selector(_ params: [String: Any]) throws -> ElementSelector {
        try ElementSelector(
            text: optionalString(params, "text"),
            identifier: optionalString(params, "identifier"),
            role: optionalString(params, "role"),
            match: optionalString(params, "match") ?? "contains",
            index: (params["index"] as? NSNumber)?.intValue ?? 0,
        )
    }
}
