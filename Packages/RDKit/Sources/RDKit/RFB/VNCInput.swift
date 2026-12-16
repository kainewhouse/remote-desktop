import Foundation

/// X11 keysyms used by RFB.
public enum Keysym {
    public static let backspace: UInt32 = 0xFF08, tab: UInt32 = 0xFF09, returnKey: UInt32 = 0xFF0D
    public static let escape: UInt32 = 0xFF1B, delete: UInt32 = 0xFFFF
    public static let home: UInt32 = 0xFF50, left: UInt32 = 0xFF51, up: UInt32 = 0xFF52, right: UInt32 = 0xFF53
    public static let down: UInt32 = 0xFF54, pageUp: UInt32 = 0xFF55, pageDown: UInt32 = 0xFF56, end: UInt32 = 0xFF57
    public static let f1: UInt32 = 0xFFBE
    public static let shiftL: UInt32 = 0xFFE1, shiftR: UInt32 = 0xFFE2
    public static let controlL: UInt32 = 0xFFE3, controlR: UInt32 = 0xFFE4
    public static let capsLock: UInt32 = 0xFFE5
    public static let altL: UInt32 = 0xFFE9, altR: UInt32 = 0xFFEA      // Option
    public static let superL: UInt32 = 0xFFEB, superR: UInt32 = 0xFFEC  // Command

    /// Keysym for a character (Latin-1 direct, otherwise Unicode keysym).
    public static func forCharacter(_ scalar: Unicode.Scalar) -> UInt32 {
        switch scalar {
        case "\n", "\r": return returnKey
        case "\t": return tab
        default:
            let v = scalar.value
            if (0x20...0x7E).contains(v) || (0xA0...0xFF).contains(v) { return v }
            return 0x0100_0000 | v
        }
    }

    public static func modifierKeysyms(_ m: Modifiers) -> [UInt32] {
        var out: [UInt32] = []
        if m.contains(.control) { out.append(controlL) }
        if m.contains(.option) { out.append(altL) }
        if m.contains(.shift) { out.append(shiftL) }
        if m.contains(.command) { out.append(superL) }
        return out
    }

    /// macOS virtual key code → keysym (US layout for character keys).
    public static func forMacKey(_ code: UInt16) -> UInt32? { macKeyMap[code] }

    private static let macKeyMap: [UInt16: UInt32] = {
        var m: [UInt16: UInt32] = [:]
        let chars: [(UInt16, Character)] = [
            (MacKey.a, "a"), (MacKey.b, "b"), (MacKey.c, "c"), (MacKey.d, "d"), (MacKey.e, "e"), (MacKey.f, "f"),
            (MacKey.g, "g"), (MacKey.h, "h"), (MacKey.i, "i"), (MacKey.j, "j"), (MacKey.k, "k"), (MacKey.l, "l"),
            (MacKey.m, "m"), (MacKey.n, "n"), (MacKey.o, "o"), (MacKey.p, "p"), (MacKey.q, "q"), (MacKey.r, "r"),
            (MacKey.s, "s"), (MacKey.t, "t"), (MacKey.u, "u"), (MacKey.v, "v"), (MacKey.w, "w"), (MacKey.x, "x"),
            (MacKey.y, "y"), (MacKey.z, "z"),
            (MacKey.one, "1"), (MacKey.two, "2"), (MacKey.three, "3"), (MacKey.four, "4"), (MacKey.five, "5"),
            (MacKey.six, "6"), (MacKey.seven, "7"), (MacKey.eight, "8"), (MacKey.nine, "9"), (MacKey.zero, "0"),
            (MacKey.equal, "="), (MacKey.minus, "-"), (MacKey.rightBracket, "]"), (MacKey.leftBracket, "["),
            (MacKey.quote, "'"), (MacKey.semicolon, ";"), (MacKey.backslash, "\\"), (MacKey.comma, ","),
            (MacKey.slash, "/"), (MacKey.period, "."), (MacKey.grave, "`"), (MacKey.space, " "),
        ]
        for (code, ch) in chars { m[code] = ch.unicodeScalars.first!.value }
        m[MacKey.returnKey] = returnKey; m[MacKey.tab] = tab; m[MacKey.delete] = backspace
        m[MacKey.escape] = escape; m[MacKey.forwardDelete] = delete
        m[MacKey.home] = home; m[MacKey.end] = end; m[MacKey.pageUp] = pageUp; m[MacKey.pageDown] = pageDown
        m[MacKey.leftArrow] = left; m[MacKey.rightArrow] = right; m[MacKey.upArrow] = up; m[MacKey.downArrow] = down
        for (i, code) in MacKey.functionKeys.enumerated() { m[code] = f1 + UInt32(i) }
        m[MacKey.command] = superL; m[MacKey.rightCommand] = superR
        m[MacKey.shift] = shiftL; m[MacKey.rightShift] = shiftR
        m[MacKey.option] = altL; m[MacKey.rightOption] = altR
        m[MacKey.control] = controlL; m[MacKey.rightControl] = controlR
        m[MacKey.capsLock] = capsLock
        return m
    }()
}

/// Collect just one UIKit event, never successive keystrokes. An ordinary soft
/// key becomes a single ordered write containing both press and release.
private final class RFBInputPacket {
    private var bytes = Data()
    private let write: (Data) -> Void

    init(write: @escaping (Data) -> Void) { self.write = write }

    func pointer(x: Int, y: Int, buttons: UInt8) {
        bytes.append(contentsOf: [5, buttons])
        bytes.appendBE(UInt16(clamping: x))
        bytes.appendBE(UInt16(clamping: y))
        if bytes.count >= 4096 && buttons & 0x78 == 0 { flush() }
    }

    func key(_ keysym: UInt32, down: Bool) {
        bytes.append(contentsOf: [4, down ? 1 : 0, 0, 0])
        bytes.appendBE(keysym)
        if !down && bytes.count >= 4096 { flush() }
    }

    func flush() {
        guard !bytes.isEmpty else { return }
        let payload = bytes
        bytes = Data()
        write(payload)
    }
}

/// Translates the app's `InputEvent`s into RFB pointer/key messages.
/// Pointer units for relative moves are framebuffer pixels.
public final class VNCInputTranslator {
    public var width: Int
    public var height: Int
    public private(set) var x: Double
    public private(set) var y: Double
    private var buttons: UInt8 = 0
    private var scrollX = 0.0, scrollY = 0.0
    /// Pixels of scroll per wheel click.
    public var scrollStep = 24.0

    private let pointer: (Int, Int, UInt8) -> Void
    private let key: (UInt32, Bool) -> Void
    private var packet: RFBInputPacket?

    public convenience init(width: Int, height: Int, write: @escaping (Data) -> Void) {
        let packet = RFBInputPacket(write: write)
        self.init(width: width, height: height, pointer: packet.pointer, key: packet.key)
        self.packet = packet
    }

    public init(width: Int, height: Int, pointer: @escaping (Int, Int, UInt8) -> Void, key: @escaping (UInt32, Bool) -> Void) {
        self.width = width; self.height = height
        self.x = Double(width) / 2; self.y = Double(height) / 2
        self.pointer = pointer; self.key = key
    }

    private func clamp() {
        x = min(max(0, x), Double(max(0, width - 1)))
        y = min(max(0, y), Double(max(0, height - 1)))
    }

    private func sendPointer(_ mask: UInt8? = nil) {
        pointer(Int(x.rounded()), Int(y.rounded()), mask ?? buttons)
    }

    private func bit(_ b: MouseButton) -> UInt8 {
        switch b { case .left: 1; case .middle: 2; case .right: 4 }
    }

    private func tap(_ keysym: UInt32, modifiers: Modifiers) {
        let mods = Keysym.modifierKeysyms(modifiers)
        mods.forEach { key($0, true) }
        key(keysym, true)
        key(keysym, false)
        mods.reversed().forEach { key($0, false) }
    }

    /// A tap already includes its release. Send both edges and any modifiers
    /// together. Real drags still flush each down, move and up immediately.
    public func click(_ button: MouseButton, at point: CGPoint?, modifiers: Modifiers) {
        if let point {
            x = Double(point.x) * Double(width)
            y = Double(point.y) * Double(height)
            clamp()
        }
        // Both RFB button messages carry the absolute position.
        translate(.button(button, down: true, clickCount: 1, modifiers: modifiers))
        translate(.button(button, down: false, clickCount: 1, modifiers: modifiers))
        packet?.flush()
    }

    public func handle(_ event: InputEvent) {
        translate(event)
        packet?.flush()
    }

    private func translate(_ event: InputEvent) {
        switch event {
        case .pointerAbsolute(let nx, let ny):
            x = nx * Double(width); y = ny * Double(height); clamp(); sendPointer()
        case .pointerRelative(let dx, let dy):
            x += dx; y += dy; clamp(); sendPointer()
        case .button(let b, let down, _, let modifiers):
            let mods = Keysym.modifierKeysyms(modifiers)
            if down {
                mods.forEach { key($0, true) }
                buttons |= bit(b)
                sendPointer()
            } else {
                buttons &= ~bit(b)
                sendPointer()
                mods.reversed().forEach { key($0, false) }
            }
        case .scroll(let dx, let dy, let phase):
            scrollX += dx; scrollY += dy
            func clicks(_ v: inout Double) -> Int {
                let n = Int(v / scrollStep)
                v -= Double(n) * scrollStep
                return n
            }
            let cy = clicks(&scrollY), cx = clicks(&scrollX)
            // Positive dy = scroll up (button 4 = 8); negative = down (button 5 = 16).
            for _ in 0..<abs(cy) {
                let b: UInt8 = cy > 0 ? 8 : 16
                sendPointer(buttons | b); sendPointer(buttons)
            }
            for _ in 0..<abs(cx) {
                let b: UInt8 = cx > 0 ? 32 : 64
                sendPointer(buttons | b); sendPointer(buttons)
            }
            if phase == .ended { scrollX = 0; scrollY = 0 }
        case .key(let code, let down, _):
            if let ks = Keysym.forMacKey(code) { key(ks, down) }
        case .keyTap(let code, let modifiers):
            if let ks = Keysym.forMacKey(code) { tap(ks, modifiers: modifiers) }
        case .text(let s):
            for scalar in s.unicodeScalars {
                let ks = Keysym.forCharacter(scalar)
                key(ks, true); key(ks, false)
            }
        }
    }
}
