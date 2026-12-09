import Foundation
import Network
import CryptoKit

/// Encrypted, authenticated, framed connection used by host, client and CLI.
///
/// Wire: frame = u32 len + body; body[0] = 0 (plaintext hello JSON) | 1 (sealed).
/// Sealed plaintext: u8 PayloadType + payload. The first sealed message each way is an auth token.
public final class RDConnection: @unchecked Sendable {
    public enum Role {
        case client(mode: HandshakeMode, authSecret: Data, name: String, deviceID: String)
        /// `secretFor` returns the auth secret to use for the given client hello, or an error string to reject.
        case host(name: String, hostID: String, secretFor: (HelloMessage) -> Result<Data, RDError>)
    }

    public enum State { case idle, connecting, handshaking, established, closed }

    public let connection: NWConnection
    public let queue: DispatchQueue
    private let role: Role

    /// Called on `queue` once both sides proved key possession. Argument: peer hello.
    public var onEstablished: ((HelloMessage) -> Void)?
    public var onControl: ((ControlMessage) -> Void)?
    public var onVideo: ((VideoFrame) -> Void)?
    public var onClose: ((Error?) -> Void)?
    /// Host only: a client presented a wrong key (used for pairing attempt limiting).
    public var onAuthFailed: ((HelloMessage) -> Void)?

    public private(set) var state: State = .idle
    public private(set) var peerHello: HelloMessage?
    public var remoteDescription: String { "\(connection.endpoint)" }

    private var reader = FrameReader()
    private let ephemeral = Curve25519.KeyAgreement.PrivateKey()
    private var myHelloBytes: Data?
    private var channel: SealedChannel?
    private let sendLock = NSLock()
    private var _pendingBytes = 0
    private var handshakeTimer: DispatchWorkItem?

    private static let authToken = Data("rd-auth-v1".utf8)
    private static let authPayloadType: UInt8 = 0

    public init(connection: NWConnection, role: Role, queue: DispatchQueue = DispatchQueue(label: "rd.connection")) {
        self.connection = connection
        self.role = role
        self.queue = queue
    }

    public static func tcpParameters() -> NWParameters {
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        tcp.enableKeepalive = true
        tcp.keepaliveIdle = 10
        tcp.keepaliveInterval = 5
        tcp.keepaliveCount = 3
        tcp.connectionTimeout = 6
        let params = NWParameters(tls: nil, tcp: tcp)
        params.serviceClass = .interactiveVideo
        return params
    }

    /// Bytes handed to the network but not yet sent.
    public var pendingSendBytes: Int {
        sendLock.lock(); defer { sendLock.unlock() }
        return _pendingBytes
    }

    // MARK: Lifecycle

    public func start() {
        queue.async { [self] in
            guard state == .idle else { return }
            state = .connecting
            let timer = DispatchWorkItem { [weak self] in
                guard let self, self.state != .established, self.state != .closed else { return }
                self.fail(RDError.timeout)
            }
            handshakeTimer = timer
            queue.asyncAfter(deadline: .now() + 10, execute: timer)

            connection.stateUpdateHandler = { [weak self] st in self?.handleState(st) }
            switch connection.state {
            case .setup:
                connection.start(queue: queue)
            case .ready:
                handleState(.ready)
            default:
                break
            }
        }
    }

    public func close() {
        queue.async { [self] in finish(nil) }
    }

    private func handleState(_ st: NWConnection.State) {
        switch st {
        case .ready:
            guard state == .connecting else { return }
            state = .handshaking
            if case .client(let mode, _, let name, let deviceID) = role {
                sendHello(mode: mode, name: name, id: deviceID)
            }
            receiveLoop()
        case .failed(let err):
            fail(err)
        case .cancelled:
            finish(nil)
        case .waiting(let err):
            if state == .connecting { fail(err) }
        default:
            break
        }
    }

    private func fail(_ error: Error) { finish(error) }

    private func finish(_ error: Error?) {
        guard state != .closed else { return }
        state = .closed
        handshakeTimer?.cancel()
        connection.stateUpdateHandler = nil
        connection.cancel()
        let cb = onClose
        onClose = nil
        onControl = nil
        onVideo = nil
        onEstablished = nil
        cb?(error)
    }

    // MARK: Receive

    private func receiveLoop() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 512 * 1024) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            if let data, !data.isEmpty {
                self.reader.append(data)
                do {
                    while self.state != .closed, let body = try self.reader.next() {
                        try self.handle(body)
                    }
                } catch {
                    self.fail(error)
                    return
                }
            }
            if let error { self.fail(error); return }
            if isComplete { self.finish(RDError.closed); return }
            if self.state != .closed { self.receiveLoop() }
        }
    }

    private func handle(_ body: Data) throws {
        guard let kind = body.first else { throw RDError.malformed("empty body") }
        let rest = body.dropFirst()
        switch kind {
        case 0:
            try handleHello(Data(rest))
        case 1:
            guard channel != nil else { throw RDError.malformed("sealed before handshake") }
            let plain: Data
            do {
                plain = try channel!.open(Data(rest))
            } catch {
                if case .host = role, state == .handshaking, let hello = peerHello {
                    onAuthFailed?(hello)
                    sendPlainError("auth")
                    // Let the error flush before closing.
                    queue.asyncAfter(deadline: .now() + 0.3) { [weak self] in self?.fail(RDError.authFailed) }
                    channel = nil
                    return
                }
                throw state == .handshaking ? RDError.authFailed : error
            }
            try handleSealed(plain)
        default:
            throw RDError.malformed("unknown body kind \(kind)")
        }
    }

    private func handleHello(_ json: Data) throws {
        let hello = try JSONDecoder().decode(HelloMessage.self, from: json)
        if let err = hello.error {
            throw err == "auth" ? RDError.authFailed : RDError.remote(err)
        }
        guard state == .handshaking, peerHello == nil else { throw RDError.malformed("unexpected hello") }
        guard hello.v == RDConstants.protocolVersion else { throw RDError.versionMismatch(hello.v) }
        peerHello = hello

        switch role {
        case .client(_, let secret, _, _):
            guard let mine = myHelloBytes else { throw RDError.malformed("no client hello") }
            let keys = try SessionKeys.derive(privateKey: ephemeral, peerPublicKey: hello.ephemeralKey, authSecret: secret, clientHello: mine, hostHello: json)
            channel = SealedChannel(sendKey: keys.clientToHost, recvKey: keys.hostToClient)
            try sendSealed(type: Self.authPayloadType, payload: Self.authToken)

        case .host(let name, let hostID, let secretFor):
            switch secretFor(hello) {
            case .failure(let err):
                sendPlainError(err.errorDescription ?? "rejected")
                queue.asyncAfter(deadline: .now() + 0.3) { [weak self] in self?.fail(err) }
                return
            case .success(let secret):
                let myBytes = sendHello(mode: nil, name: name, id: hostID)
                let keys = try SessionKeys.derive(privateKey: ephemeral, peerPublicKey: hello.ephemeralKey, authSecret: secret, clientHello: json, hostHello: myBytes)
                channel = SealedChannel(sendKey: keys.hostToClient, recvKey: keys.clientToHost)
            }
        }
    }

    private func handleSealed(_ plain: Data) throws {
        guard let type = plain.first else { throw RDError.malformed("empty sealed") }
        let payload = Data(plain.dropFirst())
        if state == .handshaking {
            guard type == Self.authPayloadType, payload == Self.authToken else { throw RDError.authFailed }
            if case .host = role {
                try sendSealed(type: Self.authPayloadType, payload: Self.authToken)
            }
            state = .established
            handshakeTimer?.cancel()
            if let hello = peerHello { onEstablished?(hello) }
            return
        }
        switch PayloadType(rawValue: type) {
        case .control:
            let msg = try JSONDecoder().decode(ControlMessage.self, from: payload)
            onControl?(msg)
        case .video:
            let frame = try VideoFrame.decode(payload)
            onVideo?(frame)
        case .none:
            break // ignore unknown payloads for forward compat
        }
    }

    // MARK: Send

    @discardableResult
    private func sendHello(mode: HandshakeMode?, name: String, id: String) -> Data {
        var nonce = Data(count: 32)
        nonce.withUnsafeMutableBytes { _ = SecRandomCopyBytes(kSecRandomDefault, 32, $0.baseAddress!) }
        let hello = HelloMessage(mode: mode, ephemeralKey: ephemeral.publicKey.rawRepresentation, nonce: nonce, name: name, id: id)
        let json = (try? JSONEncoder().encode(hello)) ?? Data()
        myHelloBytes = json
        rawSend(Data([0]) + json)
        return json
    }

    private func sendPlainError(_ msg: String) {
        let hello = HelloMessage(mode: nil, ephemeralKey: Data(), nonce: Data(), name: "", id: "", error: msg)
        if let json = try? JSONEncoder().encode(hello) { rawSend(Data([0]) + json) }
    }

    private func sendSealed(type: UInt8, payload: Data, completion: (() -> Void)? = nil) throws {
        var plain = Data(capacity: payload.count + 1)
        plain.append(type)
        plain.append(payload)
        sendLock.lock()
        defer { sendLock.unlock() }
        guard channel != nil else { throw RDError.closed }
        let sealed = try channel!.seal(plain)
        let framed = Framing.frame(Data([1]) + sealed)
        _pendingBytes += framed.count
        let size = framed.count
        connection.send(content: framed, completion: .contentProcessed { [weak self] _ in
            guard let self else { return }
            self.sendLock.lock()
            self._pendingBytes -= size
            self.sendLock.unlock()
            completion?()
        })
    }

    private func rawSend(_ body: Data) {
        sendLock.lock()
        defer { sendLock.unlock() }
        connection.send(content: Framing.frame(body), completion: .contentProcessed { _ in })
    }

    /// Thread-safe. Silently ignored if not established.
    public func send(_ message: ControlMessage) {
        guard state == .established, let json = try? JSONEncoder().encode(message) else { return }
        try? sendSealed(type: PayloadType.control.rawValue, payload: json)
    }

    /// Thread-safe. Returns false (and does not send) if more than `maxPending` bytes are queued.
    @discardableResult
    public func sendVideo(_ frame: VideoFrame, maxPending: Int = 1_500_000) -> Bool {
        guard state == .established else { return false }
        if pendingSendBytes > maxPending { return false }
        do {
            try sendSealed(type: PayloadType.video.rawValue, payload: frame.encoded())
            return true
        } catch {
            return false
        }
    }
}
