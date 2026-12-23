import Foundation

/// The USB over IP server of one running machine, which `vphone-hv` controls
/// over the machine's `vphone.sock`. It listens on this Mac only, and only
/// between a request here and a client taking the device.
nonisolated struct VPhoneLaunchpadUSBService: Sendable {
    /// Where the client finds the machine.
    struct Endpoint: Equatable, Sendable {
        let port: Int
        let busID: String
    }

    /// Why the machine cannot be connected now.
    enum Obstacle: String, Sendable {
        case dfu
        case paused
        /// The guest has not started as far as vphoned answering.
        case starting

        var message: String {
            switch self {
            case .dfu: String(localized: "The machine is in DFU mode. Start it normally, then try again.")
            case .paused: String(localized: "The machine is paused. Resume it, then try again.")
            case .starting: String(localized: "The guest has not finished starting. Wait until its Home Screen appears, then try again.")
            }
        }
    }

    struct Status: Equatable, Sendable {
        /// Whether a client could take the device, or has it. The guest has
        /// started normally then, and vphoned answers.
        var isAvailable = true
        /// Set while it is not available, unless the reason is a new one.
        var obstacle: Obstacle?
        /// Nil while the server is not listening.
        var endpoint: Endpoint?
        /// Whether a client has the device, which is what connected means: a
        /// running client may still be on its way there.
        var isAttached = false
    }

    enum Failure: Error, Equatable {
        /// The machine runs on a Core Bundle without the server.
        case unsupported
        case unavailable(Obstacle)
        case invalidReply(String)
    }

    /// One request to `vphone.sock`, with its timeout in seconds.
    typealias Send = @Sendable (_ request: [String: String], _ timeout: Int) async throws -> Data

    private let send: Send

    init(send: @escaping Send) {
        self.send = send
    }

    init(machine: URL) {
        self.init { request, timeout in
            let reply = try await VPhoneLaunchpadGuestSocket.send(request, in: machine, timeout: timeout)
            return try JSONSerialization.data(withJSONObject: reply)
        }
    }

    func status() async throws -> Status {
        try await request()
    }

    /// Starts listening on a free port and says which. The server stops again
    /// when a client has the device, or after 30 seconds without one.
    func open() async throws -> Endpoint {
        if let obstacle = try await status().obstacle {
            throw Failure.unavailable(obstacle)
        }
        guard let endpoint = try await request("on").endpoint else {
            throw Failure.invalidReply("listening")
        }
        return endpoint
    }

    /// Stops listening and drops a client that has the device. The server
    /// answers once the client is gone, which can take 6 seconds.
    func close() async throws {
        _ = try await request("off")
    }

    private func request(_ state: String? = nil) async throws -> Status {
        var request = ["t": "usbip"]
        request["state"] = state
        let reply: Data
        do {
            reply = try await send(request, 10)
        } catch let error as VPhoneLaunchpadError where error.detail?.hasPrefix("unknown command: usbip") == true {
            throw Failure.unsupported
        }
        return try Self.status(reply)
    }

    private struct Reply: Decodable {
        struct Result: Decodable {
            let available: Bool
            let reason: String?
            let listening: Bool
            let port: Int?
            let bus_id: String?
            let attached: Bool
        }

        let result: Result
    }

    /// The port and bus ID become arguments of the client, so only what they
    /// can be passes.
    static func status(_ reply: Data) throws -> Status {
        guard let result = try? JSONDecoder().decode(Reply.self, from: reply).result else {
            throw Failure.invalidReply(String(decoding: reply.prefix(200), as: UTF8.self))
        }
        guard result.available else {
            return Status(isAvailable: false, obstacle: result.reason.flatMap(Obstacle.init))
        }
        guard result.listening else {
            return Status(isAttached: result.attached)
        }
        guard let port = result.port, (1 ... 65535).contains(port),
              let busID = result.bus_id, busID.wholeMatch(of: /[0-9]{1,3}-[0-9]{1,3}(\.[0-9]{1,3}){0,5}/) != nil
        else {
            throw Failure.invalidReply(String(decoding: reply.prefix(200), as: UTF8.self))
        }
        return Status(endpoint: Endpoint(port: port, busID: busID), isAttached: result.attached)
    }
}
