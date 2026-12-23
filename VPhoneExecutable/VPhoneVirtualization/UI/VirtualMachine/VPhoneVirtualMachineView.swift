import AppKit
import Foundation
import QuartzCore
import VPhoneCoreKit

/// Pass-through host view holding the `CAMetalLayer` presented by `libvphone_hv.a`.
private final class VPhoneMetalHostView: NSView {
    override func hitTest(_: NSPoint) -> NSView? {
        nil
    }
}

class VPhoneVirtualMachineView: NSView {
    var keySender: VPhoneVirtualMachineKeySender?
    weak var control: VPhoneGuestControl?
    /// The session whose display this view shows and whose input it takes.
    weak var hypervisorBackend: VPhoneHypervisorBackend? {
        didSet {
            if oldValue !== hypervisorBackend {
                oldValue?.attachMetalLayer(nil)
                configureHypervisorDisplay()
            }
        }
    }
    var metalHostView: NSView?
    var metalLayer: CAMetalLayer?
    /// Whether Esc replays the back gesture (an iPhone, which has no Esc key)
    /// or reaches the guest as Esc (an iPad). See `VPhoneApplication`.
    var escapeIsBackGesture = true
    var isTVGuest = false
    /// An iPad shows a pointer of its own. An iPhone that only advertises one
    /// (`iPhonePointerEnabled`) may show none, so its pointer follows the
    /// mouse only while the mouse is captured.
    var isPadGuest = false
    var hardwareKeyboardEnabled = true
    /// While `VPhoneVirtualMachine.pause()` holds the guest, input sent to it
    /// waits and arrives all at once at the resume, where a swipe arrives as
    /// a tap. The view takes no mouse input
    /// then (keys: `VPhoneApplication.takeKeyEvent`), gives up a captured
    /// mouse, and its display dims.
    var isGuestPaused = false {
        didSet {
            alphaValue = isGuestPaused ? 0.5 : 1
            if isGuestPaused {
                setMouseCaptured(false)
            }
        }
    }
    /// Guest pixels per interface point, to turn trackpad travel into the
    /// guest's points for a native scroll.
    var screenScale: CGFloat = 3

    private(set) var isMouseCaptured = false
    var onMouseCaptureChange: ((Bool) -> Void)?
    var capturedMousePoint = NSPoint.zero
    var mouseReleaseMonitor: Any?

    /// Explicit per-window capture, never persisted or activated by a click.
    func setMouseCaptured(_ captured: Bool) {
        guard captured != isMouseCaptured else { return }
        if captured {
            guard !isGuestPaused, window?.isKeyWindow == true, control?.supportsPointerScroll == true else { return }
            finishScrollTouch()
            releaseSecondaryPress()
            endNativeScroll()
            endPinch()
            guard CGAssociateMouseAndMouseCursorPosition(0) == .success else { return }
            capturedMousePoint = NSPoint(x: bounds.midX, y: bounds.midY)
            if let screenPoint = window?.convertPoint(toScreen: convert(capturedMousePoint, to: nil)),
               let top = NSScreen.screens.first?.frame.maxY {
                CGWarpMouseCursorPosition(CGPoint(x: screenPoint.x, y: top - screenPoint.y))
            }
            isMouseCaptured = true
            Self.hiddenCursor.set()
            control?.movePointer(to: interfacePoint(capturedMousePoint))
            mouseReleaseMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                if event.keyCode == 46,
                   event.modifierFlags.intersection(.deviceIndependentFlagsMask) == [.control, .option],
                   self?.isMouseCaptured == true {
                    self?.setMouseCaptured(false)
                    return nil
                }
                return event
            }
        } else {
            if pointerButtons != 0 {
                pointerButtons = 0
                control?.setPointer(interfacePoint(capturedMousePoint), buttons: 0)
            }
            endNativeScroll()
            isMouseCaptured = false
            CGAssociateMouseAndMouseCursorPosition(1)
            NSCursor.arrow.set()
            if let monitor = mouseReleaseMonitor { NSEvent.removeMonitor(monitor) }
            mouseReleaseMonitor = nil
        }
        onMouseCaptureChange?(isMouseCaptured)
    }

    /// The move last added to `capturedMousePoint`, by its timestamp.
    var capturedMoveTimestamp: TimeInterval = -1

    func advanceCapturedMouse(_ event: NSEvent) {
        // One move can reach the view twice, through its tracking area and as
        // the window's first responder; adding its delta twice would move the
        // guest's pointer twice as far as the mouse.
        guard event.timestamp != capturedMoveTimestamp else { return }
        capturedMoveTimestamp = event.timestamp
        capturedMousePoint.x = min(bounds.maxX, max(bounds.minX, capturedMousePoint.x + event.deltaX))
        capturedMousePoint.y = min(bounds.maxY, max(bounds.minY,
            capturedMousePoint.y + (isFlipped ? event.deltaY : -event.deltaY)))
    }

    func pointerPoint(_ localPoint: NSPoint) -> CGPoint {
        interfacePoint(isMouseCaptured ? capturedMousePoint : localPoint)
    }

    /// What the mouse is over the display while it is not captured; the Device
    /// menu sets it for every window.
    var mouseMode = VPhoneGuestMouseMode.current {
        didSet {
            guard mouseMode == .touch, !isMouseCaptured else { return }
            endNativeScroll()
            if NSCursor.current == Self.hiddenCursor {
                NSCursor.arrow.set()
            }
        }
    }

    /// Whether trackpad scroll/pinch gestures are replayed as guest touches.
    var trackpadGesturesEnabled = VPhoneTrackpadGestures.isEnabled {
        didSet {
            guard !trackpadGesturesEnabled else { return }
            finishScrollTouch()
            endNativeScroll()
            endPinch()
        }
    }

    var currentTouchSwipeAim: Int = 0
    /// The touch in flight goes through vphoned. Decided when the finger goes
    /// down and kept until it lifts, so one touch never switches injection
    /// path when vphoned connects or drops in the middle of it.
    var touchViaGuest = false
    var isDragHighlightVisible = false

    /// Synthetic guest finger driven by an in-flight trackpad scroll gesture.
    var scrollTouchPoint: NSPoint?
    /// Travel accumulated before the finger is pressed down, so the large delta
    /// that trips the start threshold is not thrown away.
    var scrollPending = CGPoint.zero
    /// Travel wasted while the guest was clamping the finger to a screen edge.
    var scrollOverflow = CGPoint.zero
    /// Landing spot waiting for the re-anchor gap to elapse.
    var scrollRebasePoint: NSPoint?
    /// Uptime at which the finger was lifted to start a re-anchor.
    var scrollRebaseTime: TimeInterval = 0
    /// Uptime of the last touch update forwarded to the guest.
    var scrollLastSend: TimeInterval = 0

    /// Center and half-gap of the two synthetic fingers used for pinch gestures.
    var pinchTouchCenter: NSPoint?
    var pinchTouchRadius: CGFloat = 0

    /// A native scroll (`input.scroll`) is under way: `began` has gone out and
    /// `ended` not yet.
    var nativeScrollActive = false
    /// `ended` waiting to see whether AppKit's momentum follows the lift.
    var nativeScrollEndWork: DispatchWorkItem?
    /// A click ended the scroll; the rest of its momentum is dropped until the
    /// fingers start a new one.
    var nativeScrollMomentumDropped = false
    /// The timestamp of the scroll's first momentum event, which the fade
    /// counts from.
    var nativeScrollMomentumStart: TimeInterval?
    var pointerTrackingArea: NSTrackingArea?

    /// How long after the fingers lift a scroll waits for AppKit's momentum
    /// before it ends. Momentum starts on the next frame when it starts at all.
    static let nativeScrollMomentumWait: TimeInterval = 0.05
    /// Half-life of the fade laid over AppKit's own deceleration. The guest
    /// takes momentum as more travel of a scroll that is still open, so at
    /// the content's edge the rubber band went on stretching for the second
    /// or more AppKit's momentum lasts, and sprang back only after it.
    static let nativeScrollMomentumHalfLife: TimeInterval = 0.03
    /// Faded momentum travel, in guest points per event, below which the
    /// scroll ends and the rest of the momentum is dropped.
    static let nativeScrollMomentumStop: CGFloat = 3
    /// How long a scroll from a wheel without gesture phases stays open after
    /// its last event, as the web console does.
    static let nativeScrollIdleEnd: TimeInterval = 0.12
    /// Points per line of a wheel that scrolls in lines (no precise deltas).
    static let nativeScrollLine: CGFloat = 16

    /// Guest points travelled per point of trackpad delta. Above 1 because a
    /// single trackpad swipe produces far less travel than a finger covers on a
    /// phone screen: at 1:1 an ordinary swipe could not carry a gesture that has
    /// to travel a third of the screen (unlock, back) to completion.
    static let scrollToTouchScale: CGFloat = 1.5
    /// Bottom fraction of the window treated as the Home indicator strip. See
    /// `scrollStartPoint(for:travel:)`.
    static let homeEdgeSnapFraction: CGFloat = 0.10
    /// Travel required before a scroll gesture presses a finger down. Keeps
    /// taps and zero-travel scrolls from reaching the guest as a click.
    static let scrollStartThreshold: CGFloat = 2
    /// Minimum interval between forwarded touch updates, ~70Hz: every frame of
    /// a 60Hz trackpad gets through and a 120Hz stream is halved. Forwarding
    /// every frame outruns the guest's HID queue, which shows up as stutter and
    /// as the finger still drifting after the gesture ended. The finger's
    /// position still advances on every frame; only the events in between are
    /// dropped, and the release carries the final position.
    static let scrollMinSendInterval: TimeInterval = 1.0 / 70.0
    /// Travel the guest is known to have thrown away that triggers a re-anchor.
    static let scrollRebaseThreshold: CGFloat = 12
    /// Gap between lifting and re-pressing the finger during a re-anchor.
    /// Back-to-back events sharing a timestamp get folded into one move by the
    /// guest, which drags the swipe backwards across the whole window instead of
    /// starting a fresh touch.
    static let scrollRebaseGap: TimeInterval = 0.02
    /// Where a re-anchored finger lands, as a fraction of the window measured
    /// from the edge it ran into towards the opposite side. Fixed rather than
    /// derived from the pointer, so the travel a swipe gets is never a function
    /// of where the pointer happens to sit.
    static let scrollRebaseLandingInset: CGFloat = 0.12
    static let minPinchRadius: CGFloat = 8

    /// Where the finger a right click put down is, while it is down.
    var secondaryPressPoint: NSPoint?
    /// Uptime at which that finger was pressed.
    var secondaryPressStart: TimeInterval = 0
    /// Release waiting for the hold to register after the button came up.
    var secondaryReleaseWork: DispatchWorkItem?
    /// How long a right click holds the finger down. Long enough for the
    /// guest's touch-and-hold (about half a second) to fire, short of the
    /// longer hold that starts Home Screen editing.
    static let secondaryClickHoldDuration: TimeInterval = 0.6

    var displayPixelSize: CGSize? {
        guard let size = hypervisorBackend?.displaySize, size.0 > 0, size.1 > 0 else { return nil }
        return CGSize(width: size.0, height: size.1)
    }

    // MARK: - Metal Display

    func configureHypervisorDisplay() {
        guard let hv = hypervisorBackend else {
            metalHostView?.removeFromSuperview()
            metalHostView = nil
            metalLayer = nil
            return
        }
        if metalHostView == nil {
            wantsLayer = true
            let hostView = VPhoneMetalHostView(frame: bounds)
            hostView.autoresizingMask = [.width, .height]
            hostView.wantsLayer = true
            let layer = CAMetalLayer()
            layer.pixelFormat = .bgra8Unorm
            layer.framebufferOnly = false
            layer.contentsGravity = .resizeAspect
            layer.contentsScale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
            layer.frame = hostView.bounds
            hostView.layer = layer
            addSubview(hostView)
            metalHostView = hostView
            metalLayer = layer
        }
        hv.attachMetalLayer(metalLayer)
        hv.presentExistingFrame()
    }

    override func layout() {
        super.layout()
        if let hostView = metalHostView, let layer = metalLayer {
            hostView.frame = bounds
            layer.frame = hostView.bounds
            layer.contentsScale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
            hypervisorBackend?.presentExistingFrame()
        }
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        if let layer = metalLayer {
            layer.contentsScale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
            hypervisorBackend?.presentExistingFrame()
        }
    }

    // MARK: - Keyboard Forwarding

    override func keyDown(with event: NSEvent) {
        guard hardwareKeyboardEnabled, !isGuestPaused else { return }
        send(guestKeyboard.press(event.keyCode, isRepeat: event.isARepeat))
    }

    override func keyUp(with event: NSEvent) {
        send(guestKeyboard.release(event.keyCode))
    }

    override func flagsChanged(with event: NSEvent) {
        guard hardwareKeyboardEnabled else { return }
        let keyCode = event.keyCode
        send(guestKeyboard.changeModifier(keyCode, flags: event.modifierFlags.rawValue, acceptsPresses: !isGuestPaused))
        if keyCode == VPhoneGuestKeyboard.capsLockKeyCode {
            DispatchQueue.main.asyncAfter(deadline: .now() + VPhoneGuestKeyboard.capsLockHold) { [weak self] in
                self?.releaseCapsLock()
            }
        }
    }

    private func releaseCapsLock() {
        send(guestKeyboard.release(VPhoneGuestKeyboard.capsLockKeyCode))
    }

    /// Lets go of every key the guest still holds. The Mac sends a release only
    /// to the window with the focus, so the window calls this when it loses it.
    func releaseHeldKeys() {
        send(guestKeyboard.releaseAll())
    }

    private func send(_ events: [VPhoneGuestKeyboard.Event]) {
        for event in events {
            hypervisorBackend?.sendKey(evdevCode: event.code, down: event.isDown)
        }
    }

    // MARK: - Interaction State

    private var guestKeyboard = VPhoneGuestKeyboard()
    var pointerButtons = 0
    var clipboardSync: VPhoneClipboardSync?
    var enclosingDisplayRotation: CGFloat?
    var activePanelPixels: CGSize?
    var backGestureInFlight = false
}
