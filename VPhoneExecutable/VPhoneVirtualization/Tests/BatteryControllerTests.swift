import Foundation

@main
struct VPhoneBatteryControllerTests {
    @MainActor static func expect(_ condition: @autoclosure () -> Bool, _ message: String, line: UInt = #line) {
        if !condition() {
            fatalError("BatteryControllerTests failure (line \(line)): \(message)")
        }
    }

    @MainActor static func waitFor(_ predicate: () -> Bool) async {
        for _ in 0 ..< 10000 {
            if predicate() { return }
            await Task.yield()
        }
        fatalError("Timed out waiting for async battery controller operation")
    }

    @MainActor static func parseJSON(_ raw: String) -> [String: Any] {
        guard let data = raw.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else {
            fatalError("Invalid test JSON fixture: \(raw)")
        }
        return obj
    }

    @MainActor static func main() async {
        await testACOnlyApplianceBehavior()
        await testBootAndDeferredLowPowerModeSync()
        await testWatchAndVisionSkipLowPowerModeRPC()
        await testChargeLimitAndFullPowerStates()
        await testManualOverridePersistsAcrossRebootAndAutomationCommands()
        print("BatteryControllerTests: all checks passed")
    }

    // 1. Apple TV / HomePod / HomeView: AC-only appliance (`hasInternalBattery == false`).
    @MainActor static func testACOnlyApplianceBehavior() async {
        var appliedReadings: [VPhoneBatteryController.PowerReading] = []
        var lpmCalls: [Bool] = []

        let controller = VPhoneBatteryController(
            hasInternalBattery: false,
            supportsLowPowerModeSync: false,
            observeSystemNotifications: false,
            readHostBattery: { .init(charge: 52.0, externalPower: false, isCharging: false) },
            readHostLowPowerMode: { true },
        )
        controller.bind(
            applyToVM: { appliedReadings.append($0) },
            isGuestConnected: { true },
            applyLowPowerModeToGuest: { lpmCalls.append($0) },
        )
        controller.guestDidConnect()

        expect(appliedReadings.isEmpty, "AC-only guests must not inject synthetic battery readings")
        expect(lpmCalls.isEmpty, "AC-only guests must not send Low Power Mode RPCs")

        let status = try! controller.applyAutomationCommand(parseJSON(#"{"t":"battery"}"#))
        expect(status["has_battery"] as? Bool == false, "AC-only status must report has_battery=false")
        expect(status["external_power"] as? Bool == true, "AC-only status must report external_power=true")
        expect(status["is_charging"] as? Bool == false, "AC-only status must report is_charging=false")

        var rejected = false
        do {
            _ = try controller.applyAutomationCommand(parseJSON(#"{"t":"battery","charge":50}"#))
        } catch let error as VPhoneBatteryController.ControlError {
            rejected = (error == .noInternalBattery)
        } catch {}
        expect(rejected, "AC-only guests must reject battery mutation commands")
    }

    // 2. Headless / GUI boot syncs host battery immediately, defers LPM RPC until `vphoned` connects.
    @MainActor static func testBootAndDeferredLowPowerModeSync() async {
        var hostBattery: VPhoneBatteryController.PowerReading? = .init(
            charge: 64.0,
            externalPower: false,
            isCharging: false,
        )
        var hostLPM = true
        var guestConnected = false
        var appliedReadings: [VPhoneBatteryController.PowerReading] = []
        var lpmCalls: [Bool] = []

        let controller = VPhoneBatteryController(
            hasInternalBattery: true,
            supportsLowPowerModeSync: true,
            observeSystemNotifications: false,
            readHostBattery: { hostBattery },
            readHostLowPowerMode: { hostLPM },
        )
        controller.bind(
            applyToVM: { appliedReadings.append($0) },
            isGuestConnected: { guestConnected },
            applyLowPowerModeToGuest: { lpmCalls.append($0) },
        )

        expect(
            appliedReadings == [.init(charge: 64.0, externalPower: false, isCharging: false)],
            "bind() must push host battery to the hypervisor before guest connect",
        )
        await Task.yield()
        expect(lpmCalls.isEmpty, "LPM RPC must not fire while vphoned is disconnected")

        // Host LPM notification while still booting updates status without sending premature RPC.
        controller.handleHostLowPowerModeNotification()
        await Task.yield()
        expect(lpmCalls.isEmpty, "LPM notification before vphoned connect must not send RPC")

        // Now vphoned connects (works identically in windowed and headless modes).
        guestConnected = true
        controller.guestDidConnect()
        await waitFor { lpmCalls == [true] }

        // Toggling host LPM while connected forwards immediately.
        hostLPM = false
        controller.handleHostLowPowerModeNotification()
        await waitFor { lpmCalls == [true, false] }

        // Desktop Mac without internal battery falls back to 100% full on AC.
        hostBattery = nil
        controller.syncBatteryFromHost()
        expect(controller.hostSyncStatusSummary == .noHostBattery, "Desktop Mac must report .noHostBattery")
        expect(
            appliedReadings.last == .init(charge: 100.0, externalPower: true, isCharging: false),
            "Desktop Mac fallback must present 100% external power not charging",
        )
    }

    // 3. watchOS / visionOS sync battery state from host without calling iOS LPM RPC.
    @MainActor static func testWatchAndVisionSkipLowPowerModeRPC() async {
        var appliedReadings: [VPhoneBatteryController.PowerReading] = []
        var lpmCalls: [Bool] = []

        let controller = VPhoneBatteryController(
            hasInternalBattery: true,
            supportsLowPowerModeSync: false,
            observeSystemNotifications: false,
            readHostBattery: { .init(charge: 71.0, externalPower: false, isCharging: false) },
            readHostLowPowerMode: { true },
        )
        controller.bind(
            applyToVM: { appliedReadings.append($0) },
            isGuestConnected: { true },
            applyLowPowerModeToGuest: { lpmCalls.append($0) },
        )
        controller.guestDidConnect()
        await Task.yield()

        expect(appliedReadings.count >= 1 && appliedReadings.last?.charge == 71.0, "watchOS/visionOS must sync battery")
        expect(lpmCalls.isEmpty, "watchOS/visionOS must not invoke Low Power Mode RPC")
        expect(
            controller.hostSyncStatusSummary == .battery(chargePercent: 71, state: .unplugged, lowPowerMode: false),
            "Status summary must omit Low Power Mode badge when guest family does not sync LPM",
        )
    }

    // 4. Distinguish 80% AC charge-limit hold, 100% AC full, active charging, and unplugged.
    @MainActor static func testChargeLimitAndFullPowerStates() async {
        var hostBattery: VPhoneBatteryController.PowerReading = .init(
            charge: 80.0,
            externalPower: true,
            isCharging: false,
        )
        let controller = VPhoneBatteryController(
            hasInternalBattery: true,
            supportsLowPowerModeSync: true,
            observeSystemNotifications: false,
            readHostBattery: { hostBattery },
            readHostLowPowerMode: { false },
        )
        controller.bind(applyToVM: { _ in }, isGuestConnected: { false }, applyLowPowerModeToGuest: { _ in })

        expect(
            controller.hostSyncStatusSummary
                == .battery(chargePercent: 80, state: .pluggedInNotCharging, lowPowerMode: false),
            "80% on AC without charging must report pluggedInNotCharging",
        )
        expect(!controller.currentReading.isFullyCharged, "80% on AC hold must not report fully charged")

        hostBattery = .init(charge: 100.0, externalPower: true, isCharging: false)
        controller.syncBatteryFromHost()
        expect(
            controller.hostSyncStatusSummary
                == .battery(chargePercent: 100, state: .pluggedInFull, lowPowerMode: false),
            "100% on AC without charging must report pluggedInFull",
        )
        expect(controller.currentReading.isFullyCharged, "100% on AC must report fully charged")

        hostBattery = .init(charge: 55.0, externalPower: true, isCharging: true)
        controller.syncBatteryFromHost()
        expect(
            controller.hostSyncStatusSummary
                == .battery(chargePercent: 55, state: .charging, lowPowerMode: false),
            "55% actively charging on AC must report charging",
        )
    }

    // 5. Manual overrides via JSON / menu survive VM restarts (`unbindForRestart` -> `bind`).
    @MainActor static func testManualOverridePersistsAcrossRebootAndAutomationCommands() async {
        var vm1Readings: [VPhoneBatteryController.PowerReading] = []
        var vm2Readings: [VPhoneBatteryController.PowerReading] = []
        var lpmCalls: [Bool] = []

        let controller = VPhoneBatteryController(
            hasInternalBattery: true,
            supportsLowPowerModeSync: true,
            observeSystemNotifications: false,
            readHostBattery: { .init(charge: 95.0, externalPower: true, isCharging: true) },
            readHostLowPowerMode: { true },
        )
        controller.bind(
            applyToVM: { vm1Readings.append($0) },
            isGuestConnected: { true },
            applyLowPowerModeToGuest: { lpmCalls.append($0) },
        )

        // Apply 80% AC hold via vphone.sock JSON command.
        let holdStatus = try! controller.applyAutomationCommand(
            parseJSON(#"{"t":"battery","charge":80,"external_power":true,"charging":false}"#),
        )
        expect(holdStatus["sync_with_host"] as? Bool == false, "Manual JSON command must disable sync_with_host")
        expect(holdStatus["charge"] as? Double == 80.0, "Manual JSON command must apply charge=80")
        expect(holdStatus["external_power"] as? Bool == true, "Manual JSON command must keep external_power=true")
        expect(holdStatus["is_charging"] as? Bool == false, "Manual JSON command must set is_charging=false")
        expect(holdStatus["fully_charged"] as? Bool == false, "80% AC hold must set fully_charged=false")
        expect(
            controller.manualConnectivity == .pluggedInNotCharging,
            "80% AC hold must select .pluggedInNotCharging",
        )

        // Switch to 25% unplugged and simulate an in-guest reboot.
        _ = try! controller.applyAutomationCommand(
            parseJSON(#"{"t":"battery","charge":25,"external_power":false}"#),
        )
        controller.unbindForRestart()
        controller.bind(
            applyToVM: { vm2Readings.append($0) },
            isGuestConnected: { true },
            applyLowPowerModeToGuest: { lpmCalls.append($0) },
        )
        controller.guestDidConnect()

        expect(!controller.syncWithHost, "Manual override mode must survive in-guest reboot")
        expect(
            vm2Readings == [.init(charge: 25.0, externalPower: false, isCharging: false)],
            "Rebooted VM session must immediately receive preserved 25% unplugged override",
        )

        // Re-enable host sync via vphone.sock JSON command.
        let resynced = try! controller.applyAutomationCommand(parseJSON(#"{"t":"battery","sync":true}"#))
        expect(resynced["sync_with_host"] as? Bool == true, "sync:true must re-enable host sync")
        expect(resynced["charge"] as? Double == 95.0, "sync:true must immediately re-read host battery")
        await waitFor { lpmCalls.contains(true) }

        // Reject invalid payloads (boolean as charge, out-of-range charge, conflicting flags).
        for invalid in [
            #"{"t":"battery","charge":true}"#,
            #"{"t":"battery","charge":120}"#,
            #"{"t":"battery","charge":-1}"#,
            #"{"t":"battery","sync":true,"charge":50}"#,
            #"{"t":"battery","external_power":false,"charging":true}"#,
        ] {
            var failed = false
            do {
                _ = try controller.applyAutomationCommand(parseJSON(invalid))
            } catch {
                failed = true
            }
            expect(failed, "Expected invalid battery payload to throw: \(invalid)")
        }
    }
}
