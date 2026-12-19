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
    }
}
