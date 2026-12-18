import Darwin
import Foundation
import Testing
@testable import VPhoneRestore

@_silgen_name("vphone_usb_socket_copy_path")
private func test_vphone_usb_socket_copy_path(_ outBuf: UnsafeMutablePointer<CChar>?, _ outCap: size_t) -> Bool

@Suite(.serialized)
struct VPhoneUSBSocketScopeTests {
    private enum ProbeError: Error {
        case expected
    }

    private func rawEnvValue() -> String? {
        getenv(VPhoneUSBSocketScope.environmentVariable).map { String(cString: $0) }
    }

    @Test func `withSocket sets override without mutating environ and restores nested scopes`() {
        let envBefore = rawEnvValue()
        let outerURL = URL(fileURLWithPath: "/tmp/vphone-scope-outer/vphone-usb.sock")
        let innerURL = URL(fileURLWithPath: "/tmp/vphone-scope-inner/vphone-usb.sock")

        #expect(VPhoneUSBSocketScope.currentResolvedPath() == envBefore)

        VPhoneUSBSocketScope.withSocket(outerURL) {
            #expect(VPhoneUSBSocketScope.currentResolvedPath() == outerURL.path)
            #expect(rawEnvValue() == envBefore)

            VPhoneUSBSocketScope.withSocket(nil) {
                #expect(VPhoneUSBSocketScope.currentResolvedPath() == outerURL.path)
            }

            VPhoneUSBSocketScope.withSocket(innerURL) {
                #expect(VPhoneUSBSocketScope.currentResolvedPath() == innerURL.path)
                #expect(rawEnvValue() == envBefore)
            }

            #expect(VPhoneUSBSocketScope.currentResolvedPath() == outerURL.path)
        }

        #expect(VPhoneUSBSocketScope.currentResolvedPath() == envBefore)
        #expect(rawEnvValue() == envBefore)
    }

    @Test func `withSocket restores prior state when body throws`() {
        let envBefore = rawEnvValue()
        let outerURL = URL(fileURLWithPath: "/tmp/vphone-scope-throw-outer/vphone-usb.sock")
        let innerURL = URL(fileURLWithPath: "/tmp/vphone-scope-throw-inner/vphone-usb.sock")

        VPhoneUSBSocketScope.withSocket(outerURL) {
            #expect(throws: ProbeError.self) {
                try VPhoneUSBSocketScope.withSocket(innerURL) {
                    #expect(VPhoneUSBSocketScope.currentResolvedPath() == innerURL.path)
                    throw ProbeError.expected
                }
            }
            #expect(VPhoneUSBSocketScope.currentResolvedPath() == outerURL.path)
        }

        #expect(VPhoneUSBSocketScope.currentResolvedPath() == envBefore)
    }

    @Test func `withSocket and concurrent C readers are thread safe`() async {
        let envBefore = rawEnvValue()
        let candidatePaths = (0 ..< 8).map { "/tmp/vphone-scope-thread-\($0)/vphone-usb.sock" }
        let validSet = Set(candidatePaths)

        await withTaskGroup(of: Bool.self) { group in
            for idx in 0 ..< 4 {
                let path = candidatePaths[idx]
                group.addTask {
                    let url = URL(fileURLWithPath: path)
                    for _ in 0 ..< 40 {
                        let matched = VPhoneUSBSocketScope.withSocket(url) {
                            VPhoneUSBSocketScope.currentResolvedPath() == path
                        }
                        if !matched { return false }
                    }
                    return true
                }
            }

            for _ in 0 ..< 4 {
                group.addTask {
                    var buf = [CChar](repeating: 0, count: 1024)
                    for _ in 0 ..< 200 {
                        let copied = buf.withUnsafeMutableBufferPointer { ptr in
                            test_vphone_usb_socket_copy_path(ptr.baseAddress, ptr.count)
                        }
                        if copied {
                            let seen = buf.withUnsafeBufferPointer { ptr in
                                String(cString: ptr.baseAddress!)
                            }
                            if seen != envBefore && !validSet.contains(seen) {
                                return false
                            }
                        }
                    }
                    return true
                }
            }

            for await ok in group {
                #expect(ok)
            }
        }

        #expect(VPhoneUSBSocketScope.currentResolvedPath() == envBefore)
        #expect(rawEnvValue() == envBefore)
    }
}
