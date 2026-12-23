import AppKit
import Foundation
import QuartzCore
import VPhoneCoreKit

extension VPhoneVirtualMachineView {
    // MARK: - Event Handling

    override var acceptsFirstResponder: Bool {
        true
    }

    override func acceptsFirstMouse(for _: NSEvent?) -> Bool {
        true
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        isGuestPaused ? nil : super.hitTest(point)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        // Ensure keyboard events route to VM view right after window attach.
        window?.makeFirstResponder(self)
        registerForDraggedTypes([.fileURL])
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let area = pointerTrackingArea {
            removeTrackingArea(area)
        }
        // Always, not only in the key window: a VM window opened behind
        // another app, or not yet clicked, should still show hover.
        let area = NSTrackingArea(
            rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .cursorUpdate, .activeAlways, .inVisibleRect], owner: self,
        )
        addTrackingArea(area)
        pointerTrackingArea = area
    }

    /// On a guest that scrolls natively the guest has a pointer of its own;
    /// it follows the mouse, so the guest sees hover as an iPad with a
    /// trackpad does.
    override func mouseMoved(with event: NSEvent) {
        guard !isGuestPaused else { return }
        guard guestPointerFollowsMouse, let control else {
            super.mouseMoved(with: event)
            // The guest went away under a following pointer: the Mac's cursor
            // comes back at once, not when the mouse next leaves the display.
            if NSCursor.current == Self.hiddenCursor {
                NSCursor.arrow.set()
            }
            return
        }
        if isMouseCaptured {
            advanceCapturedMouse(event)
        } else {
            super.mouseMoved(with: event)
        }
        if hidesHostCursor {
            Self.hiddenCursor.set()
        }
        control.movePointer(to: pointerPoint(convert(event.locationInWindow, from: nil)))
    }

    /// The device drawn around the display has no cursor of its own to set.
    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        if !isMouseCaptured, NSCursor.current == Self.hiddenCursor {
            NSCursor.arrow.set()
        }
    }

    /// The guest's pointer stands in for the Mac's over the display, so the
    /// Mac's is hidden there, as Universal Control hides it on the iPad.
    override func cursorUpdate(with event: NSEvent) {
        if hidesHostCursor {
            Self.hiddenCursor.set()
        } else {
            super.cursorUpdate(with: event)
        }
    }

    /// A captured mouse always drives the guest's pointer; otherwise it does
    /// on an iPad in the Guest Pointer mouse mode. Only a guest that takes
    /// pointer input has one to drive.
    var guestPointerFollowsMouse: Bool {
        (isMouseCaptured || (mouseMode == .pointer && isPadGuest)) && control?.supportsPointerScroll == true
    }

    /// Only in the key window: over a window in the background the Mac's
    /// cursor is the one the user is steering with.
    var hidesHostCursor: Bool {
        guestPointerFollowsMouse && window?.isKeyWindow == true
    }

    /// A cursor with nothing to draw. `NSCursor.hide()` is counted and
    /// app-wide, so it would have to be balanced on every way out of the view.
    static let hiddenCursor = NSCursor(image: NSImage(size: NSSize(width: 1, height: 1)), hotSpot: .zero)

    override func mouseDown(with event: NSEvent) {
        // Clicking the VM display should always restore keyboard focus.
        window?.makeFirstResponder(self)
        let localPoint = convert(event.locationInWindow, from: nil)
        if pressPointer(Self.primaryPointerButton, at: localPoint) {
            return
        }
        // A click is a touch, and iPadOS hides its pointer under a finger: the
        // Mac's shows where the drag is until the mouse moves freely again.
        if guestPointerFollowsMouse {
            NSCursor.arrow.set()
        }
        if beginTouch(at: localPoint) {
            return
        }
        super.mouseDown(with: event)
    }

    override func mouseDragged(with event: NSEvent) {
        if isMouseCaptured { advanceCapturedMouse(event) }
        let localPoint = convert(event.locationInWindow, from: nil)
        if dragPointer(to: localPoint) || sendTouchEvent(phase: 1, localPoint: localPoint) {
            return
        }
        super.mouseDragged(with: event)
    }

    override func mouseUp(with event: NSEvent) {
        let localPoint = convert(event.locationInWindow, from: nil)
        if releasePointer(Self.primaryPointerButton, at: localPoint) {
            if hidesHostCursor {
                Self.hiddenCursor.set()
            }
            return
        }
        if !endTouch(at: localPoint) {
            super.mouseUp(with: event)
        }
        // Bring the guest's pointer back where the finger lifted.
        if guestPointerFollowsMouse, let control {
            if hidesHostCursor {
                Self.hiddenCursor.set()
            }
            control.movePointer(to: pointerPoint(localPoint))
        }
    }

    // MARK: - Secondary Click

    /// A right click is iPadOS's secondary click: the context menu under the
    /// pointer. Where the guest's pointer follows the mouse it is that
    /// pointer's secondary button. Elsewhere the guest has a touchscreen and
    /// no pointer, so it is replayed as a touch-and-hold, which is what opens
    /// the same menu by finger. A click released before the hold registers is
    /// kept down until it has. Holding and dragging carries on as a drag, as a
    /// finger would. Device > Input > Right Click Presses Home replaces all of this
    /// with the Home press a right click was before.
    override func rightMouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        if VPhoneSecondaryClickHome.isEnabled {
            keySender?.sendHome()
            return
        }
        let localPoint = convert(event.locationInWindow, from: nil)
        if pressPointer(Self.secondaryPointerButton, at: localPoint) {
            return
        }
        finishScrollTouch()
        releaseSecondaryPress()
        // A hold is never an edge swipe, wherever it lands.
        currentTouchSwipeAim = 0
        guard sendTouchEvent(phase: 0, localPoint: localPoint) else {
            super.rightMouseDown(with: event)
            return
        }
        secondaryPressPoint = localPoint
        secondaryPressStart = ProcessInfo.processInfo.systemUptime
    }

    override func rightMouseDragged(with event: NSEvent) {
        if isMouseCaptured { advanceCapturedMouse(event) }
        if dragPointer(to: convert(event.locationInWindow, from: nil)) {
            return
        }
        guard secondaryPressPoint != nil, secondaryReleaseWork == nil else {
            super.rightMouseDragged(with: event)
            return
        }
        let localPoint = convert(event.locationInWindow, from: nil)
        secondaryPressPoint = localPoint
        sendTouchEvent(phase: 1, localPoint: localPoint)
    }

    override func rightMouseUp(with event: NSEvent) {
        if releasePointer(Self.secondaryPointerButton, at: convert(event.locationInWindow, from: nil)) {
            return
        }
        guard secondaryPressPoint != nil, secondaryReleaseWork == nil else {
            super.rightMouseUp(with: event)
            return
        }
        secondaryPressPoint = convert(event.locationInWindow, from: nil)
        let held = ProcessInfo.processInfo.systemUptime - secondaryPressStart
        let remaining = Self.secondaryClickHoldDuration - held
        guard remaining > 0 else {
            releaseSecondaryPress()
            return
        }
        let work = DispatchWorkItem { [weak self] in
            self?.releaseSecondaryPress()
        }
        secondaryReleaseWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + remaining, execute: work)
    }

    /// Lift the finger a right click put down. A new touch calls this first,
    /// so it never shares the slot with a hold still waiting to finish.
    func releaseSecondaryPress() {
        secondaryReleaseWork?.cancel()
        secondaryReleaseWork = nil
        guard let point = secondaryPressPoint else { return }
        secondaryPressPoint = nil
        sendTouchEvent(phase: 3, localPoint: point)
    }

    // MARK: - Pointer Clicks

    static let primaryPointerButton = 1
    static let secondaryPointerButton = 2

    /// The buttons Mac clicks hold down on the guest's pointer.

    /// On a guest whose pointer follows the mouse a click is that pointer's,
    /// as on an iPad with a trackpad. A touch is the wrong input there: iPadOS
    /// ignores a touch on an alert's button while the pointer hovers it, until
    /// the pointer hides itself a few seconds after it last moved.
    var clicksWithGuestPointer: Bool {
        guestPointerFollowsMouse && control?.supportsPointerButtons == true
    }

    /// Presses `button` on the guest's pointer at `localPoint`, ending any
    /// scroll or touch first. False when a click is a touch on this guest.
    func pressPointer(_ button: Int, at localPoint: NSPoint) -> Bool {
        guard clicksWithGuestPointer, let control else { return false }
        finishScrollTouch()
        if nativeScrollActive {
            endNativeScroll()
            nativeScrollMomentumDropped = true
        }
        releaseSecondaryPress()
        pointerButtons |= button
        control.setPointer(pointerPoint(localPoint), buttons: pointerButtons)
        return true
    }

    /// Moves the guest's pointer with its buttons held. False when none is.
    func dragPointer(to localPoint: NSPoint) -> Bool {
        guard pointerButtons != 0, let control else { return false }
        control.setPointer(pointerPoint(localPoint), buttons: pointerButtons)
        return true
    }

    /// Releases `button`. False when the guest's pointer is not holding it, so
    /// a release whose press was a touch lifts the finger instead.
    func releasePointer(_ button: Int, at localPoint: NSPoint) -> Bool {
        guard pointerButtons & button != 0, let control else { return false }
        pointerButtons &= ~button
        control.setPointer(pointerPoint(localPoint), buttons: pointerButtons)
        return true
    }

    // MARK: - Touches

    /// Puts a finger down at `localPoint`, after ending every other input that
    /// would fight it for the same slot. False when there is no touch path.
    @discardableResult
    func beginTouch(at localPoint: NSPoint) -> Bool {
        finishScrollTouch()
        if nativeScrollActive {
            endNativeScroll()
            nativeScrollMomentumDropped = true
        }
        releaseSecondaryPress()
        currentTouchSwipeAim = hitTestEdge(at: localPoint)
        return sendTouchEvent(phase: 0, localPoint: localPoint)
    }

    @discardableResult
    func endTouch(at localPoint: NSPoint) -> Bool {
        defer { currentTouchSwipeAim = 0 }
        return sendTouchEvent(phase: 3, localPoint: localPoint)
    }

}
