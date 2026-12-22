import AppKit
import Observation
@testable import VPhoneInterfaceKit

@Observable
@MainActor
final class InterfaceTestModel {
    var name = "a"
    var count = 0
    var isOn = false
}

/// Lets the main queue run what an observation or a sheet left on it.
@MainActor
func settle(_ milliseconds: Int = 50) async {
    try? await Task.sleep(for: .milliseconds(milliseconds))
}

/// The same, for as long as a busy machine needs to get there.
@MainActor
func settle(until isDone: () -> Bool) async {
    let deadline = ContinuousClock.now + .seconds(5)
    while !isDone(), ContinuousClock.now < deadline {
        await settle(10)
    }
}

/// Puts a controller in a window off screen and lays it out.
@MainActor
func showWindow(_ controller: NSViewController, width: CGFloat, height: CGFloat) -> NSWindow {
    _ = NSApplication.shared
    let window = NSWindow(contentViewController: controller)
    window.isReleasedWhenClosed = false
    window.setContentSize(NSSize(width: width, height: height))
    window.setFrameOrigin(NSPoint(x: -10000, y: 0))
    window.orderBack(nil)
    window.layoutIfNeeded()
    return window
}
