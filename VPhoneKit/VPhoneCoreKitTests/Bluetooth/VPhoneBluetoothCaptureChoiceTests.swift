import Testing
@testable import VPhoneCoreKit

struct VPhoneBluetoothCaptureChoiceTests {
    @Test func `a window that confirms continues without capture`() {
        #expect(VPhoneBluetoothCaptureChoice.resolve(headless: false, confirmed: true) == .continueWithoutCapture)
    }

    @Test(arguments: [false, nil] as [Bool?])
    func `a window that declines or gives no answer cancels`(confirmed: Bool?) {
        #expect(VPhoneBluetoothCaptureChoice.resolve(headless: false, confirmed: confirmed) == .cancel)
    }

    @Test(arguments: [true, false, nil] as [Bool?])
    func `headless fails whatever the answer`(confirmed: Bool?) {
        #expect(VPhoneBluetoothCaptureChoice.resolve(headless: true, confirmed: confirmed) == .fail)
    }
}
