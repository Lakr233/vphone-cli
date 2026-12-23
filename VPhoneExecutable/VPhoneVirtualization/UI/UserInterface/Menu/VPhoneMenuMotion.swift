import AppKit

// MARK: - Motion Sensors

extension VPhoneMenuController {
    func buildMotionSensorsMenu() -> NSMenuItem {
        makeSubmenu("Motion Sensors", symbol: "gyroscope", [[
            makePanelItem(.accelerometer, "Accelerometer…", symbol: "move.3d"),
            makePanelItem(.magnetometer, "Magnetometer…", symbol: "safari"),
            makePanelItem(.altimeter, "Barometer & Altimeter…", symbol: "barometer"),
            makePanelItem(.gyroscope, "3D Gyroscope…", symbol: "gyroscope"),
            makePanelItem(.attitude, "Device Attitude…", symbol: "rotate.3d"),
            guest.isFoldable ? makePanelItem(.foldPosture, "Fold Posture…", symbol: "book.closed") : nil,
        ]])
    }
}
