import Foundation

/// Wire colors only. The framebuffer and all pointer coordinates stay at native resolution.
public enum RFBPixelFormat: Sendable {
    case fullColor, rgb565

    var pixelBytes: Int { self == .rgb565 ? 2 : 4 }
    var compactBytes: Int { self == .rgb565 ? 2 : 3 }

    var setPixelFormat: Data {
        var d = Data([0, 0, 0, 0])
        switch self {
        case .fullColor:
            d.append(contentsOf: [32, 24, 0, 1, 0, 255, 0, 255, 0, 255, 16, 8, 0, 0, 0, 0])
        case .rgb565:
            d.append(contentsOf: [16, 16, 0, 1, 0, 31, 0, 63, 0, 31, 11, 5, 0, 0, 0, 0])
        }
        return d
    }

    @inline(__always)
    func color(_ p: UnsafePointer<UInt8>) -> UInt32 {
        let v = UInt32(p[0]) | UInt32(p[1]) << 8
        if self == .fullColor { return v | UInt32(p[2]) << 16 }
        let r = v >> 11, g = (v >> 5) & 63, b = v & 31
        // Replicate the top bits to map 5/6 bit white to exactly 255.
        return ((r << 3 | r >> 2) << 16) | ((g << 2 | g >> 4) << 8) | (b << 3 | b >> 2)
    }
}
