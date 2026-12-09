import XCTest
import Network
import CryptoKit
@testable import RDKit

final class FramingTests: XCTestCase {
    func testRoundTripAcrossChunks() throws {
        let bodies = [Data("hello".utf8), Data(), Data(repeating: 7, count: 70_000)]
        let stream = bodies.map(Framing.frame).reduce(Data(), +)
        var reader = FrameReader()
        var out: [Data] = []
        var i = stream.startIndex
        while i < stream.endIndex {
            let j = min(i + 333, stream.endIndex)
            reader.append(stream.subdata(in: i..<j))
            while let b = try reader.next() { out.append(b) }
            i = j
        }
        XCTAssertEqual(out, bodies)
    }

    func testRejectsOversize() {
        var reader = FrameReader(maxSize: 10)
        reader.append(Framing.frame(Data(count: 11)))
        XCTAssertThrowsError(try reader.next())
    }
}

final class CryptoTests: XCTestCase {
    func testSealedChannelRoundTripAndOrdering() throws {
        let k1 = SymmetricKey(size: .bits256), k2 = SymmetricKey(size: .bits256)
        var a = SealedChannel(sendKey: k1, recvKey: k2)
        var b = SealedChannel(sendKey: k2, recvKey: k1)
        for n in 0..<5 {
            let msg = Data("msg \(n)".utf8)
            XCTAssertEqual(try b.open(try a.seal(msg)), msg)
            XCTAssertEqual(try a.open(try b.seal(msg)), msg)
        }
        // Replay fails (counter advanced)
        let s = try a.seal(Data("x".utf8))
        _ = try b.open(s)
        XCTAssertThrowsError(try b.open(s))
    }

    func testKeyDerivationAgreesOnlyWithSameSecret() throws {
        let c = Curve25519.KeyAgreement.PrivateKey(), h = Curve25519.KeyAgreement.PrivateKey()
        let ch = Data("c".utf8), hh = Data("h".utf8)
        let secret = PairingSecret.randomSecret()
        let kc = try SessionKeys.derive(privateKey: c, peerPublicKey: h.publicKey.rawRepresentation, authSecret: secret, clientHello: ch, hostHello: hh)
        let kh = try SessionKeys.derive(privateKey: h, peerPublicKey: c.publicKey.rawRepresentation, authSecret: secret, clientHello: ch, hostHello: hh)
        XCTAssertEqual(kc.clientToHost, kh.clientToHost)
        XCTAssertEqual(kc.hostToClient, kh.hostToClient)
        let bad = try SessionKeys.derive(privateKey: h, peerPublicKey: c.publicKey.rawRepresentation, authSecret: PairingSecret.randomSecret(), clientHello: ch, hostHello: hh)
        XCTAssertNotEqual(kc.clientToHost, bad.clientToHost)
    }

    func testPairingCodeNormalization() {
        XCTAssertEqual(PairingSecret.fromCode("123 456"), PairingSecret.fromCode("123456"))
        XCTAssertEqual(PairingSecret.randomCode().count, 6)
    }
}

final class MessageTests: XCTestCase {
    func testControlMessageCodable() throws {
        let msgs: [ControlMessage] = [
            .input(.button(.right, down: true, clickCount: 2, modifiers: [.command, .shift])),
            .input(.text("héllo 👋")),
            .startStream(.balanced),
            .ping(42),
        ]
        let enc = JSONEncoder(); enc.outputFormatting = .sortedKeys
        for m in msgs {
            let d = try enc.encode(m)
            let back = try JSONDecoder().decode(ControlMessage.self, from: d)
            XCTAssertEqual(try enc.encode(back), d)
        }
    }

    func testVideoFrameCodec() throws {
        let f = VideoFrame(codec: .h264, isKeyframe: true, generation: 7, ptsMicros: 123_456_789, parameterSets: [Data([0x67, 1, 2]), Data([0x68, 3])], data: Data(repeating: 9, count: 1000))
        let back = try VideoFrame.decode(f.encoded())
        XCTAssertEqual(back.codec, .h264)
        XCTAssertTrue(back.isKeyframe)
        XCTAssertEqual(back.generation, 7)
        XCTAssertEqual(back.ptsMicros, 123_456_789)
        XCTAssertEqual(back.parameterSets, f.parameterSets)
        XCTAssertEqual(back.data, f.data)
    }

    func testHIDMapping() {
        XCTAssertEqual(MacKey.fromHIDUsage(0x04), MacKey.a)
        XCTAssertEqual(MacKey.fromHIDUsage(0x10), MacKey.m)
        XCTAssertEqual(MacKey.fromHIDUsage(0x1D), MacKey.z)
        XCTAssertEqual(MacKey.fromHIDUsage(0x27), MacKey.zero)
        XCTAssertEqual(MacKey.fromHIDUsage(0x52), MacKey.upArrow)
        XCTAssertEqual(MacKey.fromHIDUsage(0xE3), MacKey.command)
    }

    func testTailscaleDetection() {
        XCTAssertTrue(NetworkInterfaces.isTailscale("100.101.5.6"))
        XCTAssertFalse(NetworkInterfaces.isTailscale("100.20.5.6"))
        XCTAssertFalse(NetworkInterfaces.isTailscale("192.168.1.2"))
    }
}

final class LoopbackTests: XCTestCase {
    var listener: NWListener!
    var hostConns: [RDConnection] = []

    func startHost(secret: Data, onControl: @escaping (RDConnection, ControlMessage) -> Void = { _, _ in }) throws -> UInt16 {
        listener = try NWListener(using: RDConnection.tcpParameters(), on: .any)
        let ready = expectation(description: "listener ready")
        let q = DispatchQueue(label: "test.host")
        listener.stateUpdateHandler = { if case .ready = $0 { ready.fulfill() } }
        listener.newConnectionHandler = { [weak self] nw in
            let c = RDConnection(connection: nw, role: .host(name: "TestHost", hostID: "H1", secretFor: { hello in
                hello.mode == .session ? .success(secret) : .failure(.remote("pairing closed"))
            }), queue: q)
            c.onControl = { [weak c] m in if let c { onControl(c, m) } }
            self?.hostConns.append(c)
            c.start()
        }
        listener.start(queue: q)
        wait(for: [ready], timeout: 5)
        return listener.port!.rawValue
    }

    override func tearDown() {
        listener?.cancel()
        hostConns.forEach { $0.close() }
    }

    func testEstablishAndExchange() throws {
        let secret = PairingSecret.randomSecret()
        let port = try startHost(secret: secret) { conn, msg in
            if case .ping(let n) = msg {
                conn.send(.pong(n))
                conn.sendVideo(VideoFrame(codec: .h264, isKeyframe: false, generation: 1, ptsMicros: 5, parameterSets: [], data: Data(repeating: 1, count: 200_000)))
            }
        }
        let established = expectation(description: "established")
        let pong = expectation(description: "pong")
        let video = expectation(description: "video")
        let nw = NWConnection(to: .host("127.0.0.1", port: port), using: RDConnection.tcpParameters())
        let client = RDConnection(connection: nw, role: .client(mode: .session, authSecret: secret, name: "TestClient", deviceID: "C1"))
        client.onEstablished = { hello in
            XCTAssertEqual(hello.name, "TestHost")
            established.fulfill()
            client.send(.ping(99))
        }
        client.onControl = { if case .pong(99) = $0 { pong.fulfill() } }
        client.onVideo = { f in XCTAssertEqual(f.data.count, 200_000); video.fulfill() }
        client.start()
        wait(for: [established, pong, video], timeout: 5)
        client.close()
    }

    func testWrongSecretFails() throws {
        let port = try startHost(secret: PairingSecret.randomSecret())
        let closed = expectation(description: "closed")
        let nw = NWConnection(to: .host("127.0.0.1", port: port), using: RDConnection.tcpParameters())
        let client = RDConnection(connection: nw, role: .client(mode: .session, authSecret: PairingSecret.randomSecret(), name: "Bad", deviceID: "C2"))
        client.onEstablished = { _ in XCTFail("should not establish") }
        client.onClose = { err in
            XCTAssertEqual(err as? RDError, .authFailed)
            closed.fulfill()
        }
        client.start()
        wait(for: [closed], timeout: 5)
    }

    func testRejectedModeReportsError() throws {
        let port = try startHost(secret: PairingSecret.randomSecret())
        let closed = expectation(description: "closed")
        let nw = NWConnection(to: .host("127.0.0.1", port: port), using: RDConnection.tcpParameters())
        let client = RDConnection(connection: nw, role: .client(mode: .pair, authSecret: PairingSecret.fromCode("000000"), name: "P", deviceID: "C3"))
        client.onClose = { err in
            XCTAssertEqual(err as? RDError, .remote("pairing closed"))
            closed.fulfill()
        }
        client.start()
        wait(for: [closed], timeout: 5)
    }

    func testConnectorPicksWorkingEndpoint() throws {
        let port = try startHost(secret: PairingSecret.randomSecret())
        let done = expectation(description: "connected")
        let connector = Connector(queue: DispatchQueue(label: "test.connector"))
        connector.connect(to: [.host("127.0.0.1", port: 1), .host("127.0.0.1", port: port)], timeout: 5) { result in
            if case .success(let c) = result {
                XCTAssertEqual("\(c.endpoint)", "127.0.0.1:\(port)")
                c.cancel()
                done.fulfill()
            } else { XCTFail("\(result)") }
        }
        wait(for: [done], timeout: 6)
    }
}
