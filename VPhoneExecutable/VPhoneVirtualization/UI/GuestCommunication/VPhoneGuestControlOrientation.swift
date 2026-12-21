import Darwin
import Foundation
import os
import VPhoneCoreKit

// MARK: - Orientation, Fold & Setup Observers

extension VPhoneGuestControl {
    func cancelOrientationExpiry() {
        orientationExpiry?.cancel()
        orientationExpiry = nil
    }

    func forgetOrientation() {
        cancelOrientationExpiry()
        interfaceOrientation = nil
        deviceOrientation = nil
    }


    /// Takes the interface and device orientation from a `display.orientation`
    /// reply. A null interface reading (SpringBoard not answering) leaves the
    /// interface where it was.
    func followOrientation(_ reading: [String: Any]) {
        deviceOrientation = (reading["device_degrees"] as? NSNumber)
            .flatMap { VPhoneDisplayOrientation(degrees: $0.intValue) }
        if let degrees = (reading["degrees"] as? NSNumber)?.intValue,
           let orientation = VPhoneDisplayOrientation(degrees: degrees) {
            interfaceOrientation = orientation
        }
    }


    func observeInterfaceOrientation(_ observer: @escaping (VPhoneDisplayOrientation?) -> Void) {
        orientationObservers.append(observer)
    }


    func observeFoldAngle(_ observer: @escaping (Double?, Double) -> Void) {
        foldObservers.append(observer)
    }


    func observeFoldPosition(_ observer: @escaping (VPhoneFoldPosition?) -> Void) {
        foldPositionObservers.append(observer)
    }


    func observeSetupAssistantPending(_ observer: @escaping (Bool) -> Void) {
        setupAssistantObservers.append(observer)
    }


    /// Turns the guest to the first of `candidates` it accepts, a refused one
    /// moving straight on to the next. When every one is refused, the last
    /// refusal is thrown.
    ///
    /// A guest that publishes its device orientation keeps the device turned
    /// when the interface does not follow, so `deviceOrientation` takes each
    /// candidate at once, and the interface (and with it the window) turns
    /// only once the guest's own reading shows it turning: a refused turn
    /// leaves the window where it is instead of turning it there and back.
    /// Any other guest is answered only once its interface has settled, so
    /// each candidate is set before the guest is asked, the window turning
    /// with the guest, and a refusal puts the orientation from before back.
    ///
    /// A rotation started while another one waits for the guest supersedes
    /// it: the older one's answer, arriving after, changes nothing.
    func rotate(toFirstOf candidates: [VPhoneDisplayOrientation]) async throws {
        guard isConnected else { throw ControlError.notConnected }
        let connection = connectionGeneration
        let previous = interfaceOrientation
        let watchesGuest = deviceOrientation != nil
        rotationGeneration &+= 1
        let generation = rotationGeneration
        let isLatest: @MainActor () -> Bool = {
            generation == self.rotationGeneration && connection == self.connectionGeneration
        }
        pendingRotations += 1
        defer { pendingRotations -= 1 }
        var refusal: Error = ControlError.protocolError("no orientation to rotate to")
        for orientation in candidates {
            guard connection == connectionGeneration else { throw ControlError.notConnected }
            var watch: Task<Void, Never>?
            if watchesGuest {
                deviceOrientation = orientation
                watch = Task { await self.followInterface(turningTo: orientation, while: isLatest) }
            } else {
                interfaceOrientation = orientation
            }
            do {
                _ = try await call("display.rotation", params: ["orientation": String(orientation.rawValue)])
                watch?.cancel()
                if isLatest() { interfaceOrientation = orientation }
                return
            } catch {
                watch?.cancel()
                print("[rotate] \(orientation) refused: \(error)")
                refusal = error
            }
        }
        guard isLatest() else { throw refusal }
        if watchesGuest {
            // The window turned only if the guest did, so nothing is put
            // back; the guest's reading says where the device ended up.
            if let reading = try? await call("display.orientation"), isLatest() {
                followOrientation(reading)
            }
        } else {
            interfaceOrientation = previous
        }
        throw refusal
    }


    /// Reads the guest's interface orientation until it shows `target`, and
    /// turns the window then. `display.rotation` answers only after the turn
    /// has settled, and the interface starts turning well before that.
    func followInterface(turningTo target: VPhoneDisplayOrientation, while isLatest: @escaping @MainActor () -> Bool) async {
        while !Task.isCancelled {
            let degrees = try? await (call("display.orientation")["degrees"] as? NSNumber)?.intValue
            if Task.isCancelled || !isLatest() { return }
            if degrees == target.rawValue {
                interfaceOrientation = target
                return
            }
            try? await Task.sleep(for: .milliseconds(50))
        }
    }

}
