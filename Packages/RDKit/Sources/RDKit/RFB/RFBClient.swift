import Foundation
import Network
import CoreGraphics
import CZlib

/// RFB (VNC) client for macOS's built-in Screen Sharing, using Apple's account authentication (type 30).
public final class RFBClient: @unchecked Sendable {
    public struct ServerInfo: Sendable {
        public var name: String
        public var width: Int
        public var height: Int
        public var version: String
    }

    public let framebuffer = Framebuffer()
    public private(set) var serverInfo: ServerInfo?

    /// All callbacks are invoked on the client's internal queue.
    public var onResize: ((Int, Int) -> Void)?
    /// Called after a complete FramebufferUpdate was applied.
    public var onUpdate: (() -> Void)?
    public var onCursor: ((RemoteCursor) -> Void)?
    public var onClipboard: ((String) -> Void)?
    public var onClose: ((Error?) -> Void)?

    public let connection: NWConnection
    private let queue = DispatchQueue(label: "rd.rfb", qos: .userInteractive)
    private var reader: StreamReader!
    private var zlib = ZlibInflater()
    private var closed = false
    private var loopTask: Task<Void, Never>?
    public private(set) var bytesReceived = 0
    public private(set) var updatesReceived = 0
    /// Rectangles received per encoding number (diagnostics).
    public private(set) var rectsByEncoding: [Int32: Int] = [:]
    /// Seconds spent inflating/decoding ZRLE rectangles (excludes waiting for the network).
    public private(set) var decodeSeconds: Double = 0

    public init(connection: NWConnection) {
        self.connection = connection
    }

    // MARK: Connect

    public func connect(username: String, password: String) async throws -> ServerInfo {
        try await startConnection()
        reader = StreamReader(connection: connection) { [weak self] n in self?.bytesReceived += n }

        // Version
        let versionData = try await reader.bytes(12)
        guard let version = String(data: versionData, encoding: .ascii), version.hasPrefix("RFB ") else {
            throw RDError.malformed("not a VNC server")
        }
        send(Data("RFB 003.008\n".utf8))

        // Security types
        let count = Int(try await reader.u8())
        if count == 0 { throw RDError.remote(try await readReason()) }
        let types = [UInt8](try await reader.bytes(count))
        if types.contains(30) {
            send(Data([30]))
            let generator = try await reader.bytes(2)
            let keyLen = Int(try await reader.u16())
            let prime = try await reader.bytes(keyLen)
            let serverPub = try await reader.bytes(keyLen)
            let response = try ARDAuth.response(generator: generator, prime: prime, serverPublicKey: serverPub,
                                                username: username, password: password)
            send(response)
        } else if types.contains(1) {
            send(Data([1]))
        } else {
            throw RDError.remote("This Mac doesn't offer a supported login method (offered: \(types)). Turn on Screen Sharing in System Settings → General → Sharing.")
        }
        let result = try await reader.u32()
        if result != 0 {
            let reason = (try? await readReason()) ?? ""
            throw reason.isEmpty ? RDError.authFailed : RDError.remote("Login failed: \(reason)")
        }

        // Init
        send(Data([1])) // shared
        let w = Int(try await reader.u16())
        let h = Int(try await reader.u16())
        _ = try await reader.bytes(16) // server pixel format; we override below
        let nameLen = Int(try await reader.u32())
        let name = String(decoding: try await reader.bytes(nameLen), as: UTF8.self)
        framebuffer.resize(width: w, height: h)
        let info = ServerInfo(name: name, width: w, height: h, version: version.trimmingCharacters(in: .whitespacesAndNewlines))
        serverInfo = info

        sendPixelFormat()
        sendEncodings()
        requestUpdate(incremental: false)

        loopTask = Task.detached(priority: .userInitiated) { [weak self] in await self?.runLoop() }
        return info
    }

    private func startConnection() async throws {
        if case .ready = connection.state { return }
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            var resumed = false
            connection.stateUpdateHandler = { st in
                guard !resumed else { return }
                switch st {
                case .ready: resumed = true; cont.resume()
                case .failed(let e), .waiting(let e): resumed = true; cont.resume(throwing: e)
                case .cancelled: resumed = true; cont.resume(throwing: RDError.closed)
                default: break
                }
            }
            if case .setup = connection.state { connection.start(queue: queue) }
        }
        connection.stateUpdateHandler = { [weak self] st in
            switch st {
            case .failed(let e): self?.finish(e)
            case .cancelled: self?.finish(nil)
            default: break
            }
        }
    }

    private func readReason() async throws -> String {
        let len = Int(try await reader.u32())
        return String(decoding: try await reader.bytes(min(len, 4096)), as: UTF8.self)
    }

    public func close() {
        connection.cancel()
        finish(nil)
    }

    private func finish(_ error: Error?) {
        queue.async { [self] in
            guard !closed else { return }
            closed = true
            loopTask?.cancel()
            connection.cancel()
            let cb = onClose
            onClose = nil
            cb?(error)
        }
    }

    // MARK: Client → server

    private func send(_ data: Data) {
        connection.send(content: data, completion: .contentProcessed { _ in })
    }

    private func sendPixelFormat() {
        var d = Data([0, 0, 0, 0])
        // bpp 32, depth 24, little-endian, true colour, max 255 each, shifts R16 G8 B0
        d.append(contentsOf: [32, 24, 0, 1])
        d.appendBE(UInt16(255)); d.appendBE(UInt16(255)); d.appendBE(UInt16(255))
        d.append(contentsOf: [16, 8, 0, 0, 0, 0])
        send(d)
    }

    private func sendEncodings() {
        let encodings: [Int32] = [16 /*ZRLE*/, 5 /*Hextile*/, 1 /*CopyRect*/, 0 /*Raw*/, -223 /*DesktopSize*/, -239 /*Cursor*/, -224 /*LastRect*/]
        var d = Data([2, 0])
        d.appendBE(UInt16(encodings.count))
        for e in encodings { d.appendBE(UInt32(bitPattern: e)) }
        send(d)
    }

    public func requestUpdate(incremental: Bool) {
        var d = Data([3, incremental ? 1 : 0])
        d.appendBE(UInt16(0)); d.appendBE(UInt16(0))
        d.appendBE(UInt16(clamping: framebuffer.width)); d.appendBE(UInt16(clamping: framebuffer.height))
        send(d)
    }

    /// Pointer at framebuffer pixel coordinates. Button mask: 1 left, 2 middle, 4 right, 8/16 wheel up/down, 32/64 wheel left/right.
    public func sendPointer(x: Int, y: Int, buttons: UInt8) {
        var d = Data([5, buttons])
        d.appendBE(UInt16(clamping: max(0, x))); d.appendBE(UInt16(clamping: max(0, y)))
        send(d)
    }

    public func sendKey(_ keysym: UInt32, down: Bool) {
        var d = Data([4, down ? 1 : 0, 0, 0])
        d.appendBE(keysym)
        send(d)
    }

    /// Apple extension (RFB 003.889, client message 0x08): ask the server to scale the framebuffer.
    /// Reverse-engineered and experimental; scale < 1 downsamples on the Mac.
    public func sendAppleScaleFactor(_ scale: Double) {
        var d = Data([8, 0])
        d.appendBE(scale.bitPattern)
        send(d)
    }

    /// Largest right/bottom edge of any rectangle seen (diagnostics: tells if scaling took effect).
    public private(set) var maxRectExtent = (x: 0, y: 0)

    public func sendClipboard(_ text: String) {
        let latin1 = text.data(using: .isoLatin1, allowLossyConversion: true) ?? Data()
        var d = Data([6, 0, 0, 0])
        d.appendBE(UInt32(latin1.count))
        d.append(latin1)
        send(d)
    }

    // MARK: Server → client

    private func runLoop() async {
        do {
            while !Task.isCancelled {
                let type = try await reader.u8()
                switch type {
                case 0: try await readFramebufferUpdate()
                case 1:
                    _ = try await reader.bytes(1)
                    _ = try await reader.u16()
                    let n = Int(try await reader.u16())
                    _ = try await reader.bytes(n * 6)
                case 2: break // bell
                case 3:
                    _ = try await reader.bytes(3)
                    let len = Int(try await reader.u32())
                    let text = try await reader.bytes(len)
                    let s = String(data: text, encoding: .isoLatin1) ?? ""
                    queue.async { [weak self] in self?.onClipboard?(s) }
                default:
                    throw RDError.malformed("unknown server message \(type)")
                }
            }
        } catch {
            finish(error)
        }
    }

    private func readFramebufferUpdate() async throws {
        _ = try await reader.bytes(1)
        let n = Int(try await reader.u16())
        // Pipeline: ask for the next update right away so decoding overlaps the network.
        requestUpdate(incremental: true)
        var i = 0
        while i < n {
            i += 1
            let x = Int(try await reader.u16()), y = Int(try await reader.u16())
            let w = Int(try await reader.u16()), h = Int(try await reader.u16())
            let enc = Int32(bitPattern: try await reader.u32())
            rectsByEncoding[enc, default: 0] += 1
            if enc >= 0 { maxRectExtent = (max(maxRectExtent.x, x + w), max(maxRectExtent.y, y + h)) }
            switch enc {
            case 0: try await decodeRaw(x: x, y: y, w: w, h: h)
            case 1:
                let sx = Int(try await reader.u16()), sy = Int(try await reader.u16())
                framebuffer.copyRect(srcX: sx, srcY: sy, x: x, y: y, w: w, h: h)
            case 5: try await decodeHextile(x: x, y: y, w: w, h: h)
            case 16: try await decodeZRLE(x: x, y: y, w: w, h: h)
            case -223:
                framebuffer.resize(width: w, height: h)
                serverInfo?.width = w; serverInfo?.height = h
                queue.async { [weak self] in self?.onResize?(w, h) }
                requestUpdate(incremental: false)
            case -239: try await decodeCursor(hotX: x, hotY: y, w: w, h: h)
            case -224: i = n // LastRect
            default: throw RDError.malformed("unsupported encoding \(enc)")
            }
        }
        updatesReceived += 1
        queue.async { [weak self] in self?.onUpdate?() }
    }

    private func decodeRaw(x: Int, y: Int, w: Int, h: Int) async throws {
        let data = try await reader.bytes(w * h * 4)
        data.withUnsafeBytes { raw in
            let px = raw.bindMemory(to: UInt32.self)
            framebuffer.withLock { framebuffer.putLocked(x: x, y: y, w: w, h: h, src: px.baseAddress!) }
        }
    }

    private func pixel(_ d: Data, _ i: Int) -> UInt32 {
        UInt32(d[i]) | UInt32(d[i + 1]) << 8 | UInt32(d[i + 2]) << 16
    }

    private func decodeHextile(x: Int, y: Int, w: Int, h: Int) async throws {
        var bg: UInt32 = 0, fg: UInt32 = 0
        var ty = y
        while ty < y + h {
            let th = min(16, y + h - ty)
            var tx = x
            while tx < x + w {
                let tw = min(16, x + w - tx)
                let sub = try await reader.u8()
                if sub & 1 != 0 {
                    try await decodeRaw(x: tx, y: ty, w: tw, h: th)
                } else {
                    if sub & 2 != 0 { bg = try await reader.pixel32() }
                    if sub & 4 != 0 { fg = try await reader.pixel32() }
                    var rects: [(Int, Int, Int, Int, UInt32)] = []
                    if sub & 8 != 0 {
                        let count = Int(try await reader.u8())
                        let colored = sub & 16 != 0
                        let data = try await reader.bytes(count * (colored ? 6 : 2))
                        var p = data.startIndex
                        for _ in 0..<count {
                            var c = fg
                            if colored { c = pixel(data, p); p += 4 }
                            let xy = Int(data[p]), wh = Int(data[p + 1]); p += 2
                            rects.append((tx + (xy >> 4), ty + (xy & 15), (wh >> 4) + 1, (wh & 15) + 1, c))
                        }
                    }
                    let background = bg
                    framebuffer.withLock {
                        framebuffer.fillLocked(x: tx, y: ty, w: tw, h: th, color: background)
                        for r in rects { framebuffer.fillLocked(x: r.0, y: r.1, w: r.2, h: r.3, color: r.4) }
                    }
                }
                tx += 16
            }
            ty += 16
        }
    }

    private func decodeZRLE(x: Int, y: Int, w: Int, h: Int) async throws {
        let len = Int(try await reader.u32())
        let compressed = try await reader.bytes(len)
        let t0 = CFAbsoluteTimeGetCurrent()
        defer { decodeSeconds += CFAbsoluteTimeGetCurrent() - t0 }
        let data = try zlib.inflate(compressed)
        try ZRLEDecoder.decode(data, x: x, y: y, w: w, h: h, into: framebuffer)
    }

    private func decodeCursor(hotX: Int, hotY: Int, w: Int, h: Int) async throws {
        guard w > 0, h > 0 else {
            queue.async { [weak self] in self?.onCursor?(RemoteCursor(image: nil, hotspotX: 0, hotspotY: 0, width: 0, height: 0)) }
            return
        }
        let px = try await reader.bytes(w * h * 4)
        let rowBytes = (w + 7) / 8
        let mask = try await reader.bytes(rowBytes * h)
        var rgba = [UInt32](repeating: 0, count: w * h)
        px.withUnsafeBytes { raw in
            let src = raw.bindMemory(to: UInt32.self)
            for row in 0..<h {
                for col in 0..<w {
                    let bit = mask[mask.startIndex + row * rowBytes + col / 8] & (0x80 >> UInt8(col % 8))
                    rgba[row * w + col] = bit != 0 ? (0xFF00_0000 | (src[row * w + col] & 0x00FF_FFFF)) : 0
                }
            }
        }
        let data = rgba.withUnsafeBufferPointer { Data(buffer: $0) }
        let image = CGDataProvider(data: data as CFData).flatMap {
            CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: w * 4,
                    space: CGColorSpaceCreateDeviceRGB(),
                    bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue),
                    provider: $0, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
        }
        let cursor = RemoteCursor(image: image, hotspotX: hotX, hotspotY: hotY, width: w, height: h)
        queue.async { [weak self] in self?.onCursor?(cursor) }
    }
}

// MARK: - ZRLE

enum ZRLEDecoder {
    /// `data` is the inflated ZRLE payload for one rectangle (CPIXEL = 3 bytes, little-endian).
    static func decode(_ bytes: Data, x: Int, y: Int, w: Int, h: Int, into fb: Framebuffer) throws {
        try bytes.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            guard let base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else {
                if w > 0 && h > 0 { throw RDError.malformed("ZRLE empty") }
                return
            }
            try decode(base, count: raw.count, x: x, y: y, w: w, h: h, into: fb)
        }
    }

    private static func decode(_ d: UnsafePointer<UInt8>, count n: Int, x: Int, y: Int, w: Int, h: Int, into fb: Framebuffer) throws {
        var p = 0
        let truncated = RDError.malformed("ZRLE truncated")
        @inline(__always) func cpixel(_ i: Int) -> UInt32 {
            UInt32(d[i]) | UInt32(d[i + 1]) << 8 | UInt32(d[i + 2]) << 16
        }
        let tile = UnsafeMutablePointer<UInt32>.allocate(capacity: 64 * 64)
        defer { tile.deallocate() }
        var palette = [UInt32](repeating: 0, count: 128)

        var ty = y
        while ty < y + h {
            let th = min(64, y + h - ty)
            var tx = x
            while tx < x + w {
                let tw = min(64, x + w - tx)
                let count = tw * th
                guard p < n else { throw truncated }
                let sub = Int(d[p]); p += 1
                switch sub {
                case 0:
                    guard p + count * 3 <= n else { throw truncated }
                    for i in 0..<count { tile[i] = cpixel(p + i * 3) }
                    p += count * 3
                case 1:
                    guard p + 3 <= n else { throw truncated }
                    tile.update(repeating: cpixel(p), count: count)
                    p += 3
                case 2...16:
                    guard p + sub * 3 <= n else { throw truncated }
                    for i in 0..<sub { palette[i] = cpixel(p + i * 3) }
                    p += sub * 3
                    let bits = sub == 2 ? 1 : (sub <= 4 ? 2 : 4)
                    let mask = UInt8((1 << bits) - 1)
                    let rowBytes = (tw * bits + 7) / 8
                    guard p + rowBytes * th <= n else { throw truncated }
                    for row in 0..<th {
                        let rowBase = d + p + row * rowBytes
                        let out = tile + row * tw
                        for col in 0..<tw {
                            let bitPos = col * bits
                            let shift = 8 - bits - (bitPos & 7)
                            let idx = Int((rowBase[bitPos >> 3] >> UInt8(shift)) & mask)
                            out[col] = idx < sub ? palette[idx] : 0
                        }
                    }
                    p += rowBytes * th
                case 128:
                    var i = 0
                    while i < count {
                        guard p + 3 <= n else { throw truncated }
                        let c = cpixel(p); p += 3
                        var len = 1
                        while true {
                            guard p < n else { throw truncated }
                            let b = Int(d[p]); p += 1
                            len += b
                            if b != 255 { break }
                        }
                        let k = min(len, count - i)
                        (tile + i).update(repeating: c, count: k)
                        i += k
                    }
                case 130...255:
                    let ps = sub - 128
                    guard p + ps * 3 <= n else { throw truncated }
                    for j in 0..<ps { palette[j] = cpixel(p + j * 3) }
                    p += ps * 3
                    var i = 0
                    while i < count {
                        guard p < n else { throw truncated }
                        let b = Int(d[p]); p += 1
                        let idx = b & 127
                        let c = idx < ps ? palette[idx] : 0
                        var len = 1
                        if b & 128 != 0 {
                            while true {
                                guard p < n else { throw truncated }
                                let r = Int(d[p]); p += 1
                                len += r
                                if r != 255 { break }
                            }
                        }
                        let k = min(len, count - i)
                        (tile + i).update(repeating: c, count: k)
                        i += k
                    }
                default:
                    throw RDError.malformed("ZRLE subencoding \(sub)")
                }
                fb.withLock { fb.putLocked(x: tx, y: ty, w: tw, h: th, src: tile) }
                tx += 64
            }
            ty += 64
        }
    }
}

/// Persistent zlib inflater (ZRLE uses one stream for the whole connection).
final class ZlibInflater {
    private var stream = z_stream()
    private var initialized = false
    private var out = [UInt8](repeating: 0, count: 1 << 20)

    deinit { if initialized { inflateEnd(&stream) } }

    func inflate(_ input: Data) throws -> Data {
        if !initialized {
            guard inflateInit_(&stream, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK else {
                throw RDError.malformed("zlib init")
            }
            initialized = true
        }
        var result = Data()
        try input.withUnsafeBytes { (inBuf: UnsafeRawBufferPointer) in
            guard let base = inBuf.baseAddress else { return }
            stream.next_in = UnsafeMutablePointer(mutating: base.assumingMemoryBound(to: Bytef.self))
            stream.avail_in = uInt(inBuf.count)
            repeat {
                let produced: Int = try out.withUnsafeMutableBufferPointer { o in
                    stream.next_out = o.baseAddress
                    stream.avail_out = uInt(o.count)
                    let ret = CZlib.inflate(&stream, Z_SYNC_FLUSH)
                    if ret != Z_OK && ret != Z_STREAM_END && ret != Z_BUF_ERROR {
                        throw RDError.malformed("zlib inflate \(ret)")
                    }
                    return o.count - Int(stream.avail_out)
                }
                result.append(contentsOf: out[0..<produced])
                if produced == 0 && stream.avail_in == 0 { break }
            } while stream.avail_in > 0 || stream.avail_out == 0
            stream.next_in = nil
        }
        return result
    }
}

// MARK: - Buffered async reader

final class StreamReader {
    private let connection: NWConnection
    private var buffer = Data()
    private var pos = 0
    private let onBytes: (Int) -> Void

    init(connection: NWConnection, onBytes: @escaping (Int) -> Void) {
        self.connection = connection
        self.onBytes = onBytes
    }

    private func fill(_ n: Int) async throws {
        while buffer.count - pos < n {
            if pos > 0 && pos >= buffer.count / 2 {
                buffer.removeSubrange(buffer.startIndex..<(buffer.startIndex + pos))
                pos = 0
            }
            let chunk: Data = try await withCheckedThrowingContinuation { cont in
                connection.receive(minimumIncompleteLength: 1, maximumLength: 4 << 20) { data, _, isComplete, error in
                    if let error { cont.resume(throwing: error) }
                    else if let data, !data.isEmpty { cont.resume(returning: data) }
                    else if isComplete { cont.resume(throwing: RDError.closed) }
                    else { cont.resume(returning: Data()) }
                }
            }
            onBytes(chunk.count)
            buffer.append(chunk)
        }
    }

    func bytes(_ n: Int) async throws -> Data {
        if n == 0 { return Data() }
        try await fill(n)
        let start = buffer.startIndex + pos
        let d = buffer.subdata(in: start..<(start + n))
        pos += n
        return d
    }

    func u8() async throws -> UInt8 {
        try await fill(1)
        let v = buffer[buffer.startIndex + pos]
        pos += 1
        return v
    }

    func u16() async throws -> UInt16 {
        try await fill(2)
        let s = buffer.startIndex + pos
        pos += 2
        return UInt16(buffer[s]) << 8 | UInt16(buffer[s + 1])
    }

    func u32() async throws -> UInt32 {
        try await fill(4)
        let s = buffer.startIndex + pos
        pos += 4
        return UInt32(buffer[s]) << 24 | UInt32(buffer[s + 1]) << 16 | UInt32(buffer[s + 2]) << 8 | UInt32(buffer[s + 3])
    }

    /// 32bpp little-endian pixel.
    func pixel32() async throws -> UInt32 {
        try await fill(4)
        let s = buffer.startIndex + pos
        pos += 4
        return UInt32(buffer[s]) | UInt32(buffer[s + 1]) << 8 | UInt32(buffer[s + 2]) << 16
    }
}
