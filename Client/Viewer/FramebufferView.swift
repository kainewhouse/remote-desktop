import UIKit
import AVFoundation
import RDKit

/// Shows a VNC framebuffer as a grid of tile layers: updates mark it dirty (any thread); a display
/// link on main re-uploads only the changed tiles, at most once per screen refresh. Also draws the remote
/// cursor (the server sends its shape; we position it ourselves so it moves instantly).
final class FramebufferView: UIView {
    /// The framebuffer to draw from (swapped on reconnect).
    var framebuffer: Framebuffer? {
        didSet {
            snapshotEpoch &+= 1
            clearTiles()
            markDirty()
        }
    }

    /// Current view zoom, so the cursor can stay readable when the Mac screen is shrunk a lot.
    var zoomScale: CGFloat = 1 {
        didSet { if zoomScale != oldValue { layoutCursor() } }
    }

    private let cursorLayer = CALayer()
    /// Framebuffer-pixel-sized container, scaled to aspect-fit; holds one sublayer per tile.
    private let tilesLayer = CALayer()
    private var tileLayers: [Int: CALayer] = [:]
    private var tileGeneration = -1
    private var tileFBSize = CGSize.zero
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
    private let snapshotQueue = DispatchQueue(label: "rd.framebuffer.snapshot", qos: .userInteractive)
    private var snapshotInFlight = false // main thread
    private var snapshotEpoch = 0 // main thread

    /// Smallest on-screen cursor height (points, at the current zoom).
    private let minCursorPoints: CGFloat = 22

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .black
        isUserInteractionEnabled = false
        tilesLayer.anchorPoint = CGPoint(x: 0, y: 0)
        tilesLayer.actions = ["position": NSNull(), "bounds": NSNull(), "transform": NSNull(), "sublayers": NSNull()]
        layer.addSublayer(tilesLayer)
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
        snapshotEpoch &+= 1
        framebuffer?.markAllDirty()
        markDirty()
        clearTiles()
    }

    private func clearTiles() {
        tilesLayer.sublayers?.forEach { $0.removeFromSuperlayer() }
        tileLayers.removeAll()
        tileGeneration = -1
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
        guard !snapshotInFlight, let fb = framebuffer else { return }
        dirtyLock.lock()
        let needs = dirty
        dirty = false
        dirtyLock.unlock()
        guard needs else { return }
        snapshotInFlight = true
        let epoch = snapshotEpoch
        snapshotQueue.async { [weak self, fb] in
            let update = fb.takeDirtyTiles()
            DispatchQueue.main.async { [weak self, fb] in
                guard let self else { return }
                self.snapshotInFlight = false
                if self.snapshotEpoch == epoch, self.framebuffer === fb,
                   let update, fb.isCurrentGeneration(update.generation) {
                    self.apply(update)
                } else if update != nil, self.framebuffer === fb {
                    fb.markAllDirty()
                    self.markDirty()
                }
                // Coalesce bursts to the next display tick so gesture handling
                // can run even if remote updates keep arriving.
            }
        }
    }

    private func apply(_ update: Framebuffer.DirtyTiles) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if update.generation != tileGeneration {
            clearTiles()
            tileGeneration = update.generation
            tileFBSize = CGSize(width: update.width, height: update.height)
            tilesLayer.bounds = CGRect(origin: .zero, size: tileFBSize)
            layoutTiles()
        }
        for t in update.tiles {
            let key = t.row << 16 | t.column
            let tl: CALayer
            if let existing = tileLayers[key] {
                tl = existing
            } else {
                tl = CALayer()
                tl.actions = ["contents": NSNull(), "position": NSNull(), "bounds": NSNull()]
                tl.magnificationFilter = .linear
                tl.minificationFilter = .linear
                tl.isOpaque = true
                tl.frame = t.rect
                tilesLayer.addSublayer(tl)
                tileLayers[key] = tl
            }
            tl.contents = t.image
        }
        CATransaction.commit()
    }

    /// Aspect-fit the framebuffer-sized tile container into our bounds.
    private func layoutTiles() {
        guard tileFBSize.width > 0, tileFBSize.height > 0 else { return }
        let cr = AVMakeRect(aspectRatio: tileFBSize, insideRect: bounds)
        let scale = cr.width / tileFBSize.width
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        tilesLayer.transform = CATransform3DIdentity
        tilesLayer.position = cr.origin
        tilesLayer.transform = CATransform3DMakeScale(scale, scale, 1)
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
        layoutTiles()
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
