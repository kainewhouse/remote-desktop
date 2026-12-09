import Foundation

/// macOS virtual key codes (Carbon kVK_*), layout-independent ones plus ANSI letters.
public enum MacKey {
    public static let a: UInt16 = 0x00, s: UInt16 = 0x01, d: UInt16 = 0x02, f: UInt16 = 0x03
    public static let h: UInt16 = 0x04, g: UInt16 = 0x05, z: UInt16 = 0x06, x: UInt16 = 0x07
    public static let c: UInt16 = 0x08, v: UInt16 = 0x09, b: UInt16 = 0x0B, q: UInt16 = 0x0C
    public static let w: UInt16 = 0x0D, e: UInt16 = 0x0E, r: UInt16 = 0x0F, y: UInt16 = 0x10
    public static let t: UInt16 = 0x11, o: UInt16 = 0x1F, u: UInt16 = 0x20, i: UInt16 = 0x22
    public static let p: UInt16 = 0x23, l: UInt16 = 0x25, j: UInt16 = 0x26, k: UInt16 = 0x28
    public static let n: UInt16 = 0x2D, m: UInt16 = 0x2E
    public static let one: UInt16 = 0x12, two: UInt16 = 0x13, three: UInt16 = 0x14, four: UInt16 = 0x15
    public static let five: UInt16 = 0x17, six: UInt16 = 0x16, seven: UInt16 = 0x1A, eight: UInt16 = 0x1C
    public static let nine: UInt16 = 0x19, zero: UInt16 = 0x1D
    public static let equal: UInt16 = 0x18, minus: UInt16 = 0x1B, rightBracket: UInt16 = 0x1E
    public static let leftBracket: UInt16 = 0x21, quote: UInt16 = 0x27, semicolon: UInt16 = 0x29
    public static let backslash: UInt16 = 0x2A, comma: UInt16 = 0x2B, slash: UInt16 = 0x2C
    public static let period: UInt16 = 0x2F, grave: UInt16 = 0x32

    public static let returnKey: UInt16 = 0x24, tab: UInt16 = 0x30, space: UInt16 = 0x31
    public static let delete: UInt16 = 0x33, escape: UInt16 = 0x35, forwardDelete: UInt16 = 0x75
    public static let command: UInt16 = 0x37, shift: UInt16 = 0x38, capsLock: UInt16 = 0x39
    public static let option: UInt16 = 0x3A, control: UInt16 = 0x3B, rightCommand: UInt16 = 0x36
    public static let rightShift: UInt16 = 0x3C, rightOption: UInt16 = 0x3D, rightControl: UInt16 = 0x3E
    public static let function: UInt16 = 0x3F
    public static let home: UInt16 = 0x73, pageUp: UInt16 = 0x74, end: UInt16 = 0x77, pageDown: UInt16 = 0x79
    public static let leftArrow: UInt16 = 0x7B, rightArrow: UInt16 = 0x7C, downArrow: UInt16 = 0x7D, upArrow: UInt16 = 0x7E
    public static let f1: UInt16 = 0x7A, f2: UInt16 = 0x78, f3: UInt16 = 0x63, f4: UInt16 = 0x76
    public static let f5: UInt16 = 0x60, f6: UInt16 = 0x61, f7: UInt16 = 0x62, f8: UInt16 = 0x64
    public static let f9: UInt16 = 0x65, f10: UInt16 = 0x6D, f11: UInt16 = 0x67, f12: UInt16 = 0x6F
    public static let volumeUp: UInt16 = 0x48, volumeDown: UInt16 = 0x49, mute: UInt16 = 0x4A

    public static let functionKeys: [UInt16] = [f1, f2, f3, f4, f5, f6, f7, f8, f9, f10, f11, f12]

    public static func isModifier(_ code: UInt16) -> Bool {
        [command, shift, capsLock, option, control, rightCommand, rightShift, rightOption, rightControl, function].contains(code)
    }

    /// USB HID usage (keyboard page 0x07) → mac key code. Used for hardware keyboards on iOS.
    public static func fromHIDUsage(_ usage: Int) -> UInt16? {
        if let v = hidMap[usage] { return v }
        return nil
    }

    private static let hidMap: [Int: UInt16] = {
        var m: [Int: UInt16] = [:]
        let letters: [UInt16] = [a, b, c, d, e, f, g, h, i, j, k, l, m_, n, o, p, q, r, s, t, u, v, w, x, y, z]
        for (idx, code) in letters.enumerated() { m[0x04 + idx] = code }
        let digits: [UInt16] = [one, two, three, four, five, six, seven, eight, nine, zero]
        for (idx, code) in digits.enumerated() { m[0x1E + idx] = code }
        m[0x28] = returnKey; m[0x29] = escape; m[0x2A] = delete; m[0x2B] = tab; m[0x2C] = space
        m[0x2D] = minus; m[0x2E] = equal; m[0x2F] = leftBracket; m[0x30] = rightBracket; m[0x31] = backslash
        m[0x33] = semicolon; m[0x34] = quote; m[0x35] = grave; m[0x36] = comma; m[0x37] = period; m[0x38] = slash
        m[0x39] = capsLock
        for (idx, code) in functionKeys.enumerated() { m[0x3A + idx] = code }
        m[0x4A] = home; m[0x4B] = pageUp; m[0x4C] = forwardDelete; m[0x4D] = end; m[0x4E] = pageDown
        m[0x4F] = rightArrow; m[0x50] = leftArrow; m[0x51] = downArrow; m[0x52] = upArrow
        m[0x7F] = mute; m[0x80] = volumeUp; m[0x81] = volumeDown
        m[0xE0] = control; m[0xE1] = shift; m[0xE2] = option; m[0xE3] = command
        m[0xE4] = rightControl; m[0xE5] = rightShift; m[0xE6] = rightOption; m[0xE7] = rightCommand
        return m
    }()
    private static let m_: UInt16 = 0x2E
}
