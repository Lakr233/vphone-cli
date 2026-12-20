import AppKit
import Foundation
import QuartzCore
import VPhoneCoreKit

extension VPhoneVirtualMachineView {
    // MARK: - Trackpad Gestures

    /// Replay a trackpad scroll as a guest finger that presses under the pointer
    /// and follows the physical direction of the gesture.
    override func scrollWheel(with event: NSEvent) {
        // A captured mouse scrolls the guest whatever the trackpad switch says;
        // its scrolls have nowhere else to go.
        if guestPointerFollowsMouse, isMouseCaptured || trackpadGesturesEnabled, let control {
            scrollNatively(event, control: control)
            return
        }
        guard trackpadGesturesEnabled, event.hasPreciseScrollingDeltas else {
            super.scrollWheel(with: event)
            return
        }
        // A pinch in flight owns both fingers; interleaving it with a synthetic
        // drag leaves the guest with conflicting touches and no gesture at all.
        guard pinchTouchCenter == nil else { return }

        // Inertia is synthesised by AppKit once the fingers have left the
        // trackpad. The guest decelerates on its own when the finger lifts, so
        // replaying the momentum stream just drags on after the user stopped.
        guard event.momentumPhase.isEmpty else {
            finishScrollTouch()
            return
        }

        // Complete a re-anchor whose gap has elapsed before this event is
        // applied, so the finger is down again when its travel lands. Travel
        // banked during the gap is replayed against the fresh touch.
        if let point = scrollRebasePoint, hasScrollRebaseGapElapsed() {
            scrollRebasePoint = nil
            beginScrollTouch(at: point)
            flushScrollPending()
        }

        let delta = scrollDelta(of: event)
        let pointer = convert(event.locationInWindow, from: nil)

        switch event.phase {
        case .began, .mayBegin:
            // A new gesture supersedes whatever was still in flight.
            finishScrollTouch()
            followScrollDelta(delta, pointer: pointer)
        case .ended, .cancelled:
            followScrollDelta(delta, pointer: pointer)
            finishScrollTouch()
        default:
            // Devices without gesture phases (e.g. Magic Mouse) report plain
            // deltas and never end the gesture, so press, drag and release each
            // event instead of leaving a finger down between them.
            followScrollDelta(delta, pointer: pointer)
            if event.phase.isEmpty {
                finishScrollTouch()
            }
        }
    }

    /// Scroll the guest the way an iPad with a trackpad scrolls: the view under
    /// its pointer moves by the gesture's travel, and AppKit's momentum is sent
    /// as more travel, since the guest does not decelerate after `ended`. The
    /// momentum is faded, so a swipe runs on for a shorter way than in a Mac
    /// app and the scroll ends soon after the fingers lift.
    func scrollNatively(_ event: NSEvent, control: VPhoneGuestControl) {
        nativeScrollEndWork?.cancel()
        nativeScrollEndWork = nil
        let momentum = !event.momentumPhase.isEmpty
        if momentum, nativeScrollMomentumDropped {
            return
        }
        if event.phase == .began {
            // A new gesture: whatever was still running on is over.
            nativeScrollMomentumDropped = false
            endNativeScroll()
        }
        var delta = nativeScrollDelta(of: event)
        if momentum {
            let start = nativeScrollMomentumStart ?? event.timestamp
            nativeScrollMomentumStart = start
            let fade = pow(0.5, (event.timestamp - start) / Self.nativeScrollMomentumHalfLife)
            delta = CGVector(dx: delta.dx * fade, dy: delta.dy * fade)
            if delta != .zero, hypot(delta.dx, delta.dy) < Self.nativeScrollMomentumStop {
                endNativeScroll()
                nativeScrollMomentumDropped = true
                return
            }
        }
        if !nativeScrollActive, delta != .zero {
            nativeScrollActive = true
            control.sendScroll(phase: "began", pointer: pointerPoint(convert(event.locationInWindow, from: nil)))
        }
        if nativeScrollActive, delta != .zero {
            control.sendScroll(phase: "changed", delta: delta)
        }
        if momentum {
            if event.momentumPhase.contains(.ended) || event.momentumPhase.contains(.cancelled) {
                endNativeScroll()
            }
        } else if event.phase.contains(.ended) || event.phase.contains(.cancelled) {
            scheduleNativeScrollEnd(after: Self.nativeScrollMomentumWait)
        } else if event.phase.isEmpty {
            // A wheel without gesture phases never says when it stops.
            scheduleNativeScrollEnd(after: Self.nativeScrollIdleEnd)
        }
    }

    func scheduleNativeScrollEnd(after delay: TimeInterval) {
        guard nativeScrollActive else { return }
        let work = DispatchWorkItem { [weak self] in
            self?.endNativeScroll()
        }
        nativeScrollEndWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    func endNativeScroll() {
        nativeScrollEndWork?.cancel()
        nativeScrollEndWork = nil
        nativeScrollMomentumStart = nil
        guard nativeScrollActive else { return }
        nativeScrollActive = false
        control?.sendScroll(phase: "ended")
    }

    /// The event's travel in guest interface points, with a browser wheel
    /// event's signs (positive y toward the end of the content), which is the
    /// opposite of AppKit's. Natural scrolling is already in both. The travel
    /// is the window's, and the window shows the interface upright, so it
    /// needs no turning; one window point is as many guest points as the drawn
    /// display is smaller than the guest's.
    func nativeScrollDelta(of event: NSEvent) -> CGVector {
        let unit = event.hasPreciseScrollingDeltas ? 1 : Self.nativeScrollLine
        let geometry = displayGeometry
        let pixels = displayPixelSize ?? .zero
        var scale: CGFloat = 1
        if pixels.width > 0, geometry.displayRect.width > 0, screenScale > 0 {
            scale = pixels.width / screenScale / geometry.displayRect.width
        }
        return CGVector(dx: -event.scrollingDeltaX * unit * scale, dy: -event.scrollingDeltaY * unit * scale)
    }

    /// A view point as `input.pointer` takes it: 0...1 of the interface as the
    /// window shows it, from the top-left corner.
    func interfacePoint(_ localPoint: NSPoint) -> CGPoint {
var panel = normalizeCoordinate(localPoint)
        if let active = activePanelPixels, let backing = displayPixelSize,
           active.width > 0, active.height > 0 {
            panel.x *= backing.width / active.width
            panel.y *= backing.height / active.height
        }
        let unit = CGSize(width: 1, height: 1)
        let screen = screenOrientation.screenPoint(fromPanel: CGPoint(x: panel.x, y: 1 - panel.y), panel: unit)
        return CGPoint(x: min(max(screen.x, 0), 1), y: min(max(1 - screen.y, 0), 1))
    }

    /// Replay a trackpad pinch as two guest fingers spreading or closing around
    /// the pointer position.
    override func magnify(with event: NSEvent) {
        guard trackpadGesturesEnabled else {
            super.magnify(with: event)
            return
        }
        // A native scroll and a pinch never overlap, like a synthetic drag and one.
        endNativeScroll()
        // A synthetic drag owns the touch surface; ignoring the pinch keeps the
        // guest from seeing one- and two-finger touches interleaved.
        guard scrollTouchPoint == nil else { return }

        if event.phase == .began || pinchTouchCenter == nil {
            beginPinch(at: convert(event.locationInWindow, from: nil))
        }
        if pinchTouchCenter != nil {
            applyPinch(magnification: event.magnification)
        }
        if event.phase == .ended || event.phase == .cancelled {
            endPinch()
        }
    }

    /// Apply one trackpad delta to the synthetic finger, pressing it down first
    /// once the gesture has clearly become a drag.
    func followScrollDelta(_ delta: CGPoint, pointer: NSPoint) {
        guard delta != .zero else { return }
        // A re-anchor is mid-flight: the finger is deliberately up for the gap.
        // Bank the travel instead of dropping it, otherwise a fast swipe would
        // silently lose distance to every re-press.
        guard scrollRebasePoint == nil else {
            scrollPending.x += delta.x
            scrollPending.y += delta.y
            return
        }

        guard scrollTouchPoint != nil else {
            scrollPending.x += delta.x
            scrollPending.y += delta.y
            guard hypot(scrollPending.x, scrollPending.y) >= Self.scrollStartThreshold else {
                return
            }
            let carry = scrollPending
            scrollPending = .zero
            let start = scrollStartPoint(for: pointer, travel: carry)
            beginScrollTouch(at: start.point, swipeAim: start.swipeAim)
            if scrollTouchPoint != nil {
                moveScrollTouch(by: carry)
            }
            return
        }

        moveScrollTouch(by: delta)
    }

    /// Trackpad deltas expressed in the physical direction of the gesture so the
    /// synthetic finger follows the user's fingers.
    ///
    /// AppKit flips the deltas when natural scrolling is on. The two axes do not
    /// share a baseline: on hardware the vertical axis came out matching the
    /// fingers while the horizontal axis was mirrored, hence the extra sign on
    /// x. This is the one place the convention lives.
    ///
    /// The deltas are the window's; the finger moves on the panel, which the
    /// window shows turned when the guest is sideways. Unturned, a vertical
    /// swipe on a landscape guest dragged the finger across it, into the
    /// panel's edge, where the re-anchor pressed it down again as a tap.
    func scrollDelta(of event: NSEvent) -> CGPoint {
        var dx = -event.scrollingDeltaX
        var dy = event.scrollingDeltaY
        if event.isDirectionInvertedFromDevice {
            dx = -dx
            dy = -dy
        }
        return screenOrientation.panelVector(
            fromScreen: CGPoint(x: dx * Self.scrollToTouchScale, y: dy * Self.scrollToTouchScale),
        )
    }

    /// How the window shows the panel: this view is turned with the guest's
    /// interface, and keeps its portrait bounds.
    var screenOrientation: VPhoneDisplayOrientation {
        VPhoneDisplayOrientation(viewRotation: enclosingDisplayRotation ?? frameCenterRotation)
    }

    /// Where to press the synthetic finger: the pointer, except for an upward
    /// swipe that starts inside the Home indicator strip, which is pressed at
    /// the very bottom edge instead.
    ///
    /// The guest only treats an upward gesture as unlock / home when the touch
    /// *begins* inside that strip; the same swipe starting a few points higher
    /// is an ordinary drag, which is why unlocking worked with the pointer
    /// parked on the bar and stopped as soon as it moved up a little. Snapping
    /// only in that strip keeps the rest of the window usable for scrolling.
    ///
    /// Up and the bottom strip are the window's, which is the interface's: on
    /// a sideways guest the Home indicator runs along a long side of the panel.
    ///
    /// The snapped touch is also marked as starting at the bottom edge
    /// (`swipeAim`): the guest's edge-pan recognizers ignore a touch that
    /// begins at the edge but does not carry the edge flags.
    func scrollStartPoint(for pointer: NSPoint, travel: CGPoint) -> (point: NSPoint, swipeAim: Int) {
        let orientation = screenOrientation
        let screenTravel = orientation.screenVector(fromPanel: travel)
        let screenPointer = orientation.screenPoint(fromPanel: pointer, panel: bounds.size)
        let screenHeight = orientation.displayedSize(panel: bounds.size).height
        guard screenTravel.y > abs(screenTravel.x),
              screenPointer.y <= screenHeight * Self.homeEdgeSnapFraction
        else { return (pointer, 0) }
        let point = orientation.panelPoint(fromScreen: CGPoint(x: screenPointer.x, y: 0), panel: bounds.size)
        // The interface's bottom is a panel edge; on a sideways guest it is a
        // long side of the panel, which is what the digitizer reports.
        return (point, hitTestEdge(at: clampedTouchPoint(point)))
    }

    /// Press the synthetic finger down at `point`, so the drag starts where the
    /// user is pointing.
    func beginScrollTouch(at point: NSPoint, swipeAim: Int = 0) {
        releaseSecondaryPress()
        currentTouchSwipeAim = swipeAim
        let start = clampedTouchPoint(point)
        scrollTouchPoint = start
        scrollLastSend = 0
        if !sendTouchEvent(phase: 0, localPoint: start) {
            scrollTouchPoint = nil
        }
    }

    func moveScrollTouch(by delta: CGPoint) {
        guard let current = scrollTouchPoint else { return }
        // The finger is allowed to leave the window rather than being pinned to
        // the edge. `boundedScrollTouch` is only a guard against a stuck gesture
        // running away.
        let target = boundedScrollTouch(
            NSPoint(x: current.x + delta.x, y: current.y + delta.y),
        )
        guard target != current else { return }

        scrollTouchPoint = target

        // Past the edge the guest clamps the touch to the screen and stops
        // following it, so this travel no longer scrolls anything no matter how
        // much of it accumulates here. Bank it and re-anchor: otherwise a swipe
        // dies part-way through — how far it gets decided by where the pointer
        // happened to be — and the pinned finger is read as a long press.
        if isPastScrollEdge(target) {
            scrollOverflow.x += delta.x
            scrollOverflow.y += delta.y
            if hypot(scrollOverflow.x, scrollOverflow.y) >= Self.scrollRebaseThreshold {
                rebaseScrollTouch()
            }
            return
        }

        scrollOverflow = .zero
        // Advance the finger on every frame but forward events at most at
        // `scrollMinSendInterval`; the release below carries the final position.
        let now = ProcessInfo.processInfo.systemUptime
        guard now - scrollLastSend >= Self.scrollMinSendInterval else { return }
        scrollLastSend = now
        sendTouchEvent(phase: 1, localPoint: target, allowOutside: true)
    }

    /// Lift the finger where it ran out of window and press it back down near
    /// the opposite side, so the rest of the same swipe keeps scrolling. The
    /// landing spot is a fraction of the window rather than anything derived
    /// from the pointer, which is what stops a swipe from being limited by where
    /// the pointer sits: every re-anchor hands back nearly a full window of
    /// travel in the direction of the swipe.
    func rebaseScrollTouch() {
        guard let current = scrollTouchPoint else { return }
        let overflow = scrollOverflow
        scrollOverflow = .zero
        guard overflow != .zero else { return }

        let inset = Self.scrollRebaseLandingInset
        let landing = clampedTouchPoint(
            NSPoint(
                x: overflow.x > 0
                    ? bounds.width * inset
                    : overflow.x < 0 ? bounds.width * (1 - inset) : current.x,
                y: overflow.y > 0
                    ? bounds.height * inset
                    : overflow.y < 0 ? bounds.height * (1 - inset) : current.y,
            ),
        )
        guard landing != clampedTouchPoint(current) else { return }

        // The gap matters: back-to-back events sharing a timestamp are folded
        // into a single move by the guest, which drags the swipe backwards
        // across the window instead of starting a fresh touch. The re-press is
        // completed on the next scroll event once the gap has elapsed.
        scrollTouchPoint = nil
        scrollRebasePoint = landing
        scrollRebaseTime = ProcessInfo.processInfo.systemUptime
        sendTouchEvent(phase: 3, localPoint: clampedTouchPoint(current))
        // The re-press lands inside the window: an ordinary touch.
        currentTouchSwipeAim = 0
    }

    func hasScrollRebaseGapElapsed() -> Bool {
        ProcessInfo.processInfo.systemUptime - scrollRebaseTime >= Self.scrollRebaseGap
    }

    /// Replay travel that arrived while the finger was up for a re-anchor.
    func flushScrollPending() {
        guard scrollTouchPoint != nil, scrollPending != .zero else { return }
        let carry = scrollPending
        scrollPending = .zero
        moveScrollTouch(by: carry)
    }

    /// Whether the finger has left the window, where the guest stops following
    /// its position.
    func isPastScrollEdge(_ point: NSPoint) -> Bool {
        point.x <= 0 || point.y <= 0 || point.x >= bounds.width || point.y >= bounds.height
    }

    func finishScrollTouch() {
        scrollPending = .zero
        scrollOverflow = .zero
        scrollRebasePoint = nil
        guard let point = scrollTouchPoint else { return }
        scrollTouchPoint = nil
        // Release where the finger actually is, even if that is off-screen, so
        // the guest does not see it snap back to the edge on the way up.
        sendTouchEvent(phase: 3, localPoint: point, allowOutside: true)
        currentTouchSwipeAim = 0
    }

    func beginPinch(at center: NSPoint) {
        endPinch()
        releaseSecondaryPress()
        pinchTouchCenter = clampedTouchPoint(center)
        pinchTouchRadius = Self.initialPinchRadius(in: bounds)
        sendPinchTouch(phase: 0)
    }

    func applyPinch(magnification: CGFloat) {
        let radius = pinchTouchRadius * (1 + magnification)
        pinchTouchRadius = min(max(radius, Self.minPinchRadius), Self.maxPinchRadius(in: bounds))
        sendPinchTouch(phase: 1)
    }

    func endPinch() {
        guard pinchTouchCenter != nil else { return }
        sendPinchTouch(phase: 3)
        pinchTouchCenter = nil
        pinchTouchRadius = 0
    }

    /// The two fingers sit side by side as the window shows the panel.
    func sendPinchTouch(phase: Int) {
        guard let center = pinchTouchCenter else { return }
        let offset = screenOrientation.panelVector(fromScreen: CGPoint(x: pinchTouchRadius, y: 0))
        let points = [
            clampedTouchPoint(NSPoint(x: center.x - offset.x, y: center.y - offset.y)),
            clampedTouchPoint(NSPoint(x: center.x + offset.x, y: center.y + offset.y)),
        ]
        sendTouchEvent(phase: phase, localPoints: points, swipeAim: 0)
    }

    static func initialPinchRadius(in bounds: CGRect) -> CGFloat {
        max(minPinchRadius, min(bounds.width, bounds.height) * 0.15)
    }

    static func maxPinchRadius(in bounds: CGRect) -> CGFloat {
        max(initialPinchRadius(in: bounds), min(bounds.width, bounds.height) * 0.45)
    }

}
