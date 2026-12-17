import Foundation
import VPhoneCoreKit

/// vphoned RPCs through a running VM's control socket (`vphone.sock` or `vphone-vsock.sock`).
enum VPhoneHostAutomationProbe {
    static func rpc(_ method: String, params: [String: Any], socketPath: String, timeout: Int) throws -> [String: Any] {
        if URL(fileURLWithPath: socketPath).lastPathComponent == VPhoneHypervisorBootPlanner.vsockSocketFileName {
            return try VPhoneControlSocket.rpcVsock(method, params: params, socketPath: socketPath, timeout: timeout)
        }
        return try VPhoneControlSocket.rpc(method, params: params, socketPath: socketPath, timeout: timeout)
    }

    static func rpc(_ method: String, params: [String: Any], in bundleURL: URL, timeout: Int) throws -> [String: Any] {
        try VPhoneControlSocket.rpcAny(method, params: params, in: bundleURL, timeout: timeout)
    }
}
