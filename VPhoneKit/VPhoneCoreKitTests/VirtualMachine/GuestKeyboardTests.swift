import Testing
@testable import VPhoneCoreKit

/// The Mac's key events as presses and releases of the guest's keyboard, and
/// that no key stays down in the guest.
@Suite("Guest keyboard")
struct GuestKeyboardTests {
    private typealias Event = VPhoneGuestKeyboard.Event

    // kVK_* codes, and the Linux codes they become.
    private let a: UInt16 = 0x00, c: UInt16 = 0x08, leftShift: UInt16 = 0x38, rightShift: UInt16 = 0x3C
    private let leftCommand: UInt16 = 0x37, capsLock: UInt16 = 0x39
    private let keyA: UInt16 = 30, keyC: UInt16 = 46, keyLeftShift: UInt16 = 42, keyRightShift: UInt16 = 54
    private let keyLeftCommand: UInt16 = 125, keyCapsLock: UInt16 = 58

    // NSEvent.modifierFlags: the family flag, and the side the key is on.
    private let shift: UInt = 1 << 17, leftSide: UInt = 0x2, rightSide: UInt = 0x4
    private let command: UInt = 1 << 20, leftCommandSide: UInt = 0x8

    private func down(_ code: UInt16) -> Event { Event(code: code, isDown: true) }
    private func up(_ code: UInt16) -> Event { Event(code: code, isDown: false) }

    // MARK: - Keys

    @Test
    func `a held key goes down once, whatever the Mac repeats`() {
        var keyboard = VPhoneGuestKeyboard()
        #expect(keyboard.press(a, isRepeat: false) == [down(keyA)])
        #expect(keyboard.press(a, isRepeat: true).isEmpty)
        #expect(keyboard.press(a, isRepeat: true).isEmpty)
        #expect(keyboard.release(a) == [up(keyA)])
        #expect(keyboard.heldCodes.isEmpty)
    }

    @Test
    func `a repeat or release of a key pressed elsewhere is not sent`() {
        var keyboard = VPhoneGuestKeyboard()
        #expect(keyboard.press(a, isRepeat: true).isEmpty)
        #expect(keyboard.release(a).isEmpty)
    }

    @Test
    func `a second press makes up for a lost release`() {
        var keyboard = VPhoneGuestKeyboard()
        _ = keyboard.press(a, isRepeat: false)
        #expect(keyboard.press(a, isRepeat: false) == [up(keyA), down(keyA)])
        #expect(keyboard.heldCodes == [keyA])
    }

    @Test
    func `a key the keyboard does not have sends nothing`() {
        var keyboard = VPhoneGuestKeyboard()
        // fn and JIS 英数 go through vphoned.
        for keyCode: UInt16 in [0x3F, 0x66] {
            #expect(keyboard.press(keyCode, isRepeat: false).isEmpty)
            #expect(keyboard.changeModifier(keyCode, flags: 1 << 23).isEmpty)
        }
        #expect(keyboard.heldCodes.isEmpty)
    }

    // MARK: - Focus

    @Test
    func `losing the focus releases every key, the last one first`() {
        var keyboard = VPhoneGuestKeyboard()
        _ = keyboard.changeModifier(leftCommand, flags: command | leftCommandSide)
        _ = keyboard.press(c, isRepeat: false)
        #expect(keyboard.releaseAll() == [up(keyC), up(keyLeftCommand)])
        // What the Mac still sends for them afterwards changes nothing.
        #expect(keyboard.press(c, isRepeat: true).isEmpty)
        #expect(keyboard.release(c).isEmpty)
        #expect(keyboard.changeModifier(leftCommand, flags: 0).isEmpty)
        #expect(keyboard.releaseAll().isEmpty)
    }

    // MARK: - Modifiers

    @Test
    func `each Shift goes up with its own key while the other stays down`() {
        var keyboard = VPhoneGuestKeyboard()
        #expect(keyboard.changeModifier(leftShift, flags: shift | leftSide) == [down(keyLeftShift)])
        #expect(keyboard.changeModifier(rightShift, flags: shift | leftSide | rightSide) == [down(keyRightShift)])
        #expect(keyboard.changeModifier(rightShift, flags: shift | leftSide) == [up(keyRightShift)])
        #expect(keyboard.changeModifier(leftShift, flags: 0) == [up(keyLeftShift)])
    }

    @Test
    func `events without a side go by the flag`() {
        var keyboard = VPhoneGuestKeyboard()
        #expect(keyboard.changeModifier(rightShift, flags: shift) == [down(keyRightShift)])
        #expect(keyboard.changeModifier(rightShift, flags: 0) == [up(keyRightShift)])
    }

    @Test
    func `no Shift stays down once the flag is off`() {
        var keyboard = VPhoneGuestKeyboard()
        _ = keyboard.changeModifier(leftShift, flags: shift | leftSide)
        _ = keyboard.changeModifier(rightShift, flags: shift | leftSide | rightSide)
        #expect(Set(keyboard.changeModifier(leftShift, flags: 0)) == [up(keyLeftShift), up(keyRightShift)])
        #expect(keyboard.heldCodes.isEmpty)
    }

    @Test
    func `a paused guest takes releases and no presses`() {
        var keyboard = VPhoneGuestKeyboard()
        _ = keyboard.changeModifier(leftShift, flags: shift | leftSide)
        #expect(keyboard.changeModifier(leftCommand, flags: shift | leftSide | command | leftCommandSide,
                                        acceptsPresses: false).isEmpty)
        #expect(keyboard.changeModifier(capsLock, flags: 1 << 16, acceptsPresses: false).isEmpty)
        #expect(keyboard.changeModifier(leftShift, flags: 0, acceptsPresses: false) == [up(keyLeftShift)])
        #expect(keyboard.heldCodes.isEmpty)
    }

    @Test
    func `Caps Lock is pressed for every change, on and off`() {
        var keyboard = VPhoneGuestKeyboard()
        #expect(keyboard.changeModifier(capsLock, flags: 1 << 16) == [down(keyCapsLock)])
        #expect(keyboard.release(capsLock) == [up(keyCapsLock)])
        #expect(keyboard.changeModifier(capsLock, flags: 0) == [down(keyCapsLock)])
        #expect(keyboard.releaseAll() == [up(keyCapsLock)])
    }

    // MARK: - Key Codes

    @Test
    func `every key a US or ISO keyboard has reaches the keyboard or vphoned`() {
        for keyCode in VPhoneGuestKeyMap.keyboardUsages.keys {
            #expect(
                VPhoneGuestKeyboard.code(forKeyCode: keyCode) != nil
                    || VPhoneGuestKeyMap.usage(forDroppedKeyCode: keyCode) != nil,
                "kVK 0x\(String(keyCode, radix: 16))",
            )
        }
        #expect(Set(VPhoneGuestKeyboard.codes.values).count == VPhoneGuestKeyboard.codes.count)
    }
}
