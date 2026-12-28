import Foundation
import Testing
@testable import VPhoneCoreKit

struct NetworkingTests {
    typealias NetworkConfig = VPhoneVirtualMachineManifest.NetworkConfig

    @Test func `merge sets mode`() throws {
        let out = try VPhoneNetworking.merge(into: .default, edit: VPhoneNetworkEdit(mode: .off))
        #expect(out.mode == .off)
    }

    @Test func `merge without mode preserves current`() throws {
        let current = NetworkConfig(mode: .off, macAddress: "")
        let out = try VPhoneNetworking.merge(into: current, edit: VPhoneNetworkEdit())
        #expect(out.mode == .off)
    }

    @Test func `merge rejects host only`() {
        #expect(throws: VPhoneNetworkingError.hostOnlyUnsupported) {
            _ = try VPhoneNetworking.merge(into: .default, edit: VPhoneNetworkEdit(mode: .hostOnly))
        }
    }

    @Test func `none has no userspace network`() throws {
        #expect(try VPhoneNetworking.userspaceConfiguration(for: NetworkConfig(mode: .off, macAddress: "")) == nil)
    }

    /// `nat` is a userspace network too, and serves a fixed address over its
    /// own DHCP with the gateway at the subnet's first host.
    @Test func `nat is carried by a userspace network`() throws {
        let defaultNat = try #require(try VPhoneNetworking.userspaceConfiguration(for: .default))
        #expect(defaultNat.hostAddress == VPhoneUserspaceNetworkConfiguration.default.hostAddress)
        #expect(defaultNat.guestAddress == VPhoneUserspaceNetworkConfiguration.default.guestAddress)
        #expect(defaultNat.prefixLength == VPhoneUserspaceNetworkConfiguration.default.prefixLength)
        #expect(defaultNat.reachesPeers)
        #expect(!defaultNat.hasFixedAddress)
        #expect(defaultNat.peerBaseDirectory == VPhoneUserspacePeerSwitch.defaultBaseDirectory)
        let fixed = NetworkConfig(mode: .nat, macAddress: "", ipv4: .init(address: "10.0.0.5", prefixLength: 24))
        let configuration = try VPhoneNetworking.userspaceConfiguration(for: fixed)
        #expect(configuration?.guestAddress == VPhoneIPv4Address(10, 0, 0, 5))
        #expect(configuration?.hostAddress == VPhoneIPv4Address(10, 0, 0, 1))
        #expect(configuration?.prefixLength == 24)
        #expect(configuration?.hasFixedAddress == true)
    }

    /// The network lives in this process, so the caller has to hold (and
    /// start) it for as long as `vphone-hv` runs the guest.
    @Test func `a tunnel's userspace network starts and stops`() throws {
        let configuration = try #require(
            try VPhoneNetworking.userspaceConfiguration(for: NetworkConfig(mode: .tunnel, macAddress: "")),
        )
        #expect(configuration.hostAddress == VPhoneUserspaceNetworkConfiguration.default.hostAddress)
        #expect(configuration.guestAddress == VPhoneUserspaceNetworkConfiguration.default.guestAddress)
        #expect(configuration.prefixLength == VPhoneUserspaceNetworkConfiguration.default.prefixLength)
        #expect(configuration.reachesPeers)
        #expect(!configuration.hasFixedAddress)
        var guestDescriptor: Int32 = -1
        let network = try VPhoneUserspaceNetwork(configuration: configuration, guestFileDescriptorOut: &guestDescriptor)
        #expect(guestDescriptor >= 0)
        // Starting and stopping must not trap; the rest of the behaviour is
        // covered by the frame-level tests.
        network.start()
        network.start()
        network.stop()
        network.stop()
    }
}
