import Darwin
import Foundation

// MARK: - Guest CA host-side core

/// The host-side logic behind `vphone-cli vm ca install/remove/list`: it
/// resolves the target VM bundle, runs every reject check before any socket is
/// opened, calls the guest CA RPCs over the VM's control socket through an
/// injected transport, validates the replies, and formats stdout.
///
/// The ArgumentParser command (`VPhoneVirtualMachineCACommand`) is a thin
/// adapter that supplies `VPhoneHostAutomationProbe.rpc` as the transport and
/// maps ``UsageError`` → exit 2 and ``RuntimeError`` → exit 1, writing each
/// message to stderr. Keeping the logic here, in the library, lets the test
/// target reach it without the non-linkable command binary.
public enum VPhoneGuestCA {
    /// A control-socket RPC, shaped exactly like `VPhoneHostAutomationProbe.rpc`
    /// (method, params, socket path, timeout in seconds). It returns the guest
    /// result object, or throws `VPhoneGuestCallError`.
    public typealias RPC = (
        _ method: String,
        _ params: [String: Any],
        _ socketPath: String,
        _ timeout: Int,
    ) throws -> [String: Any]

    /// The client-side RPC bound: 30 seconds.
    public static let timeoutSeconds = 30
    /// A PEM may not exceed 64 KiB.
    public static let maximumPEMBytes = 64 * 1024
    static let certificateBegin = "-----BEGIN CERTIFICATE-----"
    static let certificateEnd = "-----END CERTIFICATE-----"

    /// A host-side reject (unknown VM, bad PEM, bad sha256): CLI exit 2, no RPC.
    public struct UsageError: Error, CustomStringConvertible {
        public var description: String
        public init(_ description: String) { self.description = description }
    }

    /// An RPC, guest, transport, or reply-validation failure: CLI exit 1.
    public struct RuntimeError: Error, CustomStringConvertible {
        public var description: String
        public init(_ description: String) { self.description = description }
    }

    /// The validated outcome of a successful `install`: the host-normalized
    /// anchor identity (lowercase-hex `sha256`, control-char-sanitized
    /// `subject`, `domain` of `user` or `admin`) that `install` returns so the
    /// command layer can render it. `rendered(json:)` is the only output seam.
    public struct InstallResult {
        public let sha256: String
        public let subject: String
        public let domain: String

        /// Serialize for stdout. Default: the one `sha256<TAB>subject\n` line,
        /// identical in shape to a `vm ca list` row. JSON: a pretty, sorted
        /// object `{domain, sha256, subject}` with a trailing newline.
        public func rendered(json: Bool) throws -> Data {
            if json {
                let object = ["sha256": sha256, "subject": subject, "domain": domain]
                var data = try JSONSerialization.data(
                    withJSONObject: object, options: [.prettyPrinted, .sortedKeys],
                )
                data.append(0x0A)
                return data
            }
            return Data("\(sha256)\t\(subject)\n".utf8)
        }
    }

    // MARK: - Public operations

    /// `vm ca install <pem-file> <vmname> [--admin]`: read + validate the PEM
    /// host-side, extract only the single CERTIFICATE block, then
    /// `security.ca_install {pem, force: true[, admin: true]}` — user trust
    /// domain by default, admin when `admin` is set. Validates the reply and
    /// returns the host-normalized `InstallResult` (lowercase-hex sha256,
    /// sanitized subject) for the command layer to render.
    public static func install(
        vmName: String,
        library: VPhoneLibrary,
        pemPath: String,
        admin: Bool = false,
        timeout: Int = timeoutSeconds,
        rpc: RPC,
    ) throws -> InstallResult {
        let bundleURL = try bundleURL(vmName: vmName, library: library)
        let pem = try loadInstallPEM(path: pemPath)
        var params: [String: Any] = ["pem": pem, "force": true]
        if admin { params["admin"] = true }
        let reply = try call(
            method: "security.ca_install",
            params: params,
            bundleURL: bundleURL, vmName: vmName, timeout: timeout, rpc: rpc,
            timeoutTail: "",
        )
        let fields = try validateInstallReply(reply)
        return InstallResult(
            sha256: fields.sha256.lowercased(),
            subject: sanitize(fields.subject),
            domain: fields.domain,
        )
    }

    /// `vm ca remove <sha256> <vmname>`: validate + lowercase the sha256
    /// host-side, then `security.ca_remove {sha256, force: true}`. Validates the
    /// reply. Writes nothing on success.
    public static func remove(
        vmName: String,
        library: VPhoneLibrary,
        sha256: String,
        timeout: Int = timeoutSeconds,
        rpc: RPC,
    ) throws {
        let bundleURL = try bundleURL(vmName: vmName, library: library)
        let normalized = try normalizedSHA256(sha256)
        let reply = try call(
            method: "security.ca_remove",
            params: ["sha256": normalized, "force": true],
            bundleURL: bundleURL, vmName: vmName, timeout: timeout, rpc: rpc,
            timeoutTail: "",
        )
        try validateRemoveReply(reply)
    }

    /// `vm ca list <vmname>`: `security.ca_list {}`, then validate and format
    /// the reply. Returns the full stdout (one TAB line per anchor, each
    /// newline-terminated; empty string for no anchors).
    public static func list(
        vmName: String,
        library: VPhoneLibrary,
        timeout: Int = timeoutSeconds,
        rpc: RPC,
    ) throws -> String {
        let bundleURL = try bundleURL(vmName: vmName, library: library)
        let result = try call(
            method: "security.ca_list",
            params: [:],
            bundleURL: bundleURL, vmName: vmName, timeout: timeout, rpc: rpc,
            timeoutTail: "",
        )
        return try formatList(result)
    }

    // MARK: - Host-side validation

    /// A 64-char hex sha256, case-insensitive, normalized to lowercase. Throws a
    /// usage error (exit 2) otherwise.
    public static func normalizedSHA256(_ raw: String) throws -> String {
        let hex = raw.lowercased()
        guard isSHA256Hex(hex) else {
            throw UsageError("sha256 must be 64 hexadecimal characters, got \"\(raw)\"")
        }
        return hex
    }

    /// Read the PEM file, apply the host-side rejects (unreadable, over 64 KiB,
    /// a `BEGIN CERTIFICATE` count other than one, or a BEGIN with no matching
    /// END), and return ONLY the single `-----BEGIN CERTIFICATE-----`…
    /// `-----END CERTIFICATE-----` block — never any other block (e.g. a bundled
    /// `PRIVATE KEY`), so the key in a combined file is not shipped to the guest.
    static func loadInstallPEM(path: String) throws -> String {
        guard let data = FileManager.default.contents(atPath: path) else {
            throw UsageError("cannot read PEM file \(path)")
        }
        guard data.count <= maximumPEMBytes else {
            throw UsageError(
                "PEM file \(path) is \(data.count) bytes; the limit is 64 KiB (\(maximumPEMBytes) bytes)",
            )
        }
        let text = String(decoding: data, as: UTF8.self)
        let count = text.components(separatedBy: certificateBegin).count - 1
        guard count != 0 else {
            throw UsageError(
                "no certificate in PEM file \(path); expected exactly one \(certificateBegin) block",
            )
        }
        guard count == 1 else {
            throw UsageError(
                "PEM file \(path) holds \(count) certificates; install exactly one (the limit is a single certificate)",
            )
        }
        guard let begin = text.range(of: certificateBegin),
              let end = text.range(of: certificateEnd, range: begin.upperBound ..< text.endIndex)
        else {
            throw UsageError(
                "invalid PEM in \(path): the \(certificateBegin) line has no matching \(certificateEnd) line",
            )
        }
        return String(text[begin.lowerBound ..< end.upperBound])
    }

    // MARK: - Reply validation + formatting

    /// Validate a `security.ca_install` reply: 64-hex `sha256`, string
    /// `subject`, and a `domain` of `user` or `admin` (the domain the anchor
    /// landed in). Any violation is a malformed-reply error (exit 1).
    static func validateInstallReply(
        _ reply: [String: Any],
    ) throws -> (sha256: String, subject: String, domain: String) {
        guard let sha256 = reply["sha256"] as? String, isSHA256Hex(sha256),
              let subject = reply["subject"] as? String,
              let domain = reply["domain"] as? String, domain == "user" || domain == "admin"
        else {
            throw RuntimeError(
                "malformed security.ca_install reply: expected {sha256: 64-hex, subject: string, domain: user|admin}",
            )
        }
        return (sha256, subject, domain)
    }

    /// Validate a `security.ca_remove` reply: `removed` exactly `true`, 64-hex
    /// `sha256`. Any violation is a malformed-reply error (exit 1).
    static func validateRemoveReply(_ reply: [String: Any]) throws {
        guard (reply["removed"] as? Bool) == true,
              let sha256 = reply["sha256"] as? String, isSHA256Hex(sha256)
        else {
            throw RuntimeError(
                "malformed security.ca_remove reply: expected {removed: true, sha256: 64-hex}",
            )
        }
    }

    /// Validate the `security.ca_list` reply and render stdout. Any violation is
    /// a malformed-reply error (exit 1) with no partial output. The host itself
    /// replaces C0/DEL control chars in each `subject` with a space
    /// rather than trusting guest sanitization.
    static func formatList(_ result: [String: Any]) throws -> String {
        guard let anchors = result["anchors"] as? [Any] else {
            throw RuntimeError(#"malformed security.ca_list reply: missing "anchors" array"#)
        }
        var rows: [(sha256: String, subject: String)] = []
        for element in anchors {
            guard
                let anchor = element as? [String: Any],
                let rawSHA256 = anchor["sha256"] as? String,
                let subject = anchor["subject"] as? String
            else {
                throw RuntimeError(
                    "malformed security.ca_list reply: an anchor is missing a 64-hex sha256 or string subject",
                )
            }
            let hex = rawSHA256.lowercased()
            guard isSHA256Hex(hex) else {
                throw RuntimeError(
                    "malformed security.ca_list reply: sha256 is not 64 hex characters",
                )
            }
            rows.append((hex, sanitize(subject)))
        }
        // Host sorts bytewise on the lowercase-hex sha256, independent of the
        // order the guest returned.
        rows.sort { $0.sha256.utf8.lexicographicallyPrecedes($1.sha256.utf8) }
        guard !rows.isEmpty else { return "" }
        return rows.map { "\($0.sha256)\t\($0.subject)" }.joined(separator: "\n") + "\n"
    }

    // MARK: - Transport

    static func bundleURL(vmName: String, library: VPhoneLibrary) throws -> URL {
        do {
            return try library.bundle(named: vmName).url
        } catch {
            throw UsageError("no VM named \"\(vmName)\"")
        }
    }

    static func socketPath(vmName: String, library: VPhoneLibrary) throws -> String {
        let dir = try bundleURL(vmName: vmName, library: library)
        let control = dir.appendingPathComponent("vphone.sock").path
        if case let .success(fd) = VPhoneUnixSocket.connect(to: control) {
            close(fd)
            return control
        }
        let vsock = VPhoneHypervisorBootPlanner.vsockSocketURL(in: dir).path
        if case let .success(fd) = VPhoneUnixSocket.connect(to: vsock) {
            close(fd)
            return vsock
        }
        return control
    }

    /// Run one RPC after proving `vphone.sock` (served by both `vphone-hv` and
    /// `vphone-vm`, with `vphone-vsock.sock` as legacy fallback) is reachable. A
    /// socket that is absent or refuses the connection means the VM is not
    /// running (exit 1, start-the-VM message); a `.transport` failure once
    /// connected is the client timeout; a `.refused` failure surfaces the guest
    /// message.
    static func call(
        method: String,
        params: [String: Any],
        bundleURL: URL,
        vmName: String,
        timeout: Int,
        rpc: RPC,
        timeoutTail: String,
    ) throws -> [String: Any] {
        let controlPath = bundleURL.appendingPathComponent("vphone.sock").path
        let vsockPath = VPhoneHypervisorBootPlanner.vsockSocketURL(in: bundleURL).path
        let resolvedSocketPath: String
        if case let .success(fd) = VPhoneUnixSocket.connect(to: controlPath) {
            close(fd)
            resolvedSocketPath = controlPath
        } else if case let .success(fd) = VPhoneUnixSocket.connect(to: vsockPath) {
            close(fd)
            resolvedSocketPath = vsockPath
        } else {
            throw RuntimeError(
                "\(vmName) is not running, or its control socket does not answer. Start it with vm launch.",
            )
        }
        do {
            return try rpc(method, params, resolvedSocketPath, timeout)
        } catch let error as VPhoneGuestCallError {
            switch error.kind {
            case .transport:
                throw RuntimeError(
                    "\(method) timed out after \(timeout)s; the guest outcome is unknown. "
                        + "Check with vm ca list \(vmName).\(timeoutTail)",
                )
            case .notConnected:
                // The VM answered but no guest was connected (or the request
                // failed in transit): surface the real guest message first. A
                // plain not-connected reply sent nothing, but an in-transit
                // failure may have applied the change, so the mutating RPCs get
                // a neutral check-with-list tail that claims nothing about the
                // outcome; the read-only list surfaces the real message alone
                // (a list recovery hint would be circular).
                let mutating = method == "security.ca_install" || method == "security.ca_remove"
                let tail = mutating
                    ? "; if unsure whether the change took effect, check with vm ca list \(vmName)."
                    : ""
                throw RuntimeError(error.message + tail)
            case .refused:
                throw RuntimeError(error.message)
            }
        }
    }

    // MARK: - Helpers

    private static func isLowercaseHex(_ s: String) -> Bool {
        s.unicodeScalars.allSatisfy { ("0" ... "9").contains($0) || ("a" ... "f").contains($0) }
    }

    private static func isSHA256Hex(_ s: String) -> Bool {
        s.count == 64 && isLowercaseHex(s.lowercased())
    }

    /// Replace every C0 control char (0x00–0x1F) or DEL (0x7F) with a single
    /// space, so the one-line TAB-delimited `ca list` format stays unambiguous.
    private static func sanitize(_ subject: String) -> String {
        var out = ""
        for scalar in subject.unicodeScalars {
            if scalar.value <= 0x1F || scalar.value == 0x7F { out.append(" ") }
            else { out.unicodeScalars.append(scalar) }
        }
        return out
    }
}
