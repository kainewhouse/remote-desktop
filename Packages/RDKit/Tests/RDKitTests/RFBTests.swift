import XCTest
import Network
import CommonCrypto
import CryptoKit
import CZlib
@testable import RDKit

let oakley2 = Data(hex: "FFFFFFFFFFFFFFFFC90FDAA22168C234C4C6628B80DC1CD129024E088A67CC74020BBEA63B139B22514A08798E3404DDEF9519B3CD3A431B302B0A6DF25F14374FE1356D6D51C245E485B576625E7EC6F44C42E9A637ED6B0BFF5CB6F406B7EDEE386BFB5A899FA5AE9F24117C4B1FE649286651ECE65381FFFFFFFFFFFFFFFF")

extension Data {
    init(hex: String) {
        var d = Data()
        var it = hex.makeIterator()
        while let a = it.next(), let b = it.next() { d.append(UInt8(String([a, b]), radix: 16)!) }
        self = d
    }
    var hex: String { map { String(format: "%02x", $0) }.joined() }
}

final class BigNumTests: XCTestCase {
    func testModPowMatchesPython() {
        let x = Data(hex: String(repeating: "1234567890ABCDEF", count: 16))
        let y = Data(hex: String(repeating: "FEDCBA0987654321", count: 15))
        XCTAssertEqual(ModArith.modPow(base: Data([2]), exponent: x, modulus: oakley2).hex,
                       "779252ad02ec9bf5f49437c89a6018113aec1cc48ee1f4c36c166c13e829d54fdb1814858eacad25f1707702454b72cf9cb7038e12ca28a49d0a8be48b883c25241b2c90695326a70baf8be54ae41a4f7c5a7c403e7040d3506b2cef6871d45fd576a6ab548f973273b6fe7cf4fbeaeca66db684c36c96de951b2a7ab0046f63")
        XCTAssertEqual(ModArith.modPow(base: y, exponent: x, modulus: oakley2).hex,
                       "791cab0d33406b389d309404d92f19419ab872701e6635616824a8599cbb0faf34ac7e0ca2721b3a01032dd18578116d518b08387d50d91eb4873723b6a3c452debb6b8adc969ee4857c7177c7be8b50adc0f0d930bdd262e881d0a2b0293aaedb44f9685ddc1bc10d21e4ff435728110d9e9aba5e14f3d017a019e05d98b8e9")
        // 3^65537 mod 1000003 = 0x76d5e
        XCTAssertEqual(ModArith.modPow(base: Data([3]), exponent: Data([1, 0, 1]), modulus: Data([0x0F, 0x42, 0x43])).hex, "076d5e")
    }

    func testCredentialEncryptionRoundTrip() throws {
        let key = Data((0..<16).map { UInt8($0) })
        let ct = try ARDAuth.encryptCredentials(username: "kai", password: "hunter2", key: key)
        XCTAssertEqual(ct.count, 128)
        let pt = try ARDAuth.aesECB(ct, key: key, operation: CCOperation(kCCDecrypt))
        XCTAssertEqual(String(cString: Array(pt.prefix(64)) + [0]), "kai")
        XCTAssertEqual(String(cString: Array(pt.suffix(64)) + [0]), "hunter2")
    }
}

final class ZRLETests: XCTestCase {
    func testPackedPaletteAndRLE() throws {
        let fb = Framebuffer()
        fb.resize(width: 8, height: 2)
        var d = Data()
        // Tile 1 (rect 0,0 4x2): packed palette, 2 colours, 1 bit/pixel
        d.append(2); d.append(contentsOf: [0x01, 0, 0, 0x02, 0, 0])
        d.append(0b1010_0000); d.append(0b0101_0000)
        try ZRLEDecoder.decode(d, x: 0, y: 0, w: 4, h: 2, into: fb)
        // Plain RLE rect 4,0 4x2: colour A x3, colour B x5
        var r = Data([128])
        r.append(contentsOf: [0xAA, 0, 0, 2]) // run 3
        r.append(contentsOf: [0xBB, 0, 0, 4]) // run 5
        try ZRLEDecoder.decode(r, x: 4, y: 0, w: 4, h: 2, into: fb)
        let px = fb.withLock { Array(UnsafeBufferPointer(start: fb.pixels, count: 16)) }
        XCTAssertEqual(Array(px[0..<4]), [2, 1, 2, 1])
        XCTAssertEqual(Array(px[8..<12]), [1, 2, 1, 2])
        XCTAssertEqual(Array(px[4..<8]), [0xAA, 0xAA, 0xAA, 0xBB])
        XCTAssertEqual(Array(px[12..<16]), [0xBB, 0xBB, 0xBB, 0xBB])
    }
}

final class VNCInputTests: XCTestCase {
    func testTranslator() {
        var pointers: [(Int, Int, UInt8)] = []
        var keys: [(UInt32, Bool)] = []
        let t = VNCInputTranslator(width: 1000, height: 500, pointer: { pointers.append(($0, $1, $2)) }, key: { keys.append(($0, $1)) })
        t.handle(.pointerAbsolute(x: 0.5, y: 0.5))
        XCTAssertEqual(pointers.last!.0, 500); XCTAssertEqual(pointers.last!.1, 250)
        t.handle(.pointerRelative(dx: -10000, dy: 10))
        XCTAssertEqual(pointers.last!.0, 0); XCTAssertEqual(pointers.last!.1, 260)
        t.handle(.button(.right, down: true, clickCount: 1, modifiers: []))
        XCTAssertEqual(pointers.last!.2, 4)
        t.handle(.button(.right, down: false, clickCount: 1, modifiers: []))
        XCTAssertEqual(pointers.last!.2, 0)
        pointers.removeAll()
        t.handle(.scroll(dx: 0, dy: 50, phase: .changed))
        XCTAssertEqual(pointers.map(\.2), [8, 0, 8, 0])
        t.handle(.keyTap(code: MacKey.c, modifiers: .command))
        XCTAssertEqual(keys.map(\.0), [Keysym.superL, 0x63, 0x63, Keysym.superL])
        XCTAssertEqual(keys.map(\.1), [true, true, false, false])
        keys.removeAll()
        t.handle(.text("A€\n"))
        XCTAssertEqual(keys.filter(\.1).map(\.0), [0x41, 0x0100_20AC, Keysym.returnKey])
    }
}

/// Minimal Apple-style RFB server: type 30 auth, ServerInit, one ZRLE + one Raw rect.
final class MockRFBServer {
    let listener: NWListener
    let queue = DispatchQueue(label: "mock.rfb")
    var connections: [NWConnection] = []
    let username: String, password: String

    init(username: String, password: String) throws {
        self.username = username; self.password = password
        listener = try NWListener(using: .tcp, on: .any)
    }

    func start() async throws -> UInt16 {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            var done = false
            listener.stateUpdateHandler = { st in
                if case .ready = st, !done { done = true; cont.resume() }
                if case .failed(let e) = st, !done { done = true; cont.resume(throwing: e) }
            }
            listener.newConnectionHandler = { [weak self] c in
                guard let self else { return }
                self.connections.append(c)
                c.start(queue: self.queue)
                Task { try? await self.serve(c) }
            }
            listener.start(queue: queue)
        }
        return listener.port!.rawValue
    }

    func send(_ c: NWConnection, _ d: Data) { c.send(content: d, completion: .contentProcessed { _ in }) }

    func serve(_ c: NWConnection) async throws {
        let r = StreamReader(connection: c) { _ in }
        send(c, Data("RFB 003.889\n".utf8))
        _ = try await r.bytes(12)
        send(c, Data([1, 30]))
        _ = try await r.u8()
        var priv = Data(count: 128)
        priv.withUnsafeMutableBytes { _ = SecRandomCopyBytes(kSecRandomDefault, 128, $0.baseAddress!) }
        let pub = ModArith.modPow(base: Data([2]), exponent: priv, modulus: oakley2)
        var hello = Data([0, 2]); hello.appendBE(UInt16(128)); hello.append(oakley2); hello.append(pub)
        send(c, hello)
        let ct = try await r.bytes(128)
        let clientPub = try await r.bytes(128)
        let shared = ModArith.modPow(base: clientPub, exponent: priv, modulus: oakley2)
        let key = Data(Insecure.MD5.hash(data: shared))
        let pt = try ARDAuth.aesECB(ct, key: key, operation: CCOperation(kCCDecrypt))
        let user = String(cString: Array(pt.prefix(64)) + [0]), pass = String(cString: Array(pt.suffix(64)) + [0])
        guard user == username, pass == password else {
            var fail = Data(); fail.appendBE(UInt32(1)); let msg = Data("bad credentials".utf8); fail.appendBE(UInt32(msg.count)); fail.append(msg)
            send(c, fail)
            return
        }
        var ok = Data(); ok.appendBE(UInt32(0)); send(c, ok)
        _ = try await r.u8() // ClientInit
        var si = Data(); si.appendBE(UInt16(100)); si.appendBE(UInt16(80))
        si.append(Data([32, 24, 0, 1, 0, 255, 0, 255, 0, 255, 16, 8, 0, 0, 0, 0]))
        si.appendBE(UInt32(4)); si.append(Data("Mock".utf8))
        send(c, si)
        _ = try await r.bytes(20) // SetPixelFormat
        _ = try await r.bytes(2); let n = Int(try await r.u16()); _ = try await r.bytes(4 * n)
        _ = try await r.bytes(10) // FBUpdateRequest

        // ZRLE payload: 4 solid tiles of 0x112233
        var payload = Data()
        for _ in 0..<4 { payload.append(contentsOf: [1, 0x33, 0x22, 0x11]) }
        let compressed = deflateSync(payload)
        var upd = Data([0, 0]); upd.appendBE(UInt16(2))
        upd.appendBE(UInt16(0)); upd.appendBE(UInt16(0)); upd.appendBE(UInt16(100)); upd.appendBE(UInt16(80)); upd.appendBE(UInt32(16))
        upd.appendBE(UInt32(compressed.count)); upd.append(compressed)
        upd.appendBE(UInt16(10)); upd.appendBE(UInt16(10)); upd.appendBE(UInt16(2)); upd.appendBE(UInt16(2)); upd.appendBE(UInt32(0))
        for _ in 0..<4 { upd.append(contentsOf: [0xCC, 0xBB, 0xAA, 0x00]) }
        send(c, upd)
    }

    func deflateSync(_ input: Data) -> Data {
        var s = z_stream()
        deflateInit_(&s, Z_DEFAULT_COMPRESSION, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size))
        var out = [UInt8](repeating: 0, count: 4096)
        var inBytes = [UInt8](input)
        let produced: Int = inBytes.withUnsafeMutableBufferPointer { i in
            out.withUnsafeMutableBufferPointer { o in
                s.next_in = i.baseAddress; s.avail_in = uInt(i.count)
                s.next_out = o.baseAddress; s.avail_out = uInt(o.count)
                deflate(&s, Z_SYNC_FLUSH)
                return o.count - Int(s.avail_out)
            }
        }
        deflateEnd(&s)
        return Data(out[0..<produced])
    }

    func stop() { listener.cancel(); connections.forEach { $0.cancel() } }
}

final class RFBLoopbackTests: XCTestCase {
    func testLoginAndDecode() async throws {
        let server = try MockRFBServer(username: "kai", password: "s3cret")
        let port = try await server.start()
        defer { server.stop() }
        let client = RFBClient(connection: NWConnection(to: .host("127.0.0.1", port: port), using: .tcp))
        let updated = expectation(description: "update")
        client.onUpdate = { updated.fulfill() }
        let info = try await client.connect(username: "kai", password: "s3cret")
        XCTAssertEqual(info.name, "Mock")
        XCTAssertEqual(info.width, 100)
        await fulfillment(of: [updated], timeout: 5)
        let fb = client.framebuffer
        let (a, b, last) = fb.withLock { (fb.pixels![0] & 0xFFFFFF, fb.pixels![10 * 100 + 10] & 0xFFFFFF, fb.pixels![79 * 100 + 99] & 0xFFFFFF) }
        XCTAssertEqual(a, 0x112233)
        XCTAssertEqual(b, 0xAABBCC)
        XCTAssertEqual(last, 0x112233)
        XCTAssertNotNil(fb.makeImage())
        client.close()
    }

    func testWrongPassword() async throws {
        let server = try MockRFBServer(username: "kai", password: "s3cret")
        let port = try await server.start()
        defer { server.stop() }
        let client = RFBClient(connection: NWConnection(to: .host("127.0.0.1", port: port), using: .tcp))
        do {
            _ = try await client.connect(username: "kai", password: "nope")
            XCTFail("should fail")
        } catch let e as RDError {
            XCTAssertEqual(e, .remote("Login failed: bad credentials"))
        }
        client.close()
    }
}
