import AppKit

// MARK: - Motion Sensors

extension VPhoneMenuController {
    func buildMotionSensorsMenu() -> NSMenuItem {
        let item = NSMenuItem(title: "Motion Sensors", action: nil, keyEquivalent: "")
        let menu = NSMenu(title: "Motion Sensors")
        menu.autoenablesItems = false
        menu.addItem(makePanelItem(.accelerometer, "Accelerometer", keyEquivalent: "", symbol: "move.3d"))
        menu.addItem(makePanelItem(.magnetometer, "Magnetometer", keyEquivalent: "", symbol: "safari"))
        menu.addItem(makePanelItem(.altimeter, "Barometer & Altimeter", keyEquivalent: "", symbol: "barometer"))
        menu.addItem(makePanelItem(.gyroscope, "3D Gyroscope", keyEquivalent: "", symbol: "gyroscope"))
        menu.addItem(makePanelItem(.attitude, "Device Attitude", keyEquivalent: "", symbol: "rotate.3d"))
        menu.addItem(makePanelItem(.foldPosture, "Fold Posture", keyEquivalent: "", symbol: "book.closed"))
        item.submenu = menu
        return item
    }
}
