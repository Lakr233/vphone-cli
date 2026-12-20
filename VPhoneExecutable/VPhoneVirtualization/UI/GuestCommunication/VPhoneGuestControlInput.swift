import Darwin
import Foundation
import os
import VPhoneCoreKit

// MARK: - Input

extension VPhoneGuestControl {
    func sendHIDPress(page: UInt32, usage: UInt32) {
        sendHID(page: page, usage: usage, down: nil)
    }

    func sendHIDDown(page: UInt32, usage: UInt32, longPress: Bool = false) {
        sendHID(page: page, usage: usage, down: true, longPress: longPress)
    }

    func sendHIDUp(page: UInt32, usage: UInt32, minimumHold: Duration = .zero, longPress: Bool = false) {
        sendHID(page: page, usage: usage, down: false, minimumHold: minimumHold, longPress: longPress)
    }

    /// Lets go of every key and button the guest holds through `input.hid`
    /// and returns once the input queue has run, so the releases have reached
    /// the guest. A pause calls this first: a release sent while paused is
    /// refused, and the key would stay held after the resume. A guest that
    /// does not answer holds the pause up for no more than `limit`.
    func releaseHeldHIDKeys(within limit: Duration = .seconds(2)) async {
        let deadline = ContinuousClock.now + limit
        // Releases already queued, such as the window's for 🌐, go first, so
        // none is sent twice.
        await waitForOrderedInput(until: deadline)
        guard !heldHIDKeys.isEmpty else { return }
        for key in heldHIDKeys.keys {
            sendHIDUp(page: UInt32(key >> 32), usage: UInt32(key & 0xFFFF_FFFF))
        }
        await waitForOrderedInput(until: deadline)
    }

    func waitForOrderedInput(until deadline: ContinuousClock.Instant) async {
        guard let pending = orderedInput else { return }
        let done = Flag()
        Task { @MainActor in
            await pending.value
            done.isSet = true
        }
        while !done.isSet, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(20))
        }
    }

    func sendHID(page: UInt32, usage: UInt32, down: Bool?, minimumHold: Duration = .zero, longPress: Bool = false) {
        var params: [String: Any] = ["page": page, "usage": usage]
        if let down {
            params["down"] = down
        }
        if longPress { params["long_press"] = true }
        let key = UInt64(page) << 32 | UInt64(usage)
        let previous = orderedInput
        orderedInput = Task {
            await previous?.value
            guard !Task.isCancelled else { return }
            if down == false, minimumHold > .zero, let began = heldHIDKeys[key] {
                // Preserve a tap's duration even when the guest or transport
                // delays key-down. Timing in the view can collapse both events
                // into consecutive RPCs after the input queue catches up.
                let remaining = minimumHold - began.duration(to: .now)
                if remaining > .zero { try? await Task.sleep(for: remaining) }
            }
            guard !Task.isCancelled else { return }
            do {
                _ = try await call("input.hid", params: params)
                if down == true { heldHIDKeys[key] = .now }
                else { heldHIDKeys.removeValue(forKey: key) }
            } catch { print("[control] input.hid: \(error)") }
        }
    }

    /// `edge` is the screen edge the touch started at, in swipeAim
    /// encoding (1 top, 2 bottom, 4 right, 8 left, 0 none). A guest with
    /// `touch_edge` injects such a touch with the digitizer edge flags UIKit's
    /// screen-edge gestures (home, Control Center) require.
    func sendTouch(phase: Int, x: Double, y: Double, edge: Int = 0) {
        let name =
            switch phase {
            case 0: "down"
            case 1: "move"
            default: "up"
            }
        var params: [String: Any] = ["phase": name, "x": x, "y": y, "normalized": true]
        if edge != 0, supportsEdgeTouch {
            params["edge"] = edge
        }
        if phase == 1 {
            if let open = openTouch {
                open.params = params
                return
            }
            let open = PendingTouch(params: params)
            openTouch = open
            let previous = orderedInput
            orderedInput = Task {
                await previous?.value
                if openTouch === open {
                    openTouch = nil
                }
                guard !Task.isCancelled else { return }
                do { _ = try await call("input.touch", params: open.params) }
                catch { print("[control] input.touch: \(error)") }
            }
            return
        }
        openTouch = nil
        enqueueInput("input.touch", params: params)
    }

    /// Whether the guest can inject a touch carrying screen-edge flags, which
    /// SpringBoard's bottom-edge home gesture needs.
    var supportsEdgeTouch: Bool {
        isConnected && guestCapabilities.contains("touch_edge")
    }

    /// Whether the guest takes two fingers in one hand event. Guests that only
    /// advertise `touch` cannot: icli's single-finger `input.touch` is all they
    /// have, so a pinch has to fall back to moving one finger.
    var supportsMultiTouch: Bool {
        isConnected && guestCapabilities.contains("touch2")
    }

    /// Two fingers in one hand event, for a trackpad pinch. Coordinates are
    /// normalized 0..1 with the origin at the top-left, like `sendTouch`.
    func sendTouch2(phase: Int, x1: Double, y1: Double, x2: Double, y2: Double) {
        let name =
            switch phase {
            case 0: "down"
            case 1: "move"
            default: "up"
            }
        let params: [String: Any] = [
            "phase": name, "x1": x1, "y1": y1, "x2": x2, "y2": y2, "normalized": true,
        ]
        if phase == 1 {
            if let open = openTouch2 {
                open.params = params
                return
            }
            let open = PendingTouch(params: params)
            openTouch2 = open
            let previous = orderedInput
            orderedInput = Task {
                await previous?.value
                if openTouch2 === open {
                    openTouch2 = nil
                }
                guard !Task.isCancelled else { return }
                do { _ = try await call("input.touch2", params: open.params) }
                catch { print("[control] input.touch2: \(error)") }
            }
            return
        }
        openTouch2 = nil
        enqueueInput("input.touch2", params: params)
    }

    /// Whether the guest scrolls under a virtual pointer (`input.pointer`,
    /// `input.scroll`), as an iPad with a trackpad does.
    var supportsPointerScroll: Bool {
        isConnected && guestCapabilities.contains("pointer_scroll")
    }

    /// Whether a button held in a pointer move is a click (`input.pointer`'s
    /// `buttons`), so a Mac click can be the guest pointer's.
    var supportsPointerButtons: Bool {
        isConnected && guestCapabilities.contains("pointer_buttons")
    }

    /// Moves in flight at once. Each request is its own connection; waiting
    /// for one answer before the next put a round trip behind every move.
    static let maximumPointersInFlight = 4

    /// Puts the guest's pointer at `point`, 0...1 of the interface as shown.
    /// Not in the ordered input queue: where the pointer sits does not depend
    /// on the order of touches, and a mouse that keeps moving would hold every
    /// click behind it. Moves go out at once, numbered so that vphoned drops
    /// one that lands after a later one; past `maximumPointersInFlight` the
    /// newest position waits for the next free slot. While a button is down,
    /// or its release has not been answered, the newest position waits too: a
    /// move holds no buttons, and one numbered past a press would release it.
    func movePointer(to point: CGPoint) {
        guard pointersInFlight < Self.maximumPointersInFlight, heldPointerButtons == 0, pointerPressesQueued == 0
        else {
            pendingPointer = point
            return
        }
        let params: [String: Any] = ["x": Double(point.x), "y": Double(point.y), "seq": nextPointerSequence()]
        pointersInFlight += 1
        Task {
            _ = try? await call("input.pointer", params: params)
            pointersInFlight -= 1
            movePendingPointer()
        }
    }

    /// Puts the guest's pointer at `point` with `buttons` held, bit 0 primary
    /// and bit 1 secondary: a click that is the pointer's, as a trackpad's is,
    /// and not a touch. In the ordered input queue, after the keys and touches
    /// sent before it, so no press or release is reordered or dropped. A drag
    /// that keeps the same buttons down joins the move still waiting there,
    /// so a guest slower than the mouse gets fewer moves and loses no release.
    func setPointer(_ point: CGPoint, buttons: Int) {
        heldPointerButtons = buttons
        // A hover from before the press would land after it.
        pendingPointer = nil
        if let open = openPointerPress, open.buttons == buttons {
            open.point = point
            return
        }
        let open = PendingPointerPress(point: point, buttons: buttons)
        openPointerPress = open
        pointerPressesQueued += 1
        let previous = orderedInput
        orderedInput = Task {
            await previous?.value
            if openPointerPress === open {
                openPointerPress = nil
            }
            if !Task.isCancelled {
                let params: [String: Any] = [
                    "x": Double(open.point.x), "y": Double(open.point.y), "buttons": open.buttons,
                    "seq": nextPointerSequence(),
                ]
                do { _ = try await call("input.pointer", params: params) } catch { print("[control] input.pointer: \(error)") }
            }
            pointerPressesQueued -= 1
            movePendingPointer()
        }
    }

    func movePendingPointer() {
        guard let next = pendingPointer else { return }
        pendingPointer = nil
        movePointer(to: next)
    }

    /// Microseconds of uptime: increasing across reconnects and restarts of
    /// this process, which a guest that keeps running may still remember.
    func nextPointerSequence() -> UInt64 {
        let now = UInt64(ProcessInfo.processInfo.systemUptime * 1_000_000)
        lastPointerSequence = max(now, lastPointerSequence + 1)
        return lastPointerSequence
    }

    /// One native scroll event, in order with the other input. `delta` is in
    /// interface points with a browser wheel event's signs. `changed` deltas
    /// that arrive while one waits in the queue are added to it, so a guest
    /// slower than the trackpad gets fewer, larger deltas and loses none.
    func sendScroll(phase: String, delta: CGVector = .zero, pointer: CGPoint? = nil) {
        if phase == "changed" {
            if let open = openScroll {
                open.delta.dx += delta.dx
                open.delta.dy += delta.dy
                return
            }
            let open = PendingScroll()
            open.delta = delta
            openScroll = open
            let previous = orderedInput
            orderedInput = Task {
                await previous?.value
                if openScroll === open {
                    openScroll = nil
                }
                guard !Task.isCancelled else { return }
                let params: [String: Any] = ["phase": "changed", "dx": Double(open.delta.dx), "dy": Double(open.delta.dy)]
                do { _ = try await call("input.scroll", params: params) } catch { print("[control] input.scroll: \(error)") }
            }
            return
        }
        // A delta after this event belongs to the next scroll, not to one queued before it.
        openScroll = nil
        var params: [String: Any] = ["phase": phase]
        if let pointer {
            params["x"] = Double(pointer.x)
            params["y"] = Double(pointer.y)
        }
        enqueueInput("input.scroll", params: params)
    }

    func enqueueInput(_ method: String, params: [String: Any]) {
        let previous = orderedInput
        orderedInput = Task {
            await previous?.value
            guard !Task.isCancelled else { return }
            do { _ = try await call(method, params: params) } catch { print("[control] \(method): \(error)") }
        }
    }

    /// Calls one vphoned operation after the input events already queued, so a
    /// key or text request cannot overtake a tap sent before it.
    /// A cancellable input producer must drain first, then check that its
    /// interaction is still current immediately before submitting a new RPC.
    func waitForQueuedInput() async { await orderedInput?.value }

    func callAfterQueuedInput(_ method: String, params: [String: Any] = [:]) async throws -> [String: Any] {
        await orderedInput?.value
        return try await call(method, params: params)
    }

    /// Runs one of vphoned's fixed, non-shell diagnostic commands. The guest
    /// enforces the executable and argument limits; this wrapper keeps the
    /// response typed enough for process discovery without hiding raw output.
    func rpcAfterQueuedInput(_ method: String, params: [String: Any] = [:]) async throws -> [String: Any] {
        await orderedInput?.value
        return try await rpc(method, params: params)
    }

}
