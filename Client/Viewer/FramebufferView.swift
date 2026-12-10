import UIKit
import AVFoundation
import RDKit

/// Shows a VNC framebuffer: updates mark it dirty (any thread); a display link on main
/// copies it into `layer.contents` at most once per screen refresh. Also draws the remote
/// cursor (the server sends its shape; we position it ourselves so it moves instantly).
final class FramebufferView: UIView {
    /// The framebuffer to draw from (swapped on reconnect).
    var framebuffer: Framebuffer? {
        didSet { markDirty() }
    }

    /// Current view zoom, so the cursor can stay readable when the Mac screen is shrunk a lot.
    var zoomScale: CGFloat = 1 {
        didSet { if zoomScale != oldValue { layoutCursor() } }
    }

    private let cursorLayer = CALayer()
    private var cursorImage: CGImage?
    private var hotspot = CGPoint.zero
    private var cursorHidden = false
    /// Cursor position in framebuffer pixels.
    private var cursorPosition: CGPoint?
    /// Framebuffer pixel size used for geometry (from ServerInfo / resize).
    private var pixelSize = CGSize.zero

    private let dirtyLock = NSLock()
    private var dirty = false
    private var displayLink: CADisplayLink?

    /// Smallest on-screen cursor height (points, at the current zoom).
    private let minCursorPoints: CGFloat = 22

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .black
        isUserInteractionEnabled = false
        layer.contentsGravity = .resizeAspect
        layer.magnificationFilter = .linear
        layer.minificationFilter = .linear
        cursorLayer.contentsGravity = .resize
        cursorLayer.magnificationFilter = .linear
        cursorLayer.actions = ["position": NSNull(), "bounds": NSNull(), "contents": NSNull(), "hidden": NSNull()]
        layer.addSublayer(cursorLayer)
        cursorImage = Self.fallbackCursor
        hotspot = CGPoint(x: 2, y: 2)
        cursorLayer.contents = cursorImage
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    deinit { displayLink?.invalidate() }

    // MARK: Frames

    /// Called from any thread when a framebuffer update was applied.
    func markDirty() {
        dirtyLock.lock()
        dirty = true
        dirtyLock.unlock()
    }

    /// Clears the picture (e.g. after reconnect, before the first update).
    func reset() {
        layer.contents = nil
    }

    func setPixelSize(_ size: CGSize) {
        guard size != pixelSize else { return }
        pixelSize = size
        layoutCursor()
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil {
            guard displayLink == nil else { return }
            let link = CADisplayLink(target: DisplayLinkProxy(self), selector: #selector(DisplayLinkProxy.tick(_:)))
            link.add(to: .main, forMode: .common)
            displayLink = link
        } else {
            displayLink?.invalidate()
            displayLink = nil
        }
    }

    fileprivate func step() {
        dirtyLock.lock()
        let needs = dirty
        dirty = false
        dirtyLock.unlock()
        guard needs, let fb = framebuffer, let image = fb.makeImage() else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.contents = image
        CATransaction.commit()
    }

    // MARK: Cursor

    func setCursor(_ cursor: RemoteCursor) {
        if let img = cursor.image {
            cursorImage = img
            hotspot = CGPoint(x: cursor.hotspotX, y: cursor.hotspotY)
            cursorHidden = false
        } else {
            cursorHidden = true
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        cursorLayer.contents = cursorImage
        CATransaction.commit()
        layoutCursor()
    }

    /// Pointer position in framebuffer pixels.
    func setCursorPosition(_ p: CGPoint?) {
        cursorPosition = p
        layoutCursor()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        layoutCursor()
    }

    private func layoutCursor() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        guard let pos = cursorPosition, let img = cursorImage, !cursorHidden,
              pixelSize.width > 0, pixelSize.height > 0 else {
            cursorLayer.isHidden = true
            return
        }
        let cr = AVMakeRect(aspectRatio: pixelSize, insideRect: bounds)
        let scale = cr.width / pixelSize.width
        let h = CGFloat(img.height), w = CGFloat(img.width)
        // Scale the cursor like the content, but never below a readable size on screen.
        let cursorScale = max(scale, minCursorPoints / (max(1, h) * max(1, zoomScale)))
        cursorLayer.isHidden = false
        cursorLayer.frame = CGRect(x: cr.minX + pos.x * scale - hotspot.x * cursorScale,
                                   y: cr.minY + pos.y * scale - hotspot.y * cursorScale,
                                   width: w * cursorScale, height: h * cursorScale)
    }

    /// Plain arrow until the Mac sends its cursor shape.
    private static let fallbackCursor: CGImage? = {
        let size = CGSize(width: 24, height: 36)
        let fmt = UIGraphicsImageRendererFormat()
        fmt.scale = 1
        let img = UIGraphicsImageRenderer(size: size, format: fmt).image { ctx in
            let p = UIBezierPath()
            p.move(to: CGPoint(x: 2, y: 2))
            p.addLine(to: CGPoint(x: 2, y: 28))
            p.addLine(to: CGPoint(x: 8.5, y: 22))
            p.addLine(to: CGPoint(x: 13, y: 32))
            p.addLine(to: CGPoint(x: 17, y: 30))
            p.addLine(to: CGPoint(x: 12.5, y: 20.5))
            p.addLine(to: CGPoint(x: 21, y: 20.5))
            p.close()
            UIColor.black.setFill()
            p.fill()
            UIColor.white.setStroke()
            p.lineWidth = 2
            p.stroke()
        }
        return img.cgImage
    }()
}

/// Breaks the CADisplayLink → target retain cycle.
private final class DisplayLinkProxy: NSObject {
    weak var view: FramebufferView?
    init(_ view: FramebufferView) { self.view = view }
    @objc func tick(_ link: CADisplayLink) {
        guard let view else { return link.invalidate() }
        view.step()
    }
}
