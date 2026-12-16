import UIKit
import RDKit

/// What the gesture layer needs from the viewer.
protocol GestureTarget: AnyObject {
    var inputMode: InputMode { get }
    var zoomScale: CGFloat { get }
    /// Mac points per phone point for relative moves at speed 1 (before acceleration).
    var trackpadBase: Double { get }
    var stickyModifiers: Modifiers { get }
    func consumeStickyModifiers()
    func send(_ event: InputEvent)
    /// Normalized (0–1, clamped) position in the streamed display for a point in the gesture view.
    func normalizedPoint(for point: CGPoint) -> CGPoint
    /// Local cursor estimate updates.
    func cursorMovedRelative(dx: Double, dy: Double)
    func cursorMovedAbsolute(_ normalized: CGPoint)
    /// Local view zoom: scale by `factor`, keeping the content under `from` under `to`.
    func zoom(by factor: CGFloat, from: CGPoint, to: CGPoint)
    func resetZoom()
}

/// Gesture recognizers implementing the spec's gesture table (trackpad + touch modes).
final class GestureController: NSObject, UIGestureRecognizerDelegate {
    weak var target: GestureTarget?
    private weak var view: UIView?

    private let tap1 = UITapGestureRecognizer()
    private let longPress = UILongPressGestureRecognizer()
    private let pan1 = UIPanGestureRecognizer()
    private let tap2 = UITapGestureRecognizer()
    private let doubleTap2 = UITapGestureRecognizer()
    private let pan2 = UIPanGestureRecognizer()
    private let pinch = UIPinchGestureRecognizer()
    private let tap3 = UITapGestureRecognizer()
    private var swipes3: [UISwipeGestureRecognizer] = []

    private let haptic = UIImpactFeedbackGenerator(style: .medium)

    // Multi-click detection (immediate first click, then clickCount 2/3 on quick repeats).
    private var lastClickTime: CFTimeInterval = 0
    private var lastClickPoint: CGPoint = .zero
    private var clickCount = 0
    private let multiClickInterval: CFTimeInterval = 0.35
    private let multiClickDistance: CGFloat = 40

    // 1-finger state.
    private var lastPan1Translation: CGPoint = .zero
    private var lastLongPressPoint: CGPoint = .zero
    private var touchDragging = false

    // 2-finger state: scroll vs zoom is decided by whichever moves first.
    private enum TwoFingerMode { case idle, undecided, scroll, zoom, ignored }
    private var twoMode: TwoFingerMode = .idle
    private var pan2Active = false
    private var pinchActive = false
    private var lastPan2Translation: CGPoint = .zero
    private var pinchCumulative: CGFloat = 1
    private var lastPinchPoint: CGPoint = .zero

    // Scroll momentum.
    private var momentumLink: CADisplayLink?
    private var momentumVelocity: CGPoint = .zero
    private var momentumLastTime: CFTimeInterval = 0

    private let scrollGain: CGFloat = 1.5

    func install(on view: UIView) {
        self.view = view
        view.isMultipleTouchEnabled = true

        tap1.numberOfTouchesRequired = 1
        tap1.addTarget(self, action: #selector(handleTap1(_:)))

        longPress.minimumPressDuration = 0.35
        longPress.allowableMovement = 12
        longPress.addTarget(self, action: #selector(handleLongPress(_:)))

        pan1.minimumNumberOfTouches = 1
        pan1.maximumNumberOfTouches = 1
        pan1.addTarget(self, action: #selector(handlePan1(_:)))

        tap2.numberOfTouchesRequired = 2
        tap2.addTarget(self, action: #selector(handleTap2(_:)))

        doubleTap2.numberOfTouchesRequired = 2
        doubleTap2.numberOfTapsRequired = 2
        doubleTap2.addTarget(self, action: #selector(handleDoubleTap2(_:)))

        pan2.minimumNumberOfTouches = 2
        pan2.maximumNumberOfTouches = 2
        pan2.addTarget(self, action: #selector(handlePan2(_:)))

        pinch.addTarget(self, action: #selector(handlePinch(_:)))

        tap3.numberOfTouchesRequired = 3
        tap3.addTarget(self, action: #selector(handleTap3(_:)))

        for dir in [UISwipeGestureRecognizer.Direction.up, .down, .left, .right] {
            let s = UISwipeGestureRecognizer(target: self, action: #selector(handleSwipe3(_:)))
            s.numberOfTouchesRequired = 3
            s.direction = dir
            swipes3.append(s)
        }

        // Dependencies: a tap is only a tap if it wasn't the start of a long-press (no delay:
        // the long press fails as soon as the finger lifts). Right click waits for the
        // two-finger double tap (zoom reset) to fail.
        tap1.require(toFail: longPress)
        tap2.require(toFail: doubleTap2)
        for s in swipes3 { tap3.require(toFail: s) }

        for g in [tap1, longPress, pan1, tap2, doubleTap2, pan2, pinch, tap3] + swipes3 {
            g.delegate = self
            view.addGestureRecognizer(g)
        }
    }

    // MARK: UIGestureRecognizerDelegate

    func gestureRecognizer(_ g: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
        let pair: Set<ObjectIdentifier> = [ObjectIdentifier(g), ObjectIdentifier(other)]
        if pair == [ObjectIdentifier(pinch), ObjectIdentifier(pan2)] { return true }
        // A third finger may land after the two-finger scroll/pinch began; let the swipe still win.
        let isSwipe = swipes3.contains { $0 === g || $0 === other }
        let isTwoFinger = g === pan2 || other === pan2 || g === pinch || other === pinch
        return isSwipe && isTwoFinger
    }

    /// Any new touch stops scroll momentum.
    func touchesBegan() { stopMomentum() }

    /// Keyboard touches happen outside the gesture surface. Don't keep sending
    /// wheel events to the Mac over the top of the user's first keystrokes.
    func keyboardActivity() { stopMomentum() }

    // MARK: Helpers

    private func sendClick(_ button: MouseButton, count: Int) {
        guard let t = target else { return }
        let mods = t.stickyModifiers
        t.send(.button(button, down: true, clickCount: count, modifiers: mods))
        t.send(.button(button, down: false, clickCount: count, modifiers: mods))
        t.consumeStickyModifiers()
    }

    private func nextClickCount(at point: CGPoint) -> Int {
        let now = CACurrentMediaTime()
        let dist = hypot(point.x - lastClickPoint.x, point.y - lastClickPoint.y)
        if now - lastClickTime < multiClickInterval, dist < multiClickDistance {
            clickCount = min(clickCount + 1, 3)
        } else {
            clickCount = 1
        }
        lastClickTime = now
        lastClickPoint = point
        return clickCount
    }

    private func sendAbsolute(_ point: CGPoint) {
        guard let t = target else { return }
        let n = t.normalizedPoint(for: point)
        t.send(.pointerAbsolute(x: Double(n.x), y: Double(n.y)))
        t.cursorMovedAbsolute(n)
    }

    private func sendRelative(_ d: CGPoint, velocity: CGFloat) {
        guard let t = target, d != .zero else { return }
        let accel = 1 + min(Double(velocity) / 1000, 1.5)
        let factor = t.trackpadBase * AppSettings.trackpadSpeed * accel / Double(max(1, t.zoomScale))
        let dx = Double(d.x) * factor, dy = Double(d.y) * factor
        t.send(.pointerRelative(dx: dx, dy: dy))
        t.cursorMovedRelative(dx: dx, dy: dy)
    }

    // MARK: One finger

    @objc private func handleTap1(_ g: UITapGestureRecognizer) {
        guard g.state == .ended, let t = target, let view else { return }
        let p = g.location(in: view)
        let count = nextClickCount(at: p)
        if t.inputMode == .touch { sendAbsolute(p) }
        sendClick(.left, count: count)
    }

    @objc private func handlePan1(_ g: UIPanGestureRecognizer) {
        guard let t = target, let view else { return }
        switch t.inputMode {
        case .trackpad:
            switch g.state {
            case .began:
                stopMomentum()
                lastPan1Translation = .zero
                fallthrough
            case .changed:
                let tr = g.translation(in: view)
                let d = CGPoint(x: tr.x - lastPan1Translation.x, y: tr.y - lastPan1Translation.y)
                lastPan1Translation = tr
                let v = g.velocity(in: view)
                sendRelative(d, velocity: hypot(v.x, v.y))
            default:
                break
            }
        case .touch:
            let loc = g.location(in: view)
            switch g.state {
            case .began:
                stopMomentum()
                let tr = g.translation(in: view)
                sendAbsolute(CGPoint(x: loc.x - tr.x, y: loc.y - tr.y))
                t.send(.button(.left, down: true, clickCount: 1, modifiers: t.stickyModifiers))
                touchDragging = true
                sendAbsolute(loc)
            case .changed:
                sendAbsolute(loc)
            case .ended, .cancelled, .failed:
                guard touchDragging else { return }
                touchDragging = false
                sendAbsolute(loc)
                t.send(.button(.left, down: false, clickCount: 1, modifiers: t.stickyModifiers))
                t.consumeStickyModifiers()
            default:
                break
            }
        }
    }

    @objc private func handleLongPress(_ g: UILongPressGestureRecognizer) {
        guard let t = target, let view else { return }
        let loc = g.location(in: view)
        switch t.inputMode {
        case .trackpad:
            // Long-press then drag = held left button (drag / select).
            switch g.state {
            case .began:
                haptic.impactOccurred()
                lastLongPressPoint = loc
                t.send(.button(.left, down: true, clickCount: 1, modifiers: t.stickyModifiers))
            case .changed:
                let d = CGPoint(x: loc.x - lastLongPressPoint.x, y: loc.y - lastLongPressPoint.y)
                lastLongPressPoint = loc
                sendRelative(d, velocity: 0)
            case .ended, .cancelled, .failed:
                t.send(.button(.left, down: false, clickCount: 1, modifiers: t.stickyModifiers))
                t.consumeStickyModifiers()
            default:
                break
            }
        case .touch:
            // Long-press = right click at the point.
            if g.state == .began {
                haptic.impactOccurred()
                sendAbsolute(loc)
                sendClick(.right, count: 1)
            }
        }
    }

    // MARK: Two fingers

    @objc private func handleTap2(_ g: UITapGestureRecognizer) {
        guard g.state == .ended else { return }
        sendClick(.right, count: 1)
    }

    @objc private func handleDoubleTap2(_ g: UITapGestureRecognizer) {
        guard g.state == .ended else { return }
        target?.resetZoom()
    }

    @objc private func handlePan2(_ g: UIPanGestureRecognizer) {
        guard let t = target, let view else { return }
        let sign: CGFloat = AppSettings.naturalScrolling ? 1 : -1
        switch g.state {
        case .began:
            stopMomentum()
            pan2Active = true
            if twoMode == .idle { twoMode = .undecided }
            lastPan2Translation = .zero
            fallthrough
        case .changed:
            let tr = g.translation(in: view)
            let d = CGPoint(x: tr.x - lastPan2Translation.x, y: tr.y - lastPan2Translation.y)
            lastPan2Translation = tr
            if twoMode == .undecided, hypot(tr.x, tr.y) > 8 {
                twoMode = .scroll
                // Include the motion we held while distinguishing a pan from a pinch.
                t.send(.scroll(dx: Double(tr.x * sign * scrollGain), dy: Double(tr.y * sign * scrollGain), phase: .began))
            } else if twoMode == .scroll {
                t.send(.scroll(dx: Double(d.x * sign * scrollGain), dy: Double(d.y * sign * scrollGain), phase: .changed))
            }
        case .ended, .cancelled, .failed:
            pan2Active = false
            if twoMode == .scroll {
                t.send(.scroll(dx: 0, dy: 0, phase: .ended))
                if g.state == .ended {
                    let v = g.velocity(in: view)
                    startMomentum(CGPoint(x: v.x * sign * scrollGain, y: v.y * sign * scrollGain))
                }
            }
            if !pinchActive { twoMode = .idle }
        default:
            break
        }
    }

    @objc private func handlePinch(_ g: UIPinchGestureRecognizer) {
        guard let t = target, let view else { return }
        switch g.state {
        case .began:
            stopMomentum()
            pinchActive = true
            if twoMode == .idle { twoMode = .undecided }
            pinchCumulative = 1
            g.scale = 1
            lastPinchPoint = g.location(in: view)
        case .changed:
            let s = g.scale
            g.scale = 1
            pinchCumulative *= s
            // Ignore centroid jumps while a finger lifts.
            guard g.numberOfTouches == 2 else { return }
            let loc = g.location(in: view)
            if twoMode == .undecided, abs(log(pinchCumulative)) > 0.08 {
                twoMode = .zoom
            }
            if twoMode == .zoom {
                t.zoom(by: s, from: lastPinchPoint, to: loc)
            }
            lastPinchPoint = loc
        case .ended, .cancelled, .failed:
            pinchActive = false
            if !pan2Active { twoMode = .idle }
        default:
            break
        }
    }

    // MARK: Three fingers

    @objc private func handleTap3(_ g: UITapGestureRecognizer) {
        guard g.state == .ended else { return }
        sendClick(.middle, count: 1)
    }

    @objc private func handleSwipe3(_ g: UISwipeGestureRecognizer) {
        guard g.state == .ended, let t = target else { return }
        if twoMode == .scroll { t.send(.scroll(dx: 0, dy: 0, phase: .ended)) }
        if pan2Active || pinchActive { twoMode = .ignored }
        let code: UInt16
        switch g.direction {
        case .up: code = MacKey.upArrow
        case .down: code = MacKey.downArrow
        case .left: code = MacKey.leftArrow
        default: code = MacKey.rightArrow
        }
        t.send(.keyTap(code: code, modifiers: .control))
    }

    // MARK: Momentum

    private func startMomentum(_ velocity: CGPoint) {
        stopMomentum()
        guard hypot(velocity.x, velocity.y) > 250 else { return }
        momentumVelocity = velocity
        momentumLastTime = CACurrentMediaTime()
        let link = CADisplayLink(target: self, selector: #selector(stepMomentum(_:)))
        link.add(to: .main, forMode: .common)
        momentumLink = link
    }

    private func stopMomentum() {
        momentumLink?.invalidate()
        momentumLink = nil
    }

    @objc private func stepMomentum(_ link: CADisplayLink) {
        let now = CACurrentMediaTime()
        let dt = min(0.05, now - momentumLastTime)
        momentumLastTime = now
        let decay = CGFloat(pow(0.95, dt * 60))
        momentumVelocity.x *= decay
        momentumVelocity.y *= decay
        guard hypot(momentumVelocity.x, momentumVelocity.y) > 30 else {
            stopMomentum()
            return
        }
        let d = CGPoint(x: momentumVelocity.x * dt, y: momentumVelocity.y * dt)
        target?.send(.scroll(dx: Double(d.x), dy: Double(d.y), phase: .momentum))
    }
}
