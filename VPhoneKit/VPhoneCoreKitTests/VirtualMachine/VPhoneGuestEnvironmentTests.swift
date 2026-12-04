import Testing
@testable import VPhoneCoreKit

struct VPhoneGuestEnvironmentTests {
    @Test func `the Bluetooth transport shim is installed and selection-owned`() {
        #expect(VPhoneGuestEnvironment.libraries.contains("libvphonebthci.dylib"))
        #expect(VPhoneGuestEnvironment.selectedLibraries.contains("libvphonebthci.dylib"))
        #expect(VPhoneGuestEnvironment.selectedLibraries.isSubset(of: Set(VPhoneGuestEnvironment.libraries)))
    }
}
