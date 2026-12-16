import Foundation
import CoreGraphics
import os

/// 32-bit pixel buffer, little-endian 0x00RRGGBB (BGRX in memory). Thread-safe via `lock`.
/// Tracks which `tileSize`×`tileSize` tiles changed so a viewer only re-uploads those.
public final class Framebuffer: @unchecked Sendable {
    public static let tileSize = 256

    public private(set) var width = 0
    public private(set) var height = 0
    /// Bumped on every resize (viewers rebuild their tiles).
    // The main thread must never wait for a large pixel copy to check a snapshot.
    private let revision = OSAllocatedUnfairLock(initialState: 0)
    public var generation: Int { revision.withLock { $0 } }
    private(set) var pixels: UnsafeMutablePointer<UInt32>?
    let lock = NSLock()

    public private(set) var tilesX = 0
    public private(set) var tilesY = 0
    private var dirty: [Bool] = []
    private var anyDirty = false

    public init() {}
    deinit { pixels?.deallocate() }

    func resize(width w: Int, height h: Int) {
        lock.lock(); defer { lock.unlock() }
        pixels?.deallocate()
        width = w; height = h
        let p = UnsafeMutablePointer<UInt32>.allocate(capacity: max(1, w * h))
        p.initialize(repeating: 0, count: max(1, w * h))
        pixels = p
        revision.withLock { $0 += 1 }
        tilesX = (w + Self.tileSize - 1) / Self.tileSize
        tilesY = (h + Self.tileSize - 1) / Self.tileSize
        dirty = [Bool](repeating: true, count: tilesX * tilesY)
        anyDirty = true
    }

    /// Caller holds the lock. Rect already clipped.
    @inline(__always)
    private func markDirtyLocked(_ x0: Int, _ y0: Int, _ x1: Int, _ y1: Int) {
        let ts = Self.tileSize
        for ty in (y0 / ts)...((y1 - 1) / ts) {
            for tx in (x0 / ts)...((x1 - 1) / ts) { dirty[ty * tilesX + tx] = true }
        }
        anyDirty = true
    }

    /// Caller holds the lock. Clips to bounds.
    func fillLocked(x: Int, y: Int, w: Int, h: Int, color: UInt32) {
        guard let p = pixels else { return }
        let x0 = max(0, x), y0 = max(0, y), x1 = min(width, x + w), y1 = min(height, y + h)
        guard x1 > x0, y1 > y0 else { return }
        for row in y0..<y1 {
            (p + row * width + x0).update(repeating: color, count: x1 - x0)
        }
        markDirtyLocked(x0, y0, x1, y1)
    }

    /// Caller holds the lock. `src` is w*h pixels, row-major.
    func putLocked(x: Int, y: Int, w: Int, h: Int, src: UnsafePointer<UInt32>) {
        guard let p = pixels else { return }
        let x0 = max(0, x), y0 = max(0, y), x1 = min(width, x + w), y1 = min(height, y + h)
        guard x1 > x0, y1 > y0 else { return }
        for row in y0..<y1 {
            (p + row * width + x0).update(from: src + (row - y) * w + (x0 - x), count: x1 - x0)
        }
        markDirtyLocked(x0, y0, x1, y1)
    }

    func copyRect(srcX: Int, srcY: Int, x: Int, y: Int, w: Int, h: Int) {
        lock.lock(); defer { lock.unlock() }
        guard let p = pixels, w > 0, h > 0,
              srcX >= 0, srcY >= 0, srcX + w <= width, srcY + h <= height,
              x >= 0, y >= 0, x + w <= width, y + h <= height else { return }
        // memmove handles overlap.
        if y <= srcY {
            for row in 0..<h { memmove(p + (y + row) * width + x, p + (srcY + row) * width + srcX, w * 4) }
        } else {
            for row in (0..<h).reversed() { memmove(p + (y + row) * width + x, p + (srcY + row) * width + srcX, w * 4) }
        }
        markDirtyLocked(x, y, x + w, y + h)
    }

    func withLock<T>(_ body: () throws -> T) rethrows -> T {
        lock.lock(); defer { lock.unlock() }
        return try body()
    }

    public struct Tile {
        public let column: Int
        public let row: Int
        /// Tile rect in framebuffer pixels.
        public let rect: CGRect
        public let image: CGImage
    }

    public struct DirtyTiles {
        public let generation: Int
        public let width: Int
        public let height: Int
        public let tiles: [Tile]
    }

    /// Copies out every tile changed since the last call and clears the dirty marks.
    /// Returns nil when nothing changed.
    public func takeDirtyTiles() -> DirtyTiles? {
        lock.lock()
        guard anyDirty, let p = pixels, width > 0, height > 0 else { lock.unlock(); return nil }
        anyDirty = false
        let ts = Self.tileSize
        let snapshotGeneration = generation, snapshotWidth = width, snapshotHeight = height
        var copies: [(Int, Int, Int, Int, Int, Int, Data)] = []
        for ty in 0..<tilesY {
            for tx in 0..<tilesX where dirty[ty * tilesX + tx] {
                dirty[ty * tilesX + tx] = false
                let x0 = tx * ts, y0 = ty * ts
                let w = min(ts, width - x0), h = min(ts, height - y0)
                var data = Data(count: w * h * 4)
                data.withUnsafeMutableBytes { raw in
                    let dst = raw.bindMemory(to: UInt32.self).baseAddress!
                    for row in 0..<h { (dst + row * w).update(from: p + (y0 + row) * width + x0, count: w) }
                }
                copies.append((tx, ty, x0, y0, w, h, data))
            }
        }
        lock.unlock()
        let out = copies.compactMap { tx, ty, x, y, w, h, data -> Tile? in
            guard let image = Self.image(data: data, width: w, height: h) else { return nil }
            return Tile(column: tx, row: ty, rect: CGRect(x: x, y: y, width: w, height: h), image: image)
        }
        return DirtyTiles(generation: snapshotGeneration, width: snapshotWidth, height: snapshotHeight, tiles: out)
    }

    public func isCurrentGeneration(_ value: Int) -> Bool {
        generation == value
    }

    public func markAllDirty() {
        lock.lock(); defer { lock.unlock() }
        dirty = [Bool](repeating: true, count: tilesX * tilesY)
        anyDirty = !dirty.isEmpty
    }

    /// Snapshot of the whole framebuffer as a CGImage (copies the pixels).
    public func makeImage() -> CGImage? {
        lock.lock()
        guard let p = pixels, width > 0, height > 0 else { lock.unlock(); return nil }
        let data = Data(bytes: p, count: width * height * 4)
        let w = width, h = height
        lock.unlock()
        return Self.image(data: data, width: w, height: h)
    }

    private static let colorSpace = CGColorSpaceCreateDeviceRGB()

    private static func image(data: Data, width w: Int, height h: Int) -> CGImage? {
        guard let provider = CGDataProvider(data: data as CFData) else { return nil }
        return CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: w * 4,
                       space: colorSpace,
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
