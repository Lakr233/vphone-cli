import Foundation
import IcliKit
import IcliSystem
import VphonedNative

// MARK: - Device, Display, Audio, Network

extension GuestAPI {
    private static let rotationLock = NSLock()

    /// `kern.osversion` for `device.info`, empty when it cannot be read.
    static func iosBuild() -> String { systemBuildVersion ?? "" }

    static func executeDevice(_ m: DeviceMethod, _ params: [String: Any]) throws -> [String: Any] {
        switch m {
        case .deviceInfo:
            var info = try collectDeviceSnapshot()
            info["jailbreak"] = jailbreakInfo()
            info["network"] = networkInfo()
            info["screen"] = activeScreenState(lock: info["lock"] as? [String: Any])
            info["rotation"] = rotationInfo()
            info["brightness"] = brightnessState()
            info["volume"] = volume()
            info["low_power_mode"] = (try? lowPowerMode()) ?? [:]
            info["developer_mode"] = GuestDeveloperModeSnapshot.shared.current()
            info["agent"] = ["binary_hash": binaryHash, "pid": getpid()]
            info["device_name"] = deviceNameInfo()
            info["ios_build"] = iosBuild()
            info["udid"] = effectiveUDID()
            return info
        case .deviceNetwork:
            return networkInfo()
        case .networkIpv4Get:
            return try networkIPv4(interface: optionalString(params, "interface") ?? "en0")
        case .networkIpv4Set:
            let updated = try setNetworkIPv4(interface: optionalString(params, "interface") ?? "en0", params)
            invalidateNetworkAddressCache()
            return updated
        case .networkResolve:
            let port = (params["port"] as? NSNumber).map(\.intValue)
            let family: Int32 = switch optionalString(params, "family") {
            case "ipv4": AF_INET
            case "ipv6": AF_INET6
            default: AF_UNSPEC
            }
            return try resolveHost(
                string(params, "host"), family: family, port: port,
                firstOnly: params["first_only"] as? Bool ?? false,
                timeout: number(params, "timeout_ms", default: 5000) / 1000,
            )
        case .networkStaticNamesGet:
            return GuestStaticNames.describe()
        case .networkStaticNamesSet:
            return try GuestStaticNames.set(params["entries"] as? [[String: Any]] ?? [])
        case .networkHostnameGet:
            return try networkHostName()
        case .networkHostnameSet:
            // An absent or null name puts back the one vphoned replaced.
            return try setNetworkHostName(params["local_host_name"] as? String)
        case .deviceNameGet:
            return deviceNameState()
        case .deviceNameSet:
            // An absent or null name gives the guest its own back.
            let name = params["name"].flatMap { $0 is NSNull ? nil : $0 }
            guard name == nil || name is String else {
                throw GuestAPIError.invalidRequest("name must be a string or null")
            }
            return try setDeviceName(name as? String)
        case .deviceIoreg:
            return try GuestAPIError.inBandFailure(
                ioregistry(plane: optionalString(params, "plane") ?? "IOService"), as: { .operationFailed($0) },
            )
        case .deviceInputDevices:
            return vp_hid_input_devices()
        case .deviceDisplays:
            return ["displays": vp_display_probe()]
        case .displayModes:
            return vp_display_modes()
        case .displayLayout:
            return vp_display_layout()
        case .displayMetrics:
            return GuestDisplayMetrics.report(from: vp_display_layout())
        case .displayCaptureActive:
            return vp_display_capture_active()
        case .displayExternalStatus:
            return try GuestAPIError.inBandFailure(vp_external_display_status(), as: { .unavailable($0) })
        case .displayExternalDiagnostics:
            return try GuestAPIError.inBandFailure(vp_external_display_diagnostics(), as: { .operationFailed($0) })
        case .displayExternalConfigure:
            guard let enabled = params["enabled"] as? Bool else {
                throw GuestAPIError.invalidRequest("enabled must be a boolean")
            }
            let width = params["width"] as? Int ?? 1920
            let height = params["height"] as? Int ?? 1080
            let result = vp_external_display_configure(enabled, width, height)
            guard result["ok"] as? Bool == true else {
                throw GuestAPIError.operationFailed(
                    result["error"] as? String ?? "External display configuration failed"
                )
            }
            return result
        case .displayExternalFrame:
            var error: NSString?
            guard let data = vp_external_display_frame(&error) else {
                throw GuestAPIError.operationFailed(error as String? ?? "External display capture failed")
            }
            return ["mime_type": "image/jpeg", "data": data.base64EncodedString()]
        case .deviceEnvironment:
            return try environmentReport()
        case .deviceBasebin:
            return try compareBaseBin(bundled: optionalString(params, "archive"))
        case .displayBrightness:
            if params["value"] != nil {
                let value = try requiredNumber(params, "value")
                if GuestScreenUnlock.screenIsOff {
                    throw IcliError.unavailable("The display is off; wake the screen before changing brightness.")
                }
                try setBrightness(value)
            }
            return brightnessState()
        case .displayRotation:
            rotationLock.lock()
            defer { rotationLock.unlock() }
            if let orientation = optionalString(params, "orientation"), vp_devicehub_is_foldable() {
                return try setFoldableRotation(orientation)
            }
            if let orientation = optionalString(params, "orientation") {
                // Preserve the physical pose across SpringBoard relaunches.
                // CoreMotion's app pose provider cannot feed this HID sink.
                guard vp_accelerometer_get()["provider_running"] as? Bool == true else {
                    return try setRotationWithoutPose(orientation)
                }
                guard vp_accelerometer_set_orientation(orientation) else {
                    throw GuestAPIError.operationFailed("Could not publish the accelerometer orientation")
                }
                // The device is turned now, and stays turned whatever the
                // interface does, as a real one held that way: SpringBoard
                // turns the interface to it by itself once the app in front
                // supports it, the rotation lock comes off or the screen comes
                // on. The request below only makes the turn prompt and tells
                // whether the interface followed.
                //
                // With the screen off SpringBoard refuses every orientation,
                // and the refused request still turns iPadOS's pointer: the
                // interface stayed portrait and the mouse ran backwards. So
                // the screen-off case is left to the pose alone. Asking again
                // for the interface's own orientation would turn the pointer
                // back, but SpringBoard then holds that orientation until the
                // device turns again, and stops following the pose.
                if GuestScreenUnlock.screenIsOff {
                    throw IcliError.unavailable(
                        "The screen is off; the device stays turned and the interface turns to it when the screen comes on.")
                }
                return try setRotation(orientation)
            }
            var rotation = rotationInfo()
            rotation["accelerometer"] = vp_accelerometer_get()
            return rotation
        case .displayOrientation:
            return interfaceOrientation()
        case .displayPosture:
            return try setDevicePose(params)
        case .displayPose:
            return vp_device_pose_get()
        case .displayRotationLock:
            rotationLock.lock()
            defer { rotationLock.unlock() }
            guard let locked = params["locked"] as? Bool else {
                throw GuestAPIError.invalidRequest("locked must be true or false")
            }
            return try setRotationLock(locked)
        case .displayAutoLock:
            return GuestLockScreenIdle.describe()
        case .displayAutoLockSet:
            guard let seconds = (params["seconds"] as? NSNumber)?.intValue else {
                throw GuestAPIError.invalidRequest("seconds must be an integer")
            }
            return try GuestLockScreenIdle.setAutoLockSeconds(seconds)
        case .screenUnlock:
            return try GuestScreenUnlock.unlock(
                passcode: optionalString(params, "passcode"),
                timeout: number(params, "timeout_ms", default: 10000) / 1000,
            )
        case .audioVolume:
            let category = optionalString(params, "category") ?? "Audio/Video"
            if params["value"] != nil {
                return try setVolume(requiredNumber(params, "value"), category: category)
            }
            return ["volume": volume(category), "category": category]
        case .audioState:
            return try audioState()
        case .networkCapture:
            let seconds = number(params, "seconds", default: 5)
            return try capturePackets(
                seconds: seconds,
                interface: optionalString(params, "interface") ?? "en0",
                filter: optionalString(params, "filter"),
            )
        case .securitySslKillswitch:
            return GuestSSLKillswitch.status()
        case .securitySslKillswitchSet:
            return try GuestSSLKillswitch.set(params, respring: { respringResult() })
        case .securityCaInstall:
            return try GuestSecurityCADispatch.install(params)
        case .securityCaRemove:
            return try GuestSecurityCADispatch.remove(params)
        case .securityCaList:
            return try GuestSecurityCADispatch.list()
        case .diagnosticsSelfTest:
            return try runSelfTests()
        case .notifyPost:
            let state = try params["state"].map(notificationState)
            return try postDarwinNotification(string(params, "name"), state: state)
        case .notifyState:
            return try darwinNotificationState(string(params, "name"))
        }
    }

    /// `display.rotation` on a guest without the gravity provider: the
    /// request alone turns the interface, and a refused one is undone. A
    /// refused request still turns iPadOS's pointer (with the screen off, an
    /// upside-down request left the interface portrait and the pointer upside
    /// down, so the mouse ran backwards); asking again for the interface's
    /// own orientation turns it back.
    private static func setRotationWithoutPose(_ orientation: String) throws -> [String: Any] {
        let previousInterface = interfaceRotationDegrees()
        do {
            return try setRotation(orientation)
        } catch {
            if let previousInterface {
                _ = try? setRotation(String(previousInterface))
            }
            throw error
        }
    }

    /// Reads SpringBoard directly; the UIScreen path can abort before display registration.
    /// A foldable guest adds the angle its hinge rests at, so a host polling
    /// the orientation also follows folds it did not ask for (Xcode's
    /// DeviceHub).
    private static func interfaceOrientation() -> [String: Any] {
        var reply: [String: Any] = [
            "degrees": interfaceRotationDegrees().map { $0 as Any } ?? NSNull(),
            "source": "springboard",
        ]
        // The way the device is held, in the interface degrees that match it.
        // It differs from `degrees` while the app in front or the rotation
        // lock keeps the interface from following. The gravity provider
        // publishes it, except on a foldable, which does not turn by gravity.
        guard vp_devicehub_is_foldable() else {
            let accelerometer = vp_accelerometer_get()
            if accelerometer["provider_running"] as? Bool == true,
               let pose = accelerometer["degrees"] as? Int {
                reply["device_degrees"] = pose
            }
            return reply
        }
        let snapshot = vp_device_pose_get()
        if let angle = GuestFoldedDevice.angle(hinge: vp_hinge_get(), pose: { snapshot }) {
            reply["fold_angle"] = angle
            if let orientation = GuestFoldedDevice.orientation(pose: snapshot) {
                reply["device_degrees"] = GuestFoldedDevice.interfaceDegrees(
                    for: orientation, closed: hingeState(for: angle) == 1
                )
            }
        }
        // The window covers the panel while it is off: coming on, it shows
        // its last frame from before until the guest draws again. The
        // always-on Lock Screen keeps the panel on, so it stays shown.
        reply["screen_off"] = GuestScreenUnlock.panelIsDark
        return reply
    }

    /// The angle the virtual hinge holds, which every fold leaves it at, or
    /// the one a guest that was never folded started in; nil on a guest that
    /// does not fold.
    static func settledFoldAngle() -> Double? {
        guard vp_devicehub_is_foldable() else { return nil }
        return GuestFoldedDevice.angle(hinge: vp_hinge_get(), pose: vp_device_pose_get)
    }

    // MARK: Device pose

    /// CoreMotion's magic-pose values, by name. SpringBoard derives the hinge
    /// angle from the hinge state with a five-entry table, so the hinge stops
    /// at "open" (open, ambiguous); "transitioning" is not accepted.
    static let poseHingeStates = ["ambiguous": 0, "closed": 1, "partially-open": 2, "open-flat": 3, "open": 4]
    static let poseOrientations = [
        "ambiguous": 0, "portrait": 1, "upside-down": 2, "landscape-left": 3,
        "landscape-right": 4, "face-up": 5, "face-down": 6,
    ]

    /// Apple's screen-state positions, from suiatool's help text shipped in
    /// SpringBoardFoundation: closed, book (~100°) and open (a fraction of
    /// the 180° range, or a name).
    static let posePositions: [String: Double] = ["closed": 0, "book": 100, "open": 180]

    /// Set a foldable guest's pose the way Apple's Duo tooling does. On a
    /// guest whose CoreMotion has the foldable's capabilities the virtual
    /// hinge's host controls carry the angle and orientation, locationd
    /// relays them into CoreMotion, and SpringBoard reads its pose from there
    /// as on a device; elsewhere SpringBoard's test-automation override sets
    /// the pose beside the hinge. The official model is three screen states —
    /// `position` `closed`, `book` (~100°) or `open`, or a fraction 0–1 of
    /// the hinge's 180° — changed by a sweep from the current angle, which
    /// SpringBoard's display tool service runs (`duration` seconds; default
    /// the per-direction hand-fold time, opening faster than closing; 0 an
    /// instant swap; `profile` `continuous` or `fade`, default SpringBoard's
    /// own). The older `hinge` names still work and set the pose at once.
    static func setDevicePose(_ params: [String: Any]) throws -> [String: Any] {
        func value(_ key: String, names: [String: Int], range: ClosedRange<Int>, default fallback: Int?) throws -> Int {
            if let name = params[key] as? String {
                guard let value = names[name.lowercased()] else {
                    throw GuestAPIError.invalidRequest(
                        "\(key) must be one of \(names.keys.sorted().joined(separator: ", "))"
                    )
                }
                return value
            }
            if let number = params[key] as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() {
                guard range.contains(number.intValue), Double(number.intValue) == number.doubleValue else {
                    throw GuestAPIError.invalidRequest(
                        "\(key) must be an integer in \(range.lowerBound)...\(range.upperBound)"
                    )
                }
                return number.intValue
            }
            guard params[key] == nil, let fallback else {
                throw GuestAPIError.invalidRequest(
                    "\(key) is required",
                    hint: "Pass \(key) as an integer in \(range.lowerBound)...\(range.upperBound)"
                )
            }
            return fallback
        }

        var angle: Double?
        var sweep = false
        var durationMs = -1.0
        var profile: String?
        if let position = params["position"] {
            let target: Double
            switch position {
            case let name as String:
                guard let named = Self.posePositions[name.lowercased()] else {
                    throw GuestAPIError.invalidRequest("position must be closed, book, open, or a fraction in 0...1")
                }
                target = named
            case let number as NSNumber where CFGetTypeID(number) != CFBooleanGetTypeID():
                let fraction = number.doubleValue
                guard fraction.isFinite, 0 ... 1 ~= fraction else {
                    throw GuestAPIError.invalidRequest("position must be closed, book, open, or a fraction in 0...1")
                }
                target = fraction * 180
            default:
                throw GuestAPIError.invalidRequest("position must be closed, book, open, or a fraction in 0...1")
            }
            angle = target
            sweep = true
            if let requested = params["duration"] as? NSNumber, CFGetTypeID(requested) != CFBooleanGetTypeID() {
                let seconds = requested.doubleValue
                guard seconds.isFinite, 0 ... 10 ~= seconds else {
                    throw GuestAPIError.invalidRequest("duration must be a number of seconds in 0...10")
                }
                durationMs = seconds * 1000
            }
            if let name = params["profile"] as? String {
                profile = name.lowercased()
                guard profile == "continuous" || profile == "fade" else {
                    throw GuestAPIError.invalidRequest("profile must be continuous or fade")
                }
            }
        }

        let hinge = try value("hinge", names: poseHingeStates, range: 0 ... 4, default: angle.map(hingeState(for:)))
        let orientation = try value("orientation", names: poseOrientations, range: 0 ... 6, default: 1)
        let tabletop = try value("tabletop", names: [:], range: 0 ... 10, default: 0)
        if angle == nil {
            angle = GuestFoldedDevice.angleByHingeState[hinge]
            if let requested = params["angle"] as? NSNumber, CFGetTypeID(requested) != CFBooleanGetTypeID() {
                guard requested.doubleValue.isFinite, 0 ... 180 ~= requested.doubleValue else {
                    throw GuestAPIError.invalidRequest("angle must be a number in 0...180")
                }
                angle = requested.doubleValue
            }
        }
        let relayed = vp_core_motion_hinge()
        if relayed, orientation == 2 {
            throw GuestAPIError.invalidRequest(
                "the host controls have no upside-down orientation",
                hint: "Use ambiguous, portrait, landscape-left, landscape-right, face-up or face-down"
            )
        }
        foldLock.lock()
        defer { foldLock.unlock() }
        GuestFoldPose.cancelStartupRestore()
        var springBoardSwept = false
        defer { GuestFoldPose.finishExplicitRequest(settledHinge: springBoardSwept ? Int32(hinge) : nil) }
        let published: Bool
        if relayed {
            if let current = vp_hinge_get()["angle"] as? Double,
               hingeState(for: current) == 1,
               hingeState(for: angle!) != 1 {
                // Opening a closed device wakes it; the hinge sensor's own wake
                // flag does that on hardware, and the host controls cannot set
                // it. SpringBoard's pose provider publishes a pose in motion only
                // on display frames, so with the cover asleep the new angle would
                // sit unpublished until the next wake. The screen is lit before
                // the sweep starts.
                GuestScreenUnlock.wakeDisplay()
            }
            // With the relay, the hinge is the pose.
            published = sweep
                ? vp_hinge_sweep(angle!, durationMs, profile == "fade" ? 1 : 0, Int32(orientation))
                : vp_hinge_set(angle!, Int32(orientation))
            guard published else {
                throw GuestAPIError.operationFailed("The virtual hinge did not take the pose")
            }
        } else {
            // A sweep is SpringBoard's own, as Apple's tooling runs it: the
            // display tool service moves SpringBoard's hinge pose and swaps
            // displays on the way, keeping the device orientation unless one
            // was asked for, and replies once the swap is done. The override is
            // then left alone: it reaches SpringBoard even under the sweep's
            // test lock and stands for 0, 90 or 180 degrees only, so book (100)
            // would slide back to 90 and start a transition toward the cover.
            // SpringBoard applies the next override against its current pose,
            // so a later one still lands. The virtual hinge takes the end
            // angle. Without the service the virtual hinge sweeps and the
            // override jumps, as before.
            if sweep {
                springBoardSwept = try springBoardFold(
                    to: angle!, seconds: durationMs < 0 ? -1 : durationMs / 1000,
                    orientation: params["orientation"] == nil ? 0 : Int32(orientation),
                    profile: profile == "fade" ? 1 : profile == "continuous" ? 2 : 0,
                )
            }
            guard springBoardSwept || vp_device_pose_set(Int32(orientation), Int32(hinge), Int32(tabletop)) else {
                throw GuestAPIError.unavailable("SpringBoardServices has no device pose override on this guest")
            }
            if params["orientation"] != nil { vp_device_orientation_publish(Int32(orientation)) }
            // The pose has landed; the hinge half is published beside it, and
            // its absence (no virtual hinge service on this guest) does not
            // undo the pose.
            published = sweep && !springBoardSwept
                ? vp_hinge_sweep(angle!, durationMs, profile == "fade" ? 1 : 0, 0)
                : vp_hinge_set(angle!, 0)
        }
        var hingeHID: [String: Any] = vp_hinge_get()
        hingeHID["applied"] = published
        var reply: [String: Any] = [
            "hinge": hinge, "orientation": orientation, "tabletop": relayed ? NSNull() : tabletop,
            "angle": angle!, "hinge_hid": hingeHID, "source": relayed ? "coremotion" : "test-automation",
        ]
        if sweep {
            reply["sweep"] = [
                "duration_ms": durationMs,
                "profile": profile ?? (springBoardSwept ? "springboard" : "continuous"),
                "completed": springBoardSwept,
            ]
        }
        return reply
    }

    /// One posture request at a time: SpringBoard refuses a swap while another
    /// is running, and the next request reads the hinge this one leaves.
    static let foldLock = NSLock()

    /// Fold through SpringBoard's display tool service, waiting for it to
    /// finish. True once SpringBoard ran the fold, false without the service
    /// or a reply (the caller falls back to the override). SpringBoard answers
    /// a swap it refuses (another one is running) at once and the same way as
    /// a finished one, so a reply faster than any sweep that had to move is a
    /// refusal, retried until SpringBoard is idle. The virtual hinge holds the
    /// angle the last fold ended at, and takes the target as the fold starts:
    /// DeviceHub reads it (through dtdeviceinfod) while its own model animates
    /// to the target, and an old angle lingering through the sweep sent its
    /// slider back there, folding the guest again. A fold that does not run
    /// puts the old angle back.
    private static func springBoardFold(
        to angle: Double,
        seconds: Double,
        orientation: Int32,
        profile: Int32
    ) throws -> Bool {
        let current = (vp_hinge_get()["angle"] as? NSNumber)?.doubleValue
        let moves = current.map { abs($0 - angle) >= 1 } ?? true
        var ran = false
        if moves { _ = vp_hinge_set(angle, 0) }
        defer { if moves, !ran, let current { _ = vp_hinge_set(current, 0) } }
        let deadline = Date().addingTimeInterval(10 + max(seconds, 0))
        while true {
            let started = Date()
            switch vp_display_swap(angle / 180, seconds, orientation, profile, max(1, deadline.timeIntervalSinceNow)) {
            case -1, 0:
                return false
            default:
                ran = !moves || seconds == 0 || Date().timeIntervalSince(started) >= 0.3
                if ran { return true }
            }
            guard Date() < deadline else {
                throw GuestAPIError.operationFailed("SpringBoard kept refusing the fold; another fold is still running")
            }
            Thread.sleep(forTimeInterval: 0.25)
        }
    }

    /// A foldable guest turns with SpringBoard's device pose: each panel's
    /// traits pipeline reads its own device orientation from the pose, so
    /// neither the accelerometer nor the AssistiveTouch rotation icli drives
    /// turns it. The rotation sets the pose orientation that gives the lit
    /// panel the requested interface orientation — the inner panel is mounted
    /// a quarter turn from the cover — and reads the interface back.
    private static func setFoldableRotation(_ spec: String) throws -> [String: Any] {
        let degreesByName = [
            "0": 0, "portrait": 0, "90": 90, "landscape-left": 90, "left": 90, "180": 180, "upside-down": 180,
            "portrait-upside-down": 180, "270": 270, "landscape-right": 270, "right": 270,
        ]
        guard let degrees = degreesByName[spec.lowercased()] else {
            throw GuestAPIError.invalidRequest(
                "unknown rotation: \(spec)",
                hint: "Valid rotations: \(degreesByName.keys.sorted().joined(separator: ", "))"
            )
        }
        // Without an angle SpringBoard does not know the posture yet, and
        // which panel is lit is unknown too.
        let pose = vp_device_pose_get()
        guard pose["available"] as? Bool == true, let tabletop = (pose["tabletop"] as? NSNumber)?.int32Value,
              let angle = GuestFoldedDevice.angle(hinge: vp_hinge_get(), pose: { pose })
        else { throw GuestAPIError.unavailable("SpringBoard's device pose is unavailable") }
        let hinge = Int32(hingeState(for: angle))
        let deviceOrientation = GuestFoldedDevice.orientation(forInterfaceDegrees: degrees, closed: hinge == 1)!
        // Partially open the override stands for 90° and slides the fold
        // toward the cover; CoreMotion's relay reads the hinge instead.
        guard hinge != 2 || vp_core_motion_hinge() else {
            throw GuestAPIError.unavailable("A partially open fold does not turn through the device pose.")
        }
        GuestFoldPose.cancelStartupRestore()
        defer { GuestFoldPose.finishExplicitRequest() }
        guard try turn(to: deviceOrientation, hinge: hinge, tabletop: tabletop, reaching: { $0 == degrees }) else {
            throw GuestAPIError.operationFailed("The device did not apply the requested rotation.")
        }
        var info = rotationInfo()
        info["requested"] = degrees
        return info
    }

    /// A fold Xcode's DeviceHub asked for (GuestDeviceHubControl): the sweep
    /// `display.posture` runs for a position, to `angle` degrees. With
    /// CoreMotion's relay the hinge follows DeviceHub's values instead.
}
