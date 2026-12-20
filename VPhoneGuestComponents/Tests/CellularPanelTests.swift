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

        // Default configurations and carrier name sanitization edge cases.
        let defaults = VPhoneCellularConfiguration()
        assert(defaults.carrier1 == "Carrier")
        assert(defaults.carrier2 == "Carrier 2")
        let enabledDefault = VPhoneCellularConfiguration.defaultConfiguration(enabled: true)
        assert(enabledDefault.enabled)
        assert(enabledDefault.first == .nr && enabledDefault.second == .off)
        assert(enabledDefault.firstOn && !enabledDefault.secondOn)
        assert(enabledDefault.data == 1 && enabledDefault.voice == 1)
        assert(enabledDefault.carrier1 == "Carrier" && enabledDefault.carrier2 == "Carrier 2")
        let disabledDefault = VPhoneCellularConfiguration.defaultConfiguration(enabled: false)
        assert(!disabledDefault.enabled)
        assert(disabledDefault.first == .off && disabledDefault.second == .off)
        assert(!disabledDefault.firstOn && !disabledDefault.secondOn)
        assert(disabledDefault.data == 0 && disabledDefault.voice == 0)
        assert(disabledDefault.carrier1 == "Carrier" && disabledDefault.carrier2 == "Carrier 2")
        let fallback = VPhoneCellularConfiguration.defaultCarrier1
        assert(VPhoneCellularConfiguration.sanitizedCarrierName("Carrier 2", fallback: fallback) == "Carrier 2")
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
