import XCTest
import Network
import os
import CZlib
@testable import RDKit

private final class ProgressiveServer {
    let listener: NWListener
    let queue = DispatchQueue(label: "progressive.rfb.server")
    var connection: NWConnection?
    var afterHandshake: ((NWConnection, StreamReader) async throws -> Void)?
    init() throws {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters)
    }
    func start() async throws -> UInt16 {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let started = OSAllocatedUnfairLock(initialState: false)
            listener.stateUpdateHandler = { state in
                started.withLock { done in
                    guard !done else { return }
                    if case .ready = state { done = true; continuation.resume() }
                    if case .failed(let error) = state { done = true; continuation.resume(throwing: error) }
                }
            }
            listener.newConnectionHandler = { [weak self] c in
                guard let self else { return }
                connection = c
                c.start(queue: queue)
                Task {
                    do { try await self.serve(c) }
                    catch { XCTFail("Mock RFB server: \(error)"); c.cancel() }
                }
            }
            listener.start(queue: queue)
        }
        return listener.port!.rawValue
    }
    func send(_ c: NWConnection, _ data: Data) { c.send(content: data, completion: .contentProcessed { _ in }) }
    func serve(_ c: NWConnection) async throws {
        let r = StreamReader(connection: c) { _ in }
        send(c, Data("RFB 003.008\n".utf8)); _ = try await r.bytes(12)
        send(c, Data([1, 1])); _ = try await r.u8()
        send(c, Data([0, 0, 0, 0])); _ = try await r.u8()
        var initMessage = Data(); initMessage.appendBE(UInt16(256)); initMessage.appendBE(UInt16(256))
        initMessage.append(contentsOf: [32, 24, 0, 1, 0, 255, 0, 255, 0, 255, 16, 8, 0, 0, 0, 0])
        initMessage.appendBE(UInt32(4)); initMessage.append(Data("Mock".utf8)); send(c, initMessage)
        let format = try await r.bytes(20)
        _ = try await r.bytes(2); let n = Int(try await r.u16()); _ = try await r.bytes(4 * n)
        _ = try await r.bytes(10)
        if let afterHandshake {
            try await afterHandshake(c, r)
            return
        }
        if format[4] == 16 {
            XCTAssertEqual(Array(format), [0,0,0,0,16,16,0,1,0,31,0,63,0,31,11,5,0,0,0,0])
            var update = Data([0, 0, 0, 5])
            func rect(_ x: UInt16, _ y: UInt16, _ w: UInt16, _ h: UInt16, _ encoding: Int32, _ payload: [UInt8]) {
                for n in [x, y, w, h] { update.appendBE(n) }
                update.appendBE(UInt32(bitPattern: encoding))
                update.append(contentsOf: payload)
            }
            // Raw red, green. Hextile blue background, white subrect. Copy and cursor.
            rect(0, 0, 2, 1, 0, [0,248,224,7])
            rect(0, 1, 2, 1, 5, [26,31,0,1,255,255,0x10,0])
            rect(0, 2, 2, 1, 1, [0,0,0,1])
            rect(0, 0, 1, 1, -239, [0,248,128])
            rect(0, 3, 2, 1, 5, [14,0,0,224,7,1,0,0])
            send(c, update)
            let next = try await r.bytes(10)
            XCTAssertEqual(Array(next.prefix(2)), [3, 1])
            send(c, Data([0,0,0,0]))
            return
        }
        // Incompressible deterministic raw tiles, each pixel BGR. The last pixel has a known value.
        var raw = Data(); var seed: UInt32 = 42
        for _ in 0..<16 {
            raw.append(0)
            for _ in 0..<(64 * 64) {
                for _ in 0..<3 { seed = 1664525 &* seed &+ 1013904223; raw.append(UInt8(truncatingIfNeeded: seed >> 24)) }
            }
        }
        var z = z_stream(); deflateInit_(&z, Z_DEFAULT_COMPRESSION, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size))
        var input = [UInt8](raw); var output = [UInt8](repeating: 0, count: raw.count + 1024)
        let length = input.withUnsafeMutableBufferPointer { i in output.withUnsafeMutableBufferPointer { o -> Int in
            z.next_in = i.baseAddress; z.avail_in = uInt(i.count); z.next_out = o.baseAddress; z.avail_out = uInt(o.count)
            XCTAssertEqual(deflate(&z, Z_SYNC_FLUSH), Z_OK); return o.count - Int(z.avail_out)
        }}
        deflateEnd(&z)
        let compressed = Data(output.prefix(length)); let split = length / 2
        XCTAssertGreaterThan(split, 65_536)
        var update = Data([0, 0]); update.appendBE(UInt16(1))
        update.appendBE(UInt16(0)); update.appendBE(UInt16(0)); update.appendBE(UInt16(256)); update.appendBE(UInt16(256)); update.appendBE(UInt32(16)); update.appendBE(UInt32(length))
        update.append(compressed.prefix(split)); send(c, update)
        try await Task.sleep(nanoseconds: 200_000_000)
        send(c, Data(compressed.dropFirst(split)))
    }
    func stop() { connection?.cancel(); listener.cancel() }
}

final class ProgressiveRFBTests: XCTestCase {
    func testClickAndKeyPrecedeNextScreenRequestDuringStalledUpdate() async throws {
        let server = try ProgressiveServer()
        let received = expectation(description: "key arrives before server releases the next rectangle")
        let completed = expectation(description: "screen update after key input")
        let sentAt = OSAllocatedUnfairLock<UInt64?>(initialState: nil)
        server.afterHandshake = { [weak server] c, reader in
            guard let server else { return }
            // Withhold the second rectangle until we see the complete soft-key
            // press/release. A client which blocks input on the redraw will time out.
            let pixel: [UInt8] = [0,0,0,0,0,1,0,1,0,0,0,0,0x11,0x22,0x33,0]
            server.send(c, Data([0,0,0,2] + pixel))
            // An early incremental request would consume the server's next turn.
            let click = try await reader.bytes(12)
            XCTAssertEqual(Array(click), [5,1,0,64,0,128, 5,0,0,64,0,128])
            let key = try await reader.bytes(16)
            let end = DispatchTime.now().uptimeNanoseconds
            if let start = sentAt.withLock({ $0 }) {
                print("Loopback key delivery during withheld screen update: \(Double(end - start) / 1e6) ms")
            }
            XCTAssertEqual(Array(key), [4,1,0,0,0,0,0,97, 4,0,0,0,0,0,0,97])
            received.fulfill()
            try await Task.sleep(nanoseconds: 100_000_000)
            server.send(c, Data(pixel))
            let next = try await reader.bytes(10)
            XCTAssertEqual(Array(next.prefix(2)), [3,1])
            // This is the first new framebuffer response after the key.
            server.send(c, Data([0,0,0,1] + pixel))
            let following = try await reader.bytes(10)
            XCTAssertEqual(Array(following.prefix(2)), [3,1])
            completed.fulfill()
        }
        let port = try await server.start()
        defer { server.stop() }
        let connection = NWConnection(to: .host("127.0.0.1", port: port), using: RDConnection.tcpParameters())
        let client = RFBClient(connection: connection)
        defer { client.close() }
        let input = VNCInputTranslator(width: 256, height: 256, write: client.sendInput)
        client.onProgress = {
            sentAt.withLock { $0 = DispatchTime.now().uptimeNanoseconds }
            input.click(.left, at: CGPoint(x: 0.25, y: 0.5), modifiers: [])
            input.handle(.text("a"))
        }
        let decoded = expectation(description: "next update decoded")
        decoded.expectedFulfillmentCount = 2
        client.onUpdate = { decoded.fulfill() }
        _ = try await client.connect(username: "", password: "")
        await fulfillment(of: [received, completed, decoded], timeout: 5)
        client.onProgress = nil
        XCTAssertNotNil(client.lastInputWriteMS)
        XCTAssertGreaterThan(try XCTUnwrap(client.lastInputUpdateMS), 80)
    }

    func testAnimatedScreenLeavesAnInputWindowAndResumesRefreshing() async throws {
        let server = try ProgressiveServer()
        let complete = expectation(description: "normal updates resume after heavy transfers")
        server.afterHandshake = { [weak server] connection, reader in
            guard let server else { return }
            // Repaint the mock screen twice per message, transferring over 512 KiB.
            var body = Data()
            for _ in 0..<2 {
                body.append(contentsOf: [0,0,0,0,1,0,1,0,0,0,0,0])
                body.append(Data(repeating: 42, count: 256 * 256 * 4))
            }
            for index in 1...2 {
                server.send(connection, Data([0,0,0,2]))
                try await Task.sleep(nanoseconds: 160_000_000)
                server.send(connection, body)
                if index == 2 {
                    // A key sent after decoding must still beat the next request.
                    let key = try await reader.bytes(16)
                    XCTAssertEqual(Array(key), [4,1,0,0,0,0,0,97, 4,0,0,0,0,0,0,97])
                }
                let next = try await reader.bytes(10)
                XCTAssertEqual(Array(next.prefix(2)), [3,1])
            }
            server.send(connection, Data([0,0,0,0]))
            let normal = try await reader.bytes(10)
            XCTAssertEqual(Array(normal.prefix(2)), [3,1])
            complete.fulfill()
        }
        let port = try await server.start()
        defer { server.stop() }
        let connection = NWConnection(to: .host("127.0.0.1", port: port), using: RDConnection.tcpParameters())
        let client = RFBClient(connection: connection, paceLargeUpdates: true)
        defer { client.close() }
        let input = VNCInputTranslator(width: 256, height: 256, write: client.sendInput)
        client.onUpdate = { [weak client] in
            if client?.updatesReceived == 2 { input.handle(.text("a")) }
        }
        defer { client.onUpdate = nil }
        _ = try await client.connect(username: "", password: "")
        await fulfillment(of: [complete], timeout: 5)
    }

    func testProgressBeforeCompleteZRLEUpdate() async throws {
        let server = try ProgressiveServer(); let port = try await server.start(); defer { server.stop() }
        let client = RFBClient(connection: NWConnection(to: .host("127.0.0.1", port: port), using: .tcp))
        defer { client.close() }
        let partial = expectation(description: "partial tiles"); let complete = expectation(description: "full update")
        let lock = NSLock(); var first: UInt64?; var finish: UInt64?; let start = DispatchTime.now().uptimeNanoseconds
        client.onProgress = {
            lock.lock(); if first == nil { first = DispatchTime.now().uptimeNanoseconds; partial.fulfill() }; lock.unlock()
        }
        client.onUpdate = { lock.lock(); finish = DispatchTime.now().uptimeNanoseconds; lock.unlock(); complete.fulfill() }
        _ = try await client.connect(username: "", password: "")
        await fulfillment(of: [partial, complete], timeout: 5, enforceOrder: true)
        let (a, b) = lock.withLock { (first, finish) }
        if let a, let b {
            print("ZRLE first partial: \(Double(a - start) / 1_000_000) ms; complete: \(Double(b - start) / 1_000_000) ms")
            XCTAssertLessThan(a, b)
            XCTAssertGreaterThan(b - a, 50_000_000, "Expected tiles before the server sent the delayed half")
        }
        var seed: UInt32 = 42; var bytes = [UInt8]()
        for _ in 0..<(256 * 256 * 3) { seed = 1664525 &* seed &+ 1013904223; bytes.append(UInt8(truncatingIfNeeded: seed >> 24)) }
        let last = bytes.suffix(3); let expected = UInt32(last[last.startIndex]) | UInt32(last[last.startIndex + 1]) << 8 | UInt32(last[last.startIndex + 2]) << 16
        let fb = client.framebuffer
        XCTAssertEqual(fb.withLock { fb.pixels![256 * 256 - 1] & 0xffffff }, expected)
    }

    func testReducedColorWireFormatAndIncrementalRequest() async throws {
        let server = try ProgressiveServer()
        let port = try await server.start()
        defer { server.stop() }
        let client = RFBClient(connection: NWConnection(to: .host("127.0.0.1", port: port), using: .tcp),
                               pixelFormat: .rgb565)
        defer { client.close() }
        let cursor = expectation(description: "Cursor")
        let updates = expectation(description: "Full and incremental")
        updates.expectedFulfillmentCount = 2
        client.onCursor = {
            XCTAssertEqual($0.image?.width, 1)
            cursor.fulfill()
        }
        client.onUpdate = { updates.fulfill() }
        _ = try await client.connect(username: "", password: "")
        await fulfillment(of: [cursor, updates], timeout: 5)
        let fb = client.framebuffer
        let pixels = fb.withLock { [0,1,256,257,512,513,768,769].map { fb.pixels![$0] } }
        XCTAssertEqual(pixels, [0xff0000, 0x00ff00, 0x0000ff, 0xffffff, 0x0000ff, 0xffffff, 0x00ff00, 0])
    }

    func testFragmentedReducedColorTiles() throws {
        let red: UInt32 = 0xff0000, green: UInt32 = 0x00ff00
        let cases: [([UInt8], [UInt32])] = [
            ([0, 0,248, 224,7], [red, green]),
            ([1, 0,248], [red, red]),
            ([2, 0,248, 224,7, 0x40], [red, green]),
            ([128, 224,7, 1], [green, green]),
            ([130, 0,248, 224,7, 0x81, 1], [green, green])
        ]
        for (payload, expected) in cases {
            let fb = Framebuffer()
            fb.resize(width: 2, height: 1)
            let decoder = ZRLEDecoder(x: 0, y: 0, w: 2, h: 1, into: fb, format: .rgb565)
            for byte in payload.dropLast() {
                try withUnsafeBytes(of: byte) { try decoder.append($0) }
                XCTAssertEqual(decoder.tilesDecoded, 0)
            }
            XCTAssertThrowsError(try decoder.finish())
            try withUnsafeBytes(of: payload.last!) { try decoder.append($0) }
            try decoder.finish()
            XCTAssertEqual(fb.withLock { [fb.pixels![0], fb.pixels![1]] }, expected)
        }
    }
}
