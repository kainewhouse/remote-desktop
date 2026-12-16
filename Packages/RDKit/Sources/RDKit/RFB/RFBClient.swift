import Foundation
import Network
import CoreGraphics
import CZlib
import os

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
    /// Completed tiles are available while a large update is still in transit.
    public var onProgress: (() -> Void)?
    public var onCursor: ((RemoteCursor) -> Void)?
    public var onClipboard: ((String) -> Void)?
    public var onClose: ((Error?) -> Void)?

    public let connection: NWConnection
    private let queue = DispatchQueue(label: "rd.rfb", qos: .userInteractive)
    private var reader: StreamReader!
    private var zlib = ZlibInflater()
    private var closed = false
    private var loopTask: Task<Void, Never>?
    private struct Counters {
        var bytes = 0
        var updates = 0
        var lastTransferMS = 0.0
        var pendingInput: UInt64?
        var lastWriteMS: Double?
        var lastInputUpdateMS: Double?
    }
    private let counters = OSAllocatedUnfairLock(initialState: Counters())
    public var bytesReceived: Int { counters.withLock { $0.bytes } }
    public var updatesReceived: Int { counters.withLock { $0.updates } }
    /// Receipt of the update header through the last decoded rectangle, excluding idle time.
    public var lastTransferMS: Double { counters.withLock { $0.lastTransferMS } }
    /// Local network stack completion, not an acknowledgement from the Mac.
    public var lastInputWriteMS: Double? { counters.withLock { $0.lastWriteMS } }
    /// First subsequent screen update, which can include unrelated screen changes.
    public var lastInputUpdateMS: Double? { counters.withLock { $0.lastInputUpdateMS } }
    /// Rectangles received per encoding number (diagnostics).
    public private(set) var rectsByEncoding: [Int32: Int] = [:]
    /// Seconds spent inflating/decoding ZRLE rectangles (excludes waiting for the network).
    public private(set) var decodeSeconds: Double = 0

    public let pixelFormat: RFBPixelFormat
    private var lastProgress: UInt64 = 0
    private let paceLargeUpdates: Bool
    // Accessed only on queue. Input writes never wait on this queue.
    private var pacing = RefreshPacing()
    private var delayedRequest: DispatchWorkItem?

    public init(connection: NWConnection, pixelFormat: RFBPixelFormat = .fullColor,
                paceLargeUpdates: Bool = false) {
        self.paceLargeUpdates = paceLargeUpdates
        self.pixelFormat = pixelFormat
        self.connection = connection
    }

    // MARK: Connect

    public func connect(username: String, password: String) async throws -> ServerInfo {
        try await startConnection()
        reader = StreamReader(connection: connection) { [weak self] n in self?.counters.withLock { $0.bytes += n } }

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

        send(pixelFormat.setPixelFormat)
        sendEncodings()
        requestUpdate(incremental: false)

        loopTask = Task.detached(priority: .userInitiated) { [weak self] in await self?.runLoop() }
        return info
    }

    private func startConnection() async throws {
        if case .ready = connection.state { return }
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            let pending = OSAllocatedUnfairLock<CheckedContinuation<Void, Error>?>(initialState: cont)
            connection.stateUpdateHandler = { st in
                let result: Result<Void, Error>
                switch st {
                case .ready: result = .success(())
                case .failed(let e), .waiting(let e): result = .failure(e)
                case .cancelled: result = .failure(RDError.closed)
                default: return
                }
                let once = pending.withLock { value in
                    defer { value = nil }
                    return value
                }
                once?.resume(with: result)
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
            delayedRequest?.cancel()
            delayedRequest = nil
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

    /// Send a complete input event immediately, independently of framebuffer decoding.
    /// Keep only timing information. No key values or text are stored for diagnostics.
    public func sendInput(_ data: Data) {
        // A click starts with a button press and includes its release in the same write.
        let click = data.first == 5 && data.count >= 12 && data[data.startIndex + 1] & 7 != 0
        let kind: RefreshPacing.Input = data.first == 4 ? .key : (click ? .click : .motion)
        defer {
            if paceLargeUpdates {
                let time = DispatchTime.now().uptimeNanoseconds
                queue.async { [weak self] in
                    guard let self, !closed else { return }
                    pacing.input(kind, now: time)
                    if delayedRequest != nil { scheduleIncrementalRequest() }
                }
            }
        }
        // Track keys and discrete clicks, but not continuous motion or wheel bursts.
        guard kind != .motion else {
            send(data)
            return
        }
        let start = DispatchTime.now().uptimeNanoseconds
        counters.withLock {
            if $0.pendingInput == nil || start - ($0.pendingInput ?? start) > 2_000_000_000 {
                $0.pendingInput = start
                $0.lastInputUpdateMS = nil
            }
        }
        connection.send(content: data, completion: .contentProcessed { [weak self] error in
            guard let self, error == nil else { return }
            let elapsed = DispatchTime.now().uptimeNanoseconds - start
            self.counters.withLock { $0.lastWriteMS = Double(elapsed) / 1_000_000 }
        })
    }

    private func sendEncodings() {
        let encodings: [Int32] = [16 /*ZRLE*/, 5 /*Hextile*/, 1 /*CopyRect*/, 0 /*Raw*/, -223 /*DesktopSize*/, -239 /*Cursor*/, -224 /*LastRect*/]
        var d = Data([2, 0])
        d.appendBE(UInt16(encodings.count))
        for e in encodings { d.appendBE(UInt32(bitPattern: e)) }
        send(d)
    }

    private func scheduleIncrementalRequest() {
        delayedRequest?.cancel()
        delayedRequest = nil
        guard !closed else { return }
        let delay = pacing.remaining(now: DispatchTime.now().uptimeNanoseconds)
        guard delay > 0 else { requestUpdate(incremental: true); return }
        let work = DispatchWorkItem { [weak self] in
            guard let self, !closed else { return }
            delayedRequest = nil
            requestUpdate(incremental: true)
        }
        delayedRequest = work
        queue.asyncAfter(deadline: .now() + .nanoseconds(Int(delay)), execute: work)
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
        // A server can serialize input handling behind its framebuffer writes.
        // Keep one request outstanding, including before the first tap/keystroke.
        // While decoding, the outbound stream is free for input.
        let start = DispatchTime.now().uptimeNanoseconds
        let initialBytes = bytesReceived - reader.unreadBytes
        var resized = false
        var hasPixels = false
        var i = 0
        while i < n {
            i += 1
            let x = Int(try await reader.u16()), y = Int(try await reader.u16())
            let w = Int(try await reader.u16()), h = Int(try await reader.u16())
            let enc = Int32(bitPattern: try await reader.u32())
            rectsByEncoding[enc, default: 0] += 1
            if enc >= 0 {
                hasPixels = true
                maxRectExtent = (max(maxRectExtent.x, x + w), max(maxRectExtent.y, y + h))
            }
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
                resized = true
            case -239: try await decodeCursor(hotX: x, hotY: y, w: w, h: h)
            case -224: i = n // LastRect
            default: throw RDError.malformed("unsupported encoding \(enc)")
            }
            if i < n && enc >= 0 { progress() }
        }
        let elapsed = DispatchTime.now().uptimeNanoseconds - start
        let payloadBytes = bytesReceived - reader.unreadBytes - initialBytes
        if !paceLargeUpdates { requestUpdate(incremental: !resized) }
        counters.withLock { [hasPixels] in
            $0.updates += 1
            $0.lastTransferMS = Double(elapsed) / 1_000_000
            if hasPixels, let key = $0.pendingInput, key <= start {
                $0.lastInputUpdateMS = Double(start + elapsed - key) / 1_000_000
                $0.pendingInput = nil
            }
        }
        queue.async { [weak self, resized] in
            guard let self, !closed else { return }
            if paceLargeUpdates {
                if resized {
                    delayedRequest?.cancel()
                    delayedRequest = nil
                    pacing = RefreshPacing()
                    requestUpdate(incremental: false)
                } else {
                    pacing.completed(bytes: payloadBytes, duration: elapsed,
                                     now: DispatchTime.now().uptimeNanoseconds)
                    scheduleIncrementalRequest()
                }
            }
            onUpdate?()
        }
    }

    private func progress() {
        guard onProgress != nil else { return }
        let now = DispatchTime.now().uptimeNanoseconds
        guard now - lastProgress >= 16_000_000 else { return }
        lastProgress = now
        queue.async { [weak self] in self?.onProgress?() }
    }

    private func decodeRaw(x: Int, y: Int, w: Int, h: Int) async throws {
        guard w > 0, h > 0 else { return }
        let stride = pixelFormat.pixelBytes
        let rowsPerChunk = max(1, 65536 / (w * stride))
        var row = 0
        while row < h {
            let rows = min(rowsPerChunk, h - row)
            let data = try await reader.bytes(w * rows * stride)
            data.withUnsafeBytes { raw in
                func write(_ src: UnsafePointer<UInt32>) {
                    framebuffer.withLock { framebuffer.putLocked(x: x, y: y + row, w: w, h: rows, src: src) }
                }
                if pixelFormat == .fullColor {
                    write(raw.bindMemory(to: UInt32.self).baseAddress!)
                } else {
                    let src = raw.bindMemory(to: UInt8.self).baseAddress!
                    var converted = [UInt32](repeating: 0, count: w * rows)
                    for i in converted.indices { converted[i] = pixelFormat.color(src + i * stride) }
                    converted.withUnsafeBufferPointer { write($0.baseAddress!) }
                }
            }
            row += rows
            if row < h { progress() }
        }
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
                    if sub & 2 != 0 { bg = try await reader.pixel(pixelFormat) }
                    if sub & 4 != 0 { fg = try await reader.pixel(pixelFormat) }
                    var rects: [(Int, Int, Int, Int, UInt32)] = []
                    if sub & 8 != 0 {
                        let count = Int(try await reader.u8())
                        let colored = sub & 16 != 0
                        let data = try await reader.bytes(count * (colored ? pixelFormat.pixelBytes + 2 : 2))
                        var p = data.startIndex
                        for _ in 0..<count {
                            var c = fg
                            if colored {
                                c = data.withUnsafeBytes { pixelFormat.color($0.bindMemory(to: UInt8.self).baseAddress! + p) }
                                p += pixelFormat.pixelBytes
                            }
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
            if ty < y + h { progress() }
        }
    }

    private func decodeZRLE(x: Int, y: Int, w: Int, h: Int) async throws {
        let len = Int(try await reader.u32())
        let decoder = ZRLEDecoder(x: x, y: y, w: w, h: h, into: framebuffer, format: pixelFormat)
        var remaining = len
        while remaining > 0 {
            // Start displaying even a single enormous rectangle before its final byte arrives.
            let chunk = try await reader.chunk(upTo: min(remaining, 32 * 1024))
            remaining -= chunk.count
            let t0 = CFAbsoluteTimeGetCurrent()
            let before = decoder.tilesDecoded
            try zlib.inflate(chunk) { try decoder.append($0) }
            decodeSeconds += CFAbsoluteTimeGetCurrent() - t0
            if remaining > 0 && decoder.tilesDecoded > before { progress() }
        }
        try decoder.finish()
    }

    private func decodeCursor(hotX: Int, hotY: Int, w: Int, h: Int) async throws {
        guard w > 0, h > 0 else {
            queue.async { [weak self] in self?.onCursor?(RemoteCursor(image: nil, hotspotX: 0, hotspotY: 0, width: 0, height: 0)) }
            return
        }
        let px = try await reader.bytes(w * h * pixelFormat.pixelBytes)
        let rowBytes = (w + 7) / 8
        let mask = try await reader.bytes(rowBytes * h)
        var rgba = [UInt32](repeating: 0, count: w * h)
        px.withUnsafeBytes { raw in
            let src = raw.bindMemory(to: UInt8.self).baseAddress!
            for row in 0..<h {
                for col in 0..<w {
                    let bit = mask[mask.startIndex + row * rowBytes + col / 8] & (0x80 >> UInt8(col % 8))
                    rgba[row * w + col] = bit != 0 ? (0xFF00_0000 | pixelFormat.color(src + (row * w + col) * pixelFormat.pixelBytes)) : 0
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

/// Keeps only the incomplete tail tile between inflater chunks. A tile is committed
/// atomically, so presentation never sees half a palette or a partial run.
final class ZRLEDecoder {
    private let x, y, w, h: Int
    private let fb: Framebuffer
    private let format: RFBPixelFormat
    private var tx, ty: Int
    private var pending = Data()
    private let tile = UnsafeMutablePointer<UInt32>.allocate(capacity: 64 * 64)
    private var palette = [UInt32](repeating: 0, count: 128)
    private(set) var tilesDecoded = 0

    init(x: Int, y: Int, w: Int, h: Int, into fb: Framebuffer, format: RFBPixelFormat) {
        self.x = x; self.y = y; self.w = w; self.h = h
        self.tx = x; self.ty = y; self.fb = fb; self.format = format
    }

    deinit { tile.deallocate() }

    static func decode(_ bytes: Data, x: Int, y: Int, w: Int, h: Int, into fb: Framebuffer,
                       format: RFBPixelFormat = .fullColor) throws {
        let decoder = ZRLEDecoder(x: x, y: y, w: w, h: h, into: fb, format: format)
        try bytes.withUnsafeBytes { try decoder.append($0) }
        try decoder.finish()
    }

    func append(_ bytes: UnsafeRawBufferPointer) throws {
        guard !bytes.isEmpty else { return }
        if pending.isEmpty {
            let used = try consume(bytes)
            if used < bytes.count { pending = Data(bytes[used...]) }
        } else {
            pending.append(contentsOf: bytes)
            let used = try pending.withUnsafeBytes { try consume($0) }
            pending = used == pending.count ? Data() : Data(pending.dropFirst(used))
        }
    }

    func finish() throws {
        guard (ty >= y + h || w == 0) && pending.isEmpty else { throw RDError.malformed("ZRLE truncated") }
    }

    private enum Partial: Error { case tile }

    private func consume(_ bytes: UnsafeRawBufferPointer) throws -> Int {
        let d = bytes.bindMemory(to: UInt8.self).baseAddress!
        let n = bytes.count, stride = format.compactBytes
        var p = 0
        let truncated = Partial.tile
        @inline(__always) func cpixel(_ i: Int) -> UInt32 { format.color(d + i) }
        while p < n {
            guard ty < y + h && w > 0 else { throw RDError.malformed("ZRLE trailing data") }
            let start = p
            let tw = min(64, x + w - tx), th = min(64, y + h - ty)
            do {
                let count = tw * th
                guard p < n else { throw truncated }
                let sub = Int(d[p]); p += 1
                switch sub {
                case 0:
                    guard p + count * stride <= n else { throw truncated }
                    for i in 0..<count { tile[i] = cpixel(p + i * stride) }
                    p += count * stride
                case 1:
                    guard p + stride <= n else { throw truncated }
                    tile.update(repeating: cpixel(p), count: count)
                    p += stride
                case 2...16:
                    guard p + sub * stride <= n else { throw truncated }
                    for i in 0..<sub { palette[i] = cpixel(p + i * stride) }
                    p += sub * stride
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
                        guard p + stride <= n else { throw truncated }
                        let c = cpixel(p); p += stride
                        var len = 1
                        while true {
                            guard p < n else { throw truncated }
                            let b = Int(d[p]); p += 1
                            len += b
                            guard len <= count - i else { throw RDError.malformed("ZRLE run exceeds tile") }
                            if b != 255 { break }
                        }
                        let k = min(len, count - i)
                        (tile + i).update(repeating: c, count: k)
                        i += k
                    }
                case 130...255:
                    let ps = sub - 128
                    guard p + ps * stride <= n else { throw truncated }
                    for j in 0..<ps { palette[j] = cpixel(p + j * stride) }
                    p += ps * stride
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
                                guard len <= count - i else { throw RDError.malformed("ZRLE run exceeds tile") }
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
            } catch Partial.tile {
                return start
            }
            fb.withLock { fb.putLocked(x: tx, y: ty, w: tw, h: th, src: tile) }
            tilesDecoded += 1
            tx += tw
            if tx == x + w { tx = x; ty += th }
        }
        return p
    }
}

/// Persistent zlib inflater (ZRLE uses one stream for the whole connection).
final class ZlibInflater {
    private var stream = z_stream()
    private var initialized = false
    private var out = [UInt8](repeating: 0, count: 128 * 1024)

    deinit { if initialized { inflateEnd(&stream) } }

    func inflate(_ input: Data, consume: (UnsafeRawBufferPointer) throws -> Void) throws {
        if !initialized {
            guard inflateInit_(&stream, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK else {
                throw RDError.malformed("zlib init")
            }
            initialized = true
        }
        try input.withUnsafeBytes { (inBuf: UnsafeRawBufferPointer) in
            guard let base = inBuf.baseAddress else { return }
            stream.next_in = UnsafeMutablePointer(mutating: base.assumingMemoryBound(to: Bytef.self))
            stream.avail_in = uInt(inBuf.count)
            defer { stream.next_in = nil; stream.next_out = nil }
            repeat {
                let available = stream.avail_in
                let produced: Int = try out.withUnsafeMutableBufferPointer { o in
                    stream.next_out = o.baseAddress
                    stream.avail_out = uInt(o.count)
                    let ret = CZlib.inflate(&stream, Z_SYNC_FLUSH)
                    if ret != Z_OK && ret != Z_STREAM_END && ret != Z_BUF_ERROR {
                        throw RDError.malformed("zlib inflate \(ret)")
                    }
                    return o.count - Int(stream.avail_out)
                }
                if produced > 0 {
                    try out.withUnsafeBytes { try consume(UnsafeRawBufferPointer(rebasing: $0[..<produced])) }
                } else if stream.avail_in != 0 && available == stream.avail_in {
                    throw RDError.malformed("zlib made no progress")
                }
                if produced == 0 && stream.avail_in == 0 { break }
            } while stream.avail_in > 0 || stream.avail_out == 0
        }
    }
}

// MARK: - Buffered async reader

final class StreamReader {
    private let connection: NWConnection
    private var buffer = Data()
    private var pos = 0
    var unreadBytes: Int { buffer.count - pos }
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
            if buffer.isEmpty { buffer = chunk } else { buffer.append(chunk) }
        }
    }

    /// A compressed tile can cross packet boundaries. Consume available bytes
    /// without waiting for a whole rectangle or making a copy of the input.
    func chunk(upTo limit: Int) async throws -> Data {
        // Avoid replaying an incomplete tile on each tiny TCP segment.
        try await fill(min(8192, limit))
        let n = min(buffer.count - pos, limit)
        let start = buffer.startIndex + pos
        pos += n
        return buffer[start..<(start + n)]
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

    func pixel(_ format: RFBPixelFormat) async throws -> UInt32 {
        try await fill(format.pixelBytes)
        let v = buffer.withUnsafeBytes { format.color($0.bindMemory(to: UInt8.self).baseAddress! + pos) }
        pos += format.pixelBytes
        return v
    }
}
