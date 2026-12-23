// MARK: - Guest Keyboard

/// Turns the key events a VM window gets from the Mac into presses and releases
/// of the guest's VirtIO keyboard, and remembers which keys it holds down.
///
/// The guest repeats a held key by itself, so the Mac's repeats are not sent.
/// A key left down in the guest would therefore repeat until its release
/// arrives, and the Mac delivers that only to the window that has the focus:
/// `releaseAll()` lets go of everything when the window loses it.
public struct VPhoneGuestKeyboard: Sendable {
    /// One change of a key, by its Linux input code (`KEY_*`).
    public struct Event: Hashable, Sendable {
        public let code: UInt16
        public let isDown: Bool

        public init(code: UInt16, isDown: Bool) {
            self.code = code
            self.isDown = isDown
        }
    }

    /// Codes held down in the guest, in the order they were pressed.
    public private(set) var heldCodes: [UInt16] = []

    public init() {}

    // MARK: - Keys

    /// A key-down with the virtual key code `keyCode` (`kVK_*`).
    public mutating func press(_ keyCode: UInt16, isRepeat: Bool) -> [Event] {
        guard !isRepeat, let code = Self.codes[keyCode] else { return [] }
        // A second press without a release in between: the release was lost.
        return release(code: code) + press(code: code)
    }

    /// A key-up. A key the guest does not hold needs no release.
    public mutating func release(_ keyCode: UInt16) -> [Event] {
        guard let code = Self.codes[keyCode] else { return [] }
        return release(code: code)
    }

    /// Lets go of every held key, the last pressed first, so a shortcut's
    /// letter goes before its modifiers.
    public mutating func releaseAll() -> [Event] {
        let events = heldCodes.reversed().map { Event(code: $0, isDown: false) }
        heldCodes.removeAll()
        return events
    }

    // MARK: - Modifiers

    /// A flags-changed event: `keyCode` is the modifier that changed, `flags`
    /// the raw `NSEvent.modifierFlags` after it. `acceptsPresses` is false while
    /// the guest is paused, when only releases go through.
    public mutating func changeModifier(_ keyCode: UInt16, flags: UInt, acceptsPresses: Bool = true) -> [Event] {
        if keyCode == Self.capsLockKeyCode {
            // The Mac reports one change for each press of Caps Lock, on or
            // off, and never its release. The guest's key toggles on a press.
            return acceptsPresses ? press(keyCode, isRepeat: false) : []
        }
        var events: [Event] = []
        if let modifier = Self.modifiers[keyCode], let code = Self.codes[keyCode] {
            if modifier.isDown(in: flags) {
                if acceptsPresses, !heldCodes.contains(code) {
                    events += press(code: code)
                }
            } else {
                events += release(code: code)
            }
        }
        // Neither Shift is down once the flag is off, whichever key changed.
        for (keyCode, modifier) in Self.modifiers where flags & modifier.flag == 0 {
            events += release(keyCode)
        }
        return events
    }

    private mutating func press(code: UInt16) -> [Event] {
        heldCodes.append(code)
        return [Event(code: code, isDown: true)]
    }

    private mutating func release(code: UInt16) -> [Event] {
        guard let index = heldCodes.firstIndex(of: code) else { return [] }
        heldCodes.remove(at: index)
        return [Event(code: code, isDown: false)]
    }

    /// `kVK_CapsLock`. A change of it is a press; the caller releases it
    /// `capsLockHold` seconds later.
    public static let capsLockKeyCode: UInt16 = 0x39

    /// iOS ignores a shorter press of Caps Lock.
    public static let capsLockHold = 0.2

    /// A modifier key: `flag` is set while the left or the right one is down,
    /// `side` only while this one is (`NX_DEVICE*KEYMASK`). Events made by a
    /// program may leave the side out; `flag` decides then.
    struct Modifier {
        let flag: UInt
        let side: UInt
        let otherSide: UInt

        func isDown(in flags: UInt) -> Bool {
            flags & (side | otherSide) == 0 ? flags & flag != 0 : flags & side != 0
        }
    }

    static let modifiers: [UInt16: Modifier] = [
        0x38: Modifier(flag: 1 << 17, side: 0x0002, otherSide: 0x0004), // Left Shift
        0x3C: Modifier(flag: 1 << 17, side: 0x0004, otherSide: 0x0002), // Right Shift
        0x3B: Modifier(flag: 1 << 18, side: 0x0001, otherSide: 0x2000), // Left Control
        0x3E: Modifier(flag: 1 << 18, side: 0x2000, otherSide: 0x0001), // Right Control
        0x3A: Modifier(flag: 1 << 19, side: 0x0020, otherSide: 0x0040), // Left Option
        0x3D: Modifier(flag: 1 << 19, side: 0x0040, otherSide: 0x0020), // Right Option
        0x37: Modifier(flag: 1 << 20, side: 0x0008, otherSide: 0x0010), // Left Command
        0x36: Modifier(flag: 1 << 20, side: 0x0010, otherSide: 0x0008), // Right Command
    ]

    // MARK: - Key Codes

    /// The Linux input code (`KEY_*`) of a macOS virtual key code (`kVK_*`), or
    /// nil for a key the VirtIO keyboard does not have.
    public static func code(forKeyCode keyCode: UInt16) -> UInt16? {
        codes[keyCode]
    }

    static let codes: [UInt16: UInt16] = [
        0x00: 30, // A
        0x01: 31, // S
        0x02: 32, // D
        0x03: 33, // F
        0x04: 35, // H
        0x05: 34, // G
        0x06: 44, // Z
        0x07: 45, // X
        0x08: 46, // C
        0x09: 47, // V
        0x0A: 86, // ISO Section -> KEY_102ND
        0x0B: 48, // B
        0x0C: 16, // Q
        0x0D: 17, // W
        0x0E: 18, // E
        0x0F: 19, // R
        0x10: 21, // Y
        0x11: 20, // T
        0x12: 2, // 1
        0x13: 3, // 2
        0x14: 4, // 3
        0x15: 5, // 4
        0x16: 7, // 6
        0x17: 6, // 5
        0x18: 13, // =
        0x19: 10, // 9
        0x1A: 8, // 7
        0x1B: 12, // -
        0x1C: 9, // 8
        0x1D: 11, // 0
        0x1E: 27, // ]
        0x1F: 24, // O
        0x20: 22, // U
        0x21: 26, // [
        0x22: 23, // I
        0x23: 25, // P
        0x24: 28, // Return -> KEY_ENTER
        0x25: 38, // L
        0x26: 36, // J
        0x27: 40, // '
        0x28: 37, // K
        0x29: 39, // ;
        0x2A: 43, // \
        0x2B: 51, // ,
        0x2C: 53, // /
        0x2D: 49, // N
        0x2E: 50, // M
        0x2F: 52, // .
        0x30: 15, // Tab
        0x31: 57, // Space
        0x32: 41, // `
        0x33: 14, // Delete -> KEY_BACKSPACE
        0x35: 1, // Escape
        0x36: 126, // Right Command -> KEY_RIGHTMETA
        0x37: 125, // Left Command -> KEY_LEFTMETA
        0x38: 42, // Left Shift
        0x39: 58, // CapsLock
        0x3A: 56, // Left Option -> KEY_LEFTALT
        0x3B: 29, // Left Control
        0x3C: 54, // Right Shift
        0x3D: 100, // Right Option -> KEY_RIGHTALT
        0x3E: 97, // Right Control
        0x41: 83, // KP .
        0x43: 55, // KP *
        0x45: 78, // KP +
        0x47: 69, // KP Clear -> KEY_NUMLOCK
        0x48: 115, // Volume Up
        0x49: 114, // Volume Down
        0x4A: 113, // Mute
        0x4B: 98, // KP /
        0x4C: 96, // KP Enter
        0x4E: 74, // KP -
        0x51: 117, // KP =
        0x52: 82, // KP 0
        0x53: 79, // KP 1
        0x54: 80, // KP 2
        0x55: 81, // KP 3
        0x56: 75, // KP 4
        0x57: 76, // KP 5
        0x58: 77, // KP 6
        0x59: 71, // KP 7
        0x5B: 72, // KP 8
        0x5C: 73, // KP 9
        0x60: 63, // F5
        0x61: 64, // F6
        0x62: 65, // F7
        0x63: 61, // F3
        0x64: 66, // F8
        0x65: 67, // F9
        0x67: 87, // F11
        0x6D: 68, // F10
        0x6F: 88, // F12
        0x72: 110, // Help / Insert
        0x73: 102, // Home
        0x74: 104, // PageUp
        0x75: 111, // Forward Delete
        0x76: 62, // F4
        0x77: 107, // End
        0x78: 60, // F2
        0x79: 109, // PageDown
        0x7A: 59, // F1
        0x7B: 105, // Left
        0x7C: 106, // Right
        0x7D: 108, // Down
        0x7E: 103, // Up
    ]
}
