import UIKit
import RDKit

/// US-ANSI character → mac virtual key code (+ whether shift is needed).
enum KeyMap {
    struct Key { let code: UInt16; let shift: Bool }

    static func key(for char: Character) -> Key? { table[char] }

    private static let table: [Character: Key] = {
        var t: [Character: Key] = [:]
        let letters: [(Character, UInt16)] = [
            ("a", MacKey.a), ("b", MacKey.b), ("c", MacKey.c), ("d", MacKey.d), ("e", MacKey.e),
            ("f", MacKey.f), ("g", MacKey.g), ("h", MacKey.h), ("i", MacKey.i), ("j", MacKey.j),
            ("k", MacKey.k), ("l", MacKey.l), ("m", MacKey.m), ("n", MacKey.n), ("o", MacKey.o),
            ("p", MacKey.p), ("q", MacKey.q), ("r", MacKey.r), ("s", MacKey.s), ("t", MacKey.t),
            ("u", MacKey.u), ("v", MacKey.v), ("w", MacKey.w), ("x", MacKey.x), ("y", MacKey.y),
            ("z", MacKey.z),
        ]
        for (ch, code) in letters {
            t[ch] = Key(code: code, shift: false)
            t[Character(ch.uppercased())] = Key(code: code, shift: true)
        }
        let plain: [(Character, UInt16)] = [
            ("1", MacKey.one), ("2", MacKey.two), ("3", MacKey.three), ("4", MacKey.four), ("5", MacKey.five),
            ("6", MacKey.six), ("7", MacKey.seven), ("8", MacKey.eight), ("9", MacKey.nine), ("0", MacKey.zero),
            ("-", MacKey.minus), ("=", MacKey.equal), ("[", MacKey.leftBracket), ("]", MacKey.rightBracket),
            ("\\", MacKey.backslash), (";", MacKey.semicolon), ("'", MacKey.quote), (",", MacKey.comma),
            (".", MacKey.period), ("/", MacKey.slash), ("`", MacKey.grave), (" ", MacKey.space),
            ("\t", MacKey.tab),
        ]
        for (ch, code) in plain { t[ch] = Key(code: code, shift: false) }
        let shifted: [(Character, UInt16)] = [
            ("!", MacKey.one), ("@", MacKey.two), ("#", MacKey.three), ("$", MacKey.four), ("%", MacKey.five),
            ("^", MacKey.six), ("&", MacKey.seven), ("*", MacKey.eight), ("(", MacKey.nine), (")", MacKey.zero),
            ("_", MacKey.minus), ("+", MacKey.equal), ("{", MacKey.leftBracket), ("}", MacKey.rightBracket),
            ("|", MacKey.backslash), (":", MacKey.semicolon), ("\"", MacKey.quote), ("<", MacKey.comma),
            (">", MacKey.period), ("?", MacKey.slash), ("~", MacKey.grave),
        ]
        for (ch, code) in shifted { t[ch] = Key(code: code, shift: true) }
        return t
    }()

    /// Hardware keyboard modifier flags → protocol modifiers.
    static func modifiers(from flags: UIKeyModifierFlags) -> Modifiers {
        var m: Modifiers = []
        if flags.contains(.shift) { m.insert(.shift) }
        if flags.contains(.control) { m.insert(.control) }
        if flags.contains(.alternate) { m.insert(.option) }
        if flags.contains(.command) { m.insert(.command) }
        if flags.contains(.alphaShift) { m.insert(.capsLock) }
        return m
    }
}

/// Sticky modifiers from the accessory bar: tap = one-shot, double tap = lock.
final class ModifierState {
    private(set) var oneShot: Modifiers = []
    private(set) var locked: Modifiers = []
    var onChange: (() -> Void)?

    var active: Modifiers { oneShot.union(locked) }

    func tap(_ m: Modifiers) {
        if locked.contains(m) {
            locked.remove(m)
        } else if oneShot.contains(m) {
            oneShot.remove(m)
        } else {
            oneShot.insert(m)
        }
        onChange?()
    }

    func lock(_ m: Modifiers) {
        oneShot.remove(m)
        locked.insert(m)
        onChange?()
    }

    /// Called after a key or click consumed the one-shot modifiers.
    func consume() {
        guard !oneShot.isEmpty else { return }
        oneShot = []
        onChange?()
    }

    func clearAll() {
        oneShot = []
        locked = []
        onChange?()
    }
}
