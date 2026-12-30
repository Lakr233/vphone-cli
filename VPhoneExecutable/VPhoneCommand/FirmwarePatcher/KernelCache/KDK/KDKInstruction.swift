// Raw predicates used by reference dataflow recovery, matching the pinned
// arm64-cgo scanner. This is analysis only: all emitted instructions go through
// ARM64Encoder. ADRP/B/BL candidates are additionally decoded with Capstone.
import VPhonePatchKit

enum KDKInstruction {
    static func sign(_ value: UInt64, _ bits: Int) -> Int64 {
        Int64(bitPattern: value << (64 - bits)) >> (64 - bits)
    }

    static func adrp(_ word: UInt32, _ pc: UInt64) -> UInt64 {
        let imm = UInt64((word >> 29) & 3) | UInt64((word >> 5) & 0x7FFFF) << 2
        return (pc & ~UInt64(0xFFF)) &+ UInt64(bitPattern: sign(imm, 21) << 12)
    }

    static func branch(_ word: UInt32, _ pc: UInt64) -> UInt64? {
        let delta: Int64
        if ARM64Inst.isBorBL(word) {
            delta = sign(UInt64(word & 0x03FF_FFFF) << 2, 28)
        } else if word & 0xFF00_0010 == 0x5400_0000 || word & 0x7E00_0000 == 0x3400_0000 {
            delta = sign(UInt64((word >> 5) & 0x7FFFF) << 2, 21)
        } else if word & 0x7E00_0000 == 0x3600_0000 {
            delta = sign(UInt64((word >> 5) & 0x3FFF) << 2, 16)
        } else {
            return nil
        }
        return pc &+ UInt64(bitPattern: delta)
    }

    static func ret(_ w: UInt32) -> Bool {
        w & 0xFFFF_FC1F == 0xD65F_0000 || w == 0xD65F_0BFF || w == 0xD65F_0FFF
    }

    static func brk(_ w: UInt32) -> Bool {
        w & 0xFFE0_001F == 0xD420_0000
    }

    static func br(_ w: UInt32) -> Bool {
        w & 0xFFFF_FC1F == 0xD61F_0000
    }

    static func blr(_ w: UInt32) -> Bool {
        w & 0xFFFF_FC1F == 0xD63F_0000
    }

    static func b(_ w: UInt32) -> Bool {
        w & 0xFC00_0000 == 0x1400_0000
    }

    static func authJump(_ w: UInt32) -> Bool {
        w & 0xFEFF_F000 == 0xD61F_0000 && !br(w)
    }

    static func authCall(_ w: UInt32) -> Bool {
        w & 0xFEFF_F000 == 0xD63F_0000 && !blr(w)
    }

    static func linear(_ w: UInt32) -> Bool {
        branch(w, 0) == nil && !blr(w) && !br(w) && w & 0xFFFF_FC1F != 0xD65F_0000
    }

    static func add(_ w: UInt32) -> Bool {
        w & 0xFF00_0000 == 0x9100_0000 || w & 0xFF20_0000 == 0x8B00_0000
    }

    static func store(_ w: UInt32) -> Bool {
        w & 0xFFC0_0000 == 0xF800_0000 || w & 0xFFC0_0000 == 0xF900_0000
    }

    static func storePair(_ w: UInt32) -> Bool {
        w & 0xFE00_0000 == 0xA800_0000 && w & 0x0040_0000 == 0
    }

    static func writes(_ w: UInt32, _ register: UInt32) -> Bool {
        register < 31 && writtenRegisters(w) >> register & 1 != 0
    }

    /// The general registers the instruction changes, a bit for each of x0 to x30.
    ///
    /// Some instructions keep something else where others name their result: CCMP
    /// has flags there, PRFM the kind of prefetch, a store its source, SME a slice.
    /// Taking one of them for a write loses the page the register holds, and every
    /// reference to it after that point. Where the encoding leaves a doubt, the
    /// answer names the register.
    static func writtenRegisters(_ w: UInt32) -> UInt32 {
        let rd = bit(ARM64Inst.rd(w))
        // Bits 28...25 name the encoding group.
        switch (w >> 25) & 0xF {
        case 0b0100, 0b0110, 0b1100, 0b1110:
            return writtenByMemoryAccess(w)
        case 0b0111, 0b1111:
            return movesToGeneralRegister(w) ? rd : 0
        case 0b0000:
            // SME, UDF and GENTER.
            return 0
        case 0b0010:
            // SVE. Only its counts give a general register; bit 31 marks loads and stores.
            return w >> 31 == 0 ? rd : 0
        case 0b1010, 0b1011:
            // PACIASP and its kind sign x30, PACIA1716 and its kind x17.
            if w & 0xFFFF_F01F == 0xD503_201F {
                switch (w >> 5) & 0x7F {
                case 7, 24 ... 31: return bit(30)
                case 8 ... 15: return bit(17)
                default: return 0
                }
            }
            // MRS and SYSL write the register, MSR and SYS read it.
            return w & 0xFFA0_0000 == 0xD520_0000 ? rd : 0
        default:
            // CCMP and CCMN write flags alone.
            return w & 0x1FE0_0000 == 0x1A40_0000 ? 0 : rd
        }
    }

    private static func bit(_ register: UInt32) -> UInt32 {
        register < 31 ? 1 << register : 0
    }

    private static func writtenByMemoryAccess(_ w: UInt32) -> UInt32 {
        let rt = bit(ARM64Inst.rd(w)), base = bit(ARM64Inst.rn(w)), rs = bit(ARM64Inst.rm(w)), rt2 = bit((w >> 10) & 31)
        let simd = w & 0x0400_0000 != 0, option = (w >> 22) & 3
        let isLoad = option & 1 != 0, high = option & 2 != 0
        switch (w >> 28) & 3 {
        case 0 where simd:
            // LD1...LD4 and ST1...ST4; the post-indexed forms move the base.
            return high ? base : 0
        case 0:
            let pair = w & 0x0020_0000 != 0
            if pair, high {
                return rs // CAS
            }
            if pair, w >> 31 == 0 {
                return rs | bit(ARM64Inst.rm(w) + 1) // CASP
            }
            if isLoad {
                return pair ? rt | rt2 : rt
            }
            return high ? 0 : rs // STLR, or STXR with its status
        case 1 where w & 0x0100_0000 == 0:
            // LDR of a literal, and PRFM of one.
            return simd || w >> 30 == 3 ? 0 : rt
        case 1:
            // LDAPUR, memory tags, and the copies whose registers all move on.
            return rt | base | rs
        case 2:
            return (high ? base : 0) | (isLoad && !simd ? rt | rt2 : 0)
        default:
            let isPrefetch = w >> 30 == 3 && option == 2
            let loaded = simd || option == 0 || isPrefetch ? 0 : rt
            let mode = (w >> 10) & 3
            if w & 0x0100_0000 != 0 {
                return loaded
            }
            if w & 0x0020_0000 == 0 {
                return mode & 1 != 0 ? loaded | base : loaded
            }
            switch mode {
            case 0: return rt // LDADD, SWP and LDAPR
            case 2: return loaded
            default: return mode == 3 ? rt | base : rt // LDRAA
            }
        }
    }

    /// FMOV and FCVT to a general register, UMOV and SMOV.
    private static func movesToGeneralRegister(_ w: UInt32) -> Bool {
        let operation = (w >> 16) & 7
        if w & 0x5F20_FC00 == 0x1E20_0000 {
            return operation != 2 && operation != 3 && operation != 7
        }
        if w & 0x5F20_0000 == 0x1E00_0000 {
            return operation < 2
        }
        if w & 0xBFE0_8400 == 0x0E00_0400 {
            let kind = (w >> 11) & 15
            return kind == 5 || kind == 7
        }
        return false
    }
}
