import Foundation

public enum RDConstants {
    public static let protocolVersion = 1
    public static let defaultPort: UInt16 = 47800
    public static let bonjourType = "_rdesktop._tcp"
    public static let screenSharingBonjourType = "_rfb._tcp"
    public static let screenSharingPort: UInt16 = 5900
    public static let maxFrameSize = 32 * 1024 * 1024
}

public enum RDError: Error, LocalizedError, Equatable {
    case frameTooLarge(Int)
    case malformed(String)
    case authFailed
    case decryptFailed
    case remote(String)
    case closed
    case timeout
    case versionMismatch(Int)

    public var errorDescription: String? {
        switch self {
        case .frameTooLarge(let n): return "Frame too large (\(n) bytes)"
        case .malformed(let s): return "Malformed data: \(s)"
        case .authFailed: return "Authentication failed (wrong code or host was reset — re-pair)"
        case .decryptFailed: return "Decryption failed"
        case .remote(let s): return s
        case .closed: return "Connection closed"
        case .timeout: return "Timed out"
        case .versionMismatch(let v): return "Incompatible protocol version \(v)"
        }
    }
}

/// Length-prefixed framing: u32 big-endian length + body.
public enum Framing {
    public static func frame(_ body: Data) -> Data {
        var out = Data(capacity: body.count + 4)
        out.appendBE(UInt32(body.count))
        out.append(body)
        return out
    }
}

/// Accumulates stream bytes and yields complete frame bodies.
public struct FrameReader {
    private var buffer = Data()
    private var offset = 0
    public let maxSize: Int

    public init(maxSize: Int = RDConstants.maxFrameSize) { self.maxSize = maxSize }

    public mutating func append(_ data: Data) { buffer.append(data) }

    public mutating func next() throws -> Data? {
        let available = buffer.count - offset
        guard available >= 4 else { compact(); return nil }
        let start = buffer.startIndex + offset
        let len = Int(buffer[start]) << 24 | Int(buffer[start + 1]) << 16 | Int(buffer[start + 2]) << 8 | Int(buffer[start + 3])
        guard len <= maxSize else { throw RDError.frameTooLarge(len) }
        guard available >= 4 + len else { compact(); return nil }
        let body = buffer.subdata(in: (start + 4)..<(start + 4 + len))
        offset += 4 + len
        return body
    }

    private mutating func compact() {
        if offset > 0 {
            buffer.removeSubrange(buffer.startIndex..<(buffer.startIndex + offset))
            offset = 0
        }
    }
}

// MARK: - Binary helpers

extension Data {
    mutating func appendBE<T: FixedWidthInteger>(_ v: T) {
        var be = v.bigEndian
        Swift.withUnsafeBytes(of: &be) { append(contentsOf: $0) }
    }
}

struct ByteReader {
    let data: Data
    var pos: Int

    init(_ data: Data) { self.data = data; self.pos = data.startIndex }

    var remaining: Int { data.endIndex - pos }

    mutating func read<T: FixedWidthInteger>(_: T.Type) throws -> T {
        let size = MemoryLayout<T>.size
        guard remaining >= size else { throw RDError.malformed("short read") }
        var v: T = 0
        for i in 0..<size { v = (v << 8) | T(data[pos + i]) }
        pos += size
        return v
    }

    mutating func readBytes(_ n: Int) throws -> Data {
        guard n >= 0, remaining >= n else { throw RDError.malformed("short read") }
        let d = data.subdata(in: pos..<(pos + n))
        pos += n
        return d
    }

    mutating func readRest() -> Data {
        let d = data.subdata(in: pos..<data.endIndex)
        pos = data.endIndex
        return d
    }
}
