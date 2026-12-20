import Foundation

/// A session-local Ethernet link. Zero Mbps means no rate limit.
public struct VPhoneNetworkCondition: Equatable, Sendable {
    public var enabled = false
    public var offline = false
    public var downloadMbps = 0.0
    public var uploadMbps = 0.0
    public var inboundMS = 0.0
    public var outboundMS = 0.0
    public var jitterMS = 0.0
    public var inboundLoss = 0.0
    public var outboundLoss = 0.0

    public init() {}

    public struct Preset: Sendable, Identifiable {
        public let id: String
        public let name: String
        let down, up, delay, jitter, loss: Double
    }

    public static let presets = [
        Preset(id: "excellent-wifi", name: "Excellent Wi-Fi", down: 100, up: 50, delay: 5, jitter: 1, loss: 0),
        Preset(id: "poor-wifi", name: "Poor Wi-Fi", down: 3, up: 1, delay: 80, jitter: 30, loss: 2),
        Preset(id: "edge", name: "EDGE", down: 0.24, up: 0.12, delay: 300, jitter: 50, loss: 1),
        Preset(id: "3g", name: "3G", down: 1.5, up: 0.75, delay: 100, jitter: 20, loss: 0.5),
        Preset(id: "lte", name: "LTE", down: 20, up: 5, delay: 35, jitter: 8, loss: 0.1),
        Preset(id: "5g", name: "5G", down: 100, up: 20, delay: 12, jitter: 3, loss: 0),
        Preset(id: "high-latency", name: "High Latency", down: 0, up: 0, delay: 500, jitter: 0, loss: 0),
        Preset(id: "very-bad-network", name: "Very Bad Network", down: 0.5, up: 0.25, delay: 400, jitter: 150, loss: 10),
        Preset(id: "total-loss", name: "100% Loss", down: 0, up: 0, delay: 0, jitter: 0, loss: 100),
    ]

    public private(set) var profile = "custom"

    public var status: [String: Any] {
        ["profile": profile, "enabled": enabled, "offline": offline,
         "download_mbps": downloadMbps, "upload_mbps": uploadMbps,
         "inbound_ms": inboundMS, "outbound_ms": outboundMS, "jitter_ms": jitterMS,
         "inbound_loss": inboundLoss, "outbound_loss": outboundLoss]
    }

    // Validate the entire request before publishing any change. Numeric overrides
    // are applied after the preset regardless of JSON dictionary order.
    public func updating(_ params: [String: Any]) -> Self? {
        var next = self
        if let reset = params["reset"] as? NSNumber, CFGetTypeID(reset) == CFBooleanGetTypeID(),
           reset.boolValue, params.count == 1 { return Self() }
        if let raw = params["profile"] {
            guard let id = raw as? String else { return nil }
            if id != "custom" {
                guard let preset = Self.presets.first(where: { $0.id == id }) else { return nil }
                next.offline = false
                next.downloadMbps = preset.down
                next.uploadMbps = preset.up
                next.inboundMS = preset.delay
                next.outboundMS = preset.delay
                next.jitterMS = preset.jitter
                next.inboundLoss = preset.loss
                next.outboundLoss = preset.loss
            }
            next.profile = id
        }
        let fields: [String: WritableKeyPath<Self, Double>] = [
            "download_mbps": \.downloadMbps, "upload_mbps": \.uploadMbps,
            "inbound_ms": \.inboundMS, "outbound_ms": \.outboundMS, "jitter_ms": \.jitterMS,
            "inbound_loss": \.inboundLoss, "outbound_loss": \.outboundLoss,
        ]
        for (key, raw) in params where key != "profile" {
            guard let number = raw as? NSNumber else { return nil }
            let boolean = CFGetTypeID(number) == CFBooleanGetTypeID()
            if key == "enabled", boolean { next.enabled = number.boolValue }
            else if key == "offline", boolean { next.offline = number.boolValue }
            else if let path = fields[key], !boolean {
                if next[keyPath: path] != number.doubleValue { next.profile = "custom" }
                next[keyPath: path] = number.doubleValue
            } else { return nil }
        }
        return next.isValid ? next : nil
    }

    /// Keep a round trip plus a quarter second of data in flight, with room
    /// for at least two full segments even on slow links.
    var tcpWindow: Int? {
        guard enabled, downloadMbps > 0 else { return nil }
        return max(4096, Int(downloadMbps * 125 * (inboundMS + outboundMS + 250)))
    }

    var roundTripSeconds: TimeInterval {
        guard enabled, !offline else { return 0 }
        return (inboundMS + outboundMS + jitterMS * 2) / 1000
    }

    public var isValid: Bool {
        [downloadMbps, uploadMbps].allSatisfy { $0 == 0 || (0.001 ... 10000).contains($0) }
            && [inboundMS, outboundMS, jitterMS].allSatisfy { (0 ... 10000).contains($0) }
            && [inboundLoss, outboundLoss].allSatisfy { (0 ... 100).contains($0) }
    }
}

/// One FIFO per direction, confined to the NIC's serial queue. A single timer
/// drives the head of the queue, including when a slow link is saturated.
final class VPhoneFrameQueue {
    private struct Frame {
        let deadline: UInt64
        let bytes: [UInt8]
    }

    private let timer: DispatchSourceTimer
    private let deliver: ([UInt8]) -> Void
    private var pending: [Frame?] = []
    private var head = 0
    private var bytes = 0
    private var available: UInt64 = 0
    private var isCancelled = false

    private var count: Int { pending.count - head }
    private var isEmpty: Bool { head >= pending.count }

    init(queue: DispatchQueue, deliver: @escaping ([UInt8]) -> Void) {
        self.deliver = deliver
        timer = DispatchSource.makeTimerSource(queue: queue)
        timer.setEventHandler { [weak self] in self?.flush() }
        timer.resume()
    }

    deinit {
        if !isCancelled {
            timer.cancel()
        }
    }

    func cancel() {
        guard !isCancelled else { return }
        isCancelled = true
        timer.cancel()
        pending.removeAll(keepingCapacity: false)
        head = 0
        bytes = 0
        available = 0
    }

    func reset() {
        guard !isCancelled else { return }
        timer.schedule(deadline: .distantFuture)
        pending.removeAll(keepingCapacity: false)
        head = 0
        bytes = 0
        available = 0
    }

    func submit(_ frame: [UInt8], mbps: Double, latency: Double, jitter: Double, loss: Double) {
        guard !isCancelled else { return }
        if loss > 0, Double.random(in: 0 ..< 100) < loss { return }
        if isEmpty, mbps == 0, latency == 0, jitter == 0 {
            deliver(frame)
            return
        }

        // Bound memory and the transmit backlog at very low rates.
        let now = DispatchTime.now().uptimeNanoseconds
        guard count < 8192, bytes + frame.count <= 8 * 1024 * 1024,
              bytes < 65536 || available <= now + 1_000_000_000 else { return }
        let duration = mbps == 0 ? 0 : UInt64((Double(frame.count) * 8000 / mbps).rounded(.up))
        available = max(available, now) + duration
        let variation = jitter == 0 ? 0 : Double.random(in: -jitter ... jitter)
        let propagation = UInt64(max(0, latency + variation) * 1_000_000)
        let lastDeadline = isEmpty ? 0 : (pending.last??.deadline ?? 0)
        let deadline = max(lastDeadline, available + propagation)
        pending.append(Frame(deadline: deadline, bytes: frame))
        bytes += frame.count
        if count == 1 { timer.schedule(deadline: DispatchTime(uptimeNanoseconds: deadline)) }
    }

    private func flush() {
        guard !isCancelled else { return }
        while head < pending.count, let first = pending[head] {
            if first.deadline > DispatchTime.now().uptimeNanoseconds {
                timer.schedule(deadline: DispatchTime(uptimeNanoseconds: first.deadline))
                compactIfNeeded()
                return
            }
            pending[head] = nil
            head += 1
            bytes -= first.bytes.count
            compactIfNeeded()
            deliver(first.bytes)
            if isCancelled { return }
        }
        pending.removeAll(keepingCapacity: false)
        head = 0
    }

    private func compactIfNeeded() {
        if head >= 512, head * 2 >= pending.count {
            pending.removeFirst(head)
            head = 0
        }
    }
}
