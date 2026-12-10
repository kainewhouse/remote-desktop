import Foundation
import CoreGraphics
import ApplicationServices
import RDKit

/// Injects mouse/keyboard events with CGEvent. One per client connection; used only on
/// that connection's queue.
final class InputInjector {
    /// Display the client is viewing; absolute pointer coordinates map into it.
    var displayID: CGDirectDisplayID = CGMainDisplayID()

    private let source = CGEventSource(stateID: .hidSystemState)
    private var buttonsDown = Set<MouseButton>()
    private var scrollResidual = CGPoint.zero

    func handle(_ event: InputEvent) {
        switch event {
        case .pointerAbsolute(let x, let y):
            let b = CGDisplayBounds(displayID)
            let nx = min(max(x, 0), 1), ny = min(max(y, 0), 1)
            let p = CGPoint(x: b.minX + nx * b.width, y: b.minY + ny * b.height)
            move(to: clamp(p, fallback: b), delta: nil)
        case .pointerRelative(let dx, let dy):
            let cur = currentLocation()
            let target = CGPoint(x: cur.x + dx, y: cur.y + dy)
            move(to: clamp(target, fallback: displayContaining(cur) ?? CGDisplayBounds(displayID)), delta: CGPoint(x: dx, y: dy))
        case .button(let b, let down, let clickCount, let mods):
            button(b, down: down, clickCount: clickCount, modifiers: mods)
        case .scroll(let dx, let dy, let phase):
            scroll(dx: dx, dy: dy, phase: phase)
        case .key(let code, let down, let mods):
            key(code, down: down, modifiers: mods)
        case .keyTap(let code, let mods):
            key(code, down: true, modifiers: mods)
            key(code, down: false, modifiers: mods)
        case .text(let s):
            text(s)
        }
    }

    /// Releases any buttons this client left pressed (e.g. on disconnect mid-drag).
    func releaseAll() {
        for b in buttonsDown { button(b, down: false, clickCount: 1, modifiers: []) }
        buttonsDown.removeAll()
    }

    // MARK: Pointer

    private func currentLocation() -> CGPoint {
        CGEvent(source: nil)?.location ?? .zero
    }

    private func displayContaining(_ p: CGPoint) -> CGRect? {
        Displays.activeIDs().map { CGDisplayBounds($0) }.first { $0.contains(p) }
    }

    /// Keeps the point on some display; if it falls in a gap/outside, clamp into `fallback`.
    private func clamp(_ p: CGPoint, fallback: CGRect) -> CGPoint {
        if displayContaining(p) != nil { return p }
        return CGPoint(x: min(max(p.x, fallback.minX), fallback.maxX - 1),
                       y: min(max(p.y, fallback.minY), fallback.maxY - 1))
    }

    private func move(to p: CGPoint, delta: CGPoint?) {
        let type: CGEventType
        let cgButton: CGMouseButton
        if buttonsDown.contains(.left) {
            type = .leftMouseDragged; cgButton = .left
        } else if buttonsDown.contains(.right) {
            type = .rightMouseDragged; cgButton = .right
        } else if buttonsDown.contains(.middle) {
            type = .otherMouseDragged; cgButton = .center
        } else {
            type = .mouseMoved; cgButton = .left
        }
        guard let ev = CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: p, mouseButton: cgButton) else { return }
        if let d = delta {
            ev.setIntegerValueField(.mouseEventDeltaX, value: Int64(d.x.rounded()))
            ev.setIntegerValueField(.mouseEventDeltaY, value: Int64(d.y.rounded()))
        }
        ev.post(tap: .cghidEventTap)
    }

    private func button(_ b: MouseButton, down: Bool, clickCount: Int, modifiers: Modifiers) {
        let type: CGEventType
        let cgButton: CGMouseButton
        switch b {
        case .left: type = down ? .leftMouseDown : .leftMouseUp; cgButton = .left
        case .right: type = down ? .rightMouseDown : .rightMouseUp; cgButton = .right
        case .middle: type = down ? .otherMouseDown : .otherMouseUp; cgButton = .center
        }
        guard let ev = CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: currentLocation(), mouseButton: cgButton) else { return }
        ev.setIntegerValueField(.mouseEventClickState, value: Int64(max(1, clickCount)))
        ev.flags = Self.flags(modifiers)
        if down { buttonsDown.insert(b) } else { buttonsDown.remove(b) }
        ev.post(tap: .cghidEventTap)
    }

    private func scroll(dx: Double, dy: Double, phase: ScrollPhase) {
        // Carry fractional pixels over so slow scrolls still move.
        let tx = dx + scrollResidual.x, ty = dy + scrollResidual.y
        let ix = tx.rounded(.towardZero), iy = ty.rounded(.towardZero)
        scrollResidual = CGPoint(x: tx - ix, y: ty - iy)
        if phase == .ended || phase == .none { scrollResidual = .zero }
        guard let ev = CGEvent(scrollWheelEvent2Source: source, units: .pixel, wheelCount: 2,
                               wheel1: Int32(clamping: Int(iy)), wheel2: Int32(clamping: Int(ix)), wheel3: 0) else { return }
        switch phase {
        case .began: ev.setIntegerValueField(.scrollWheelEventScrollPhase, value: 1)   // kCGScrollPhaseBegan
        case .changed: ev.setIntegerValueField(.scrollWheelEventScrollPhase, value: 2) // kCGScrollPhaseChanged
        case .ended: ev.setIntegerValueField(.scrollWheelEventScrollPhase, value: 4)   // kCGScrollPhaseEnded
        case .momentum: ev.setIntegerValueField(.scrollWheelEventMomentumPhase, value: 2) // kCGMomentumScrollPhaseContinue
        case .none: break
        }
        ev.post(tap: .cghidEventTap)
    }

    // MARK: Keyboard

    private func key(_ code: UInt16, down: Bool, modifiers: Modifiers) {
        guard let ev = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: down) else { return }
        ev.flags = Self.flags(modifiers).union(Self.implicitFlags(for: code))
        ev.post(tap: .cghidEventTap)
    }

    private func text(_ s: String) {
        var chunk: [UniChar] = []
        func flush() {
            guard !chunk.isEmpty else { return }
            postUnicode(chunk)
            chunk.removeAll()
        }
        for ch in s {
            switch ch {
            case "\n", "\r", "\r\n":
                flush()
                key(MacKey.returnKey, down: true, modifiers: [])
                key(MacKey.returnKey, down: false, modifiers: [])
            case "\t":
                flush()
                key(MacKey.tab, down: true, modifiers: [])
                key(MacKey.tab, down: false, modifiers: [])
            default:
                let units = Array(String(ch).utf16)
                if chunk.count + units.count > 20 { flush() }
                chunk.append(contentsOf: units)
            }
        }
        flush()
    }

    private func postUnicode(_ units: [UniChar]) {
        for down in [true, false] {
            guard let ev = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: down) else { continue }
            ev.flags = []
            units.withUnsafeBufferPointer { ev.keyboardSetUnicodeString(stringLength: units.count, unicodeString: $0.baseAddress) }
            ev.post(tap: .cghidEventTap)
        }
    }

    static func flags(_ m: Modifiers) -> CGEventFlags {
        var f: CGEventFlags = []
        if m.contains(.shift) { f.insert(.maskShift) }
        if m.contains(.control) { f.insert(.maskControl) }
        if m.contains(.option) { f.insert(.maskAlternate) }
        if m.contains(.command) { f.insert(.maskCommand) }
        if m.contains(.function) { f.insert(.maskSecondaryFn) }
        if m.contains(.capsLock) { f.insert(.maskAlphaShift) }
        return f
    }

    /// Flags a real keyboard sets for navigation/function keys (needed e.g. for ⌃← Spaces).
    private static func implicitFlags(for code: UInt16) -> CGEventFlags {
        switch code {
        case MacKey.leftArrow, MacKey.rightArrow, MacKey.upArrow, MacKey.downArrow:
            return [.maskNumericPad, .maskSecondaryFn]
        case MacKey.home, MacKey.end, MacKey.pageUp, MacKey.pageDown, MacKey.forwardDelete:
            return [.maskSecondaryFn]
        default:
            return MacKey.functionKeys.contains(code) ? [.maskSecondaryFn] : []
        }
    }
}
