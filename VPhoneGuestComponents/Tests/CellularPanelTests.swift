@main
enum VPhoneCellularPanelTests {
    static func main() {
        for first in VPhoneCellularRadio.allCases {
            for second in VPhoneCellularRadio.allCases {
                let initial = VPhoneCellularConfiguration().changing(\.first, to: first).changing(\.second, to: second)
                assert(initial.data == initial.registered.first ?? 0)
                for data in [0] + initial.registered {
                    for voice in initial.registered {
                        let base = initial.changing(\.data, to: data).changing(\.voice, to: voice)
                        for slot in base.registered {
                            let key = slot == 1 ? \VPhoneCellularConfiguration.firstOn : \.secondOn
                            let off = base.changing(key, to: false)
                            let fallback = off.registered.first ?? 0
                            assert(off.data == (data == slot ? fallback : data))
                            assert(off.voice == (voice == slot ? fallback : voice))
                            let on = off.changing(key, to: true)
                            assert(on.registered == base.registered && on.data == off.data)
                            assert(on.voice == (off.voice == 0 ? slot : off.voice))
                        }
                    }
                }
            }
        }

        // Carrier name sanitization edge cases.
        let fallback = "Test Carrier 1"
        assert(VPhoneCellularConfiguration.sanitizedCarrierName("Test Carrier 2", fallback: fallback) == "Test Carrier 2")
        assert(VPhoneCellularConfiguration.sanitizedCarrierName("", fallback: fallback) == fallback)
        assert(VPhoneCellularConfiguration.sanitizedCarrierName("   \t\n\r  ", fallback: fallback) == fallback)
        assert(VPhoneCellularConfiguration.sanitizedCarrierName("\u{0000}\u{0007}\u{001B}", fallback: fallback) == fallback)
        assert(VPhoneCellularConfiguration.sanitizedCarrierName("My\u{0000}\n\r\tCarrier\u{0007}", fallback: fallback) == "MyCarrier")

        // Leading spaces + 32 chars should preserve all 32 characters after trimming.
        let thirtyTwo = String(repeating: "x", count: 32)
        assert(VPhoneCellularConfiguration.sanitizedCarrierName("   " + thirtyTwo, fallback: fallback) == thirtyTwo)

        // A space at character 32 must be trimmed after truncation, never leaving trailing whitespace.
        let thirtyOne = String(repeating: "a", count: 31)
        assert(VPhoneCellularConfiguration.sanitizedCarrierName(thirtyOne + " b", fallback: fallback) == thirtyOne)
        let thirty = String(repeating: "b", count: 30)
        assert(VPhoneCellularConfiguration.sanitizedCarrierName("  " + thirty + "   z", fallback: fallback) == thirty)
    }
}
