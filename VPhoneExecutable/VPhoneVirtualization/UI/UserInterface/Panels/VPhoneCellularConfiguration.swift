import Foundation

enum VPhoneCellularRadio: String, CaseIterable {
    case off, wcdma, lte, nrnsa, nr
}

struct VPhoneCellularConfiguration: Equatable {
    static let defaultCarrier1 = "Carrier"
    static let defaultCarrier2 = "Carrier 2"

    var enabled = false
    var first = VPhoneCellularRadio.off
    var second = VPhoneCellularRadio.off
    var data = 0
    var voice = 0
    var firstOn = false
    var secondOn = false
    var carrier1 = defaultCarrier1
    var carrier2 = defaultCarrier2

    static func defaultConfiguration(enabled: Bool) -> Self {
        guard enabled else { return Self(enabled: false) }
        return Self(
            enabled: true,
            first: .nr,
            second: .off,
            data: 1,
            voice: 1,
            firstOn: true,
            secondOn: false,
            carrier1: defaultCarrier1,
            carrier2: defaultCarrier2
        )
    }

    static func sanitizedCarrierName(_ raw: String, fallback: String) -> String {
        let disallowed = CharacterSet.controlCharacters.union(.newlines)
        let filtered = String(raw.unicodeScalars.filter { !disallowed.contains($0) })
        let trimmed = filtered.trimmingCharacters(in: .whitespacesAndNewlines)
        let bounded = String(trimmed.prefix(32)).trimmingCharacters(in: .whitespacesAndNewlines)
        return bounded.isEmpty ? fallback : bounded
    }

    var registered: [Int] {
        [firstOn ? 1 : nil, secondOn ? 2 : nil].compactMap { $0 }
    }

    var parameters: [String: Any] {
        ["enabled": enabled, "line1": first.rawValue, "line2": second.rawValue, "data_line": data,
         "voice_line": voice, "line1_enabled": firstOn, "line2_enabled": secondOn,
         "carrier1": carrier1, "carrier2": carrier2]
    }

    func changing<Value>(_ key: WritableKeyPath<Self, Value>, to value: Value) -> Self {
        var next = self
        next[keyPath: key] = value
        if next.first == .off || first == .off { next.firstOn = next.first != .off }
        if next.second == .off || second == .off { next.secondOn = next.second != .off }
        if !next.registered.contains(next.voice) { next.voice = next.registered.first ?? 0 }
        if !next.registered.contains(next.data), next.data != 0 || (first == .off && second == .off) {
            next.data = next.registered.first ?? 0
        }
        return next
    }
}
