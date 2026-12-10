import Foundation
import CoreGraphics

/// 32-bit pixel buffer, little-endian 0x00RRGGBB (BGRX in memory). Thread-safe via `lock`.
public final class Framebuffer: @unchecked Sendable {
    public private(set) var width = 0
    public private(set) var height = 0
    private(set) var pixels: UnsafeMutablePointer<UInt32>?
    let lock = NSLock()

    public init() {}
    deinit { pixels?.deallocate() }

    func resize(width w: Int, height h: Int) {
        lock.lock(); defer { lock.unlock() }
        pixels?.deallocate()
        width = w; height = h
        let p = UnsafeMutablePointer<UInt32>.allocate(capacity: max(1, w * h))
        p.initialize(repeating: 0, count: max(1, w * h))
        pixels = p
    }

    /// Caller holds the lock. Clips to bounds.
    func fillLocked(x: Int, y: Int, w: Int, h: Int, color: UInt32) {
        guard let p = pixels else { return }
        let x0 = max(0, x), y0 = max(0, y), x1 = min(width, x + w), y1 = min(height, y + h)
        guard x1 > x0, y1 > y0 else { return }
        for row in y0..<y1 {
            (p + row * width + x0).update(repeating: color, count: x1 - x0)
        }
    }

    /// Caller holds the lock. `src` is w*h pixels, row-major.
    func putLocked(x: Int, y: Int, w: Int, h: Int, src: UnsafePointer<UInt32>) {
        guard let p = pixels else { return }
        let x0 = max(0, x), y0 = max(0, y), x1 = min(width, x + w), y1 = min(height, y + h)
        guard x1 > x0, y1 > y0 else { return }
        for row in y0..<y1 {
            (p + row * width + x0).update(from: src + (row - y) * w + (x0 - x), count: x1 - x0)
        }
    }

    func copyRect(srcX: Int, srcY: Int, x: Int, y: Int, w: Int, h: Int) {
        lock.lock(); defer { lock.unlock() }
        guard let p = pixels, w > 0, h > 0,
              srcX >= 0, srcY >= 0, srcX + w <= width, srcY + h <= height,
              x >= 0, y >= 0, x + w <= width, y + h <= height else { return }
        let tmp = UnsafeMutablePointer<UInt32>.allocate(capacity: w * h)
        defer { tmp.deallocate() }
        for row in 0..<h { (tmp + row * w).update(from: p + (srcY + row) * width + srcX, count: w) }
        for row in 0..<h { (p + (y + row) * width + x).update(from: tmp + row * w, count: w) }
    }

    func withLock<T>(_ body: () throws -> T) rethrows -> T {
        lock.lock(); defer { lock.unlock() }
        return try body()
    }

    /// Snapshot as a CGImage (copies the pixels).
    public func makeImage() -> CGImage? {
        lock.lock()
        guard let p = pixels, width > 0, height > 0 else { lock.unlock(); return nil }
        let data = Data(bytes: p, count: width * height * 4)
        let w = width, h = height
        lock.unlock()
        guard let provider = CGDataProvider(data: data as CFData) else { return nil }
        return CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: w * 4,
                       space: CGColorSpaceCreateDeviceRGB(),
                       bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue),
                       provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
    }
}

public struct RemoteCursor: @unchecked Sendable {
    public var image: CGImage?
    public var hotspotX: Int
    public var hotspotY: Int
    public var width: Int
    public var height: Int
}
