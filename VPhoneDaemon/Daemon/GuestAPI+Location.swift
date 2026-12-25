import CoreLocation
import Foundation
import IcliKit
import ObjectiveC

extension GuestAPI {
    /// Turns the guest's Location Services switch on or off (needs
    /// `com.apple.locationd.authorizeapplications`) and returns the state read
    /// back, failing when it does not reach `enabled` within 2 s.
    static func setLocationServices(_ enabled: Bool) throws -> [String: Any] {
        guard class_getClassMethod(CLLocationManager.self, NSSelectorFromString("setLocationServicesEnabled:")) != nil else {
            throw GuestAPIError.unavailable("setLocationServicesEnabled: unavailable")
        }
        do {
            return try IcliKit.setLocationServices(enabled)
        } catch {
            throw GuestAPIError.operationFailed("Location Services did not change to \(enabled) (now \(!enabled))")
        }
    }
}
