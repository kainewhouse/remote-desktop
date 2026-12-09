import Foundation
import CryptoKit

public enum HandshakeMode: String, Codable, Sendable {
    case pair
    case session
}

public struct HelloMessage: Codable, Sendable {
    public var v: Int
    public var mode: HandshakeMode?      // client only
    public var ephemeralKey: Data
    public var nonce: Data
    public var name: String
    public var id: String                // deviceID (client) or hostID (host)
    public var error: String?            // host may send {error} instead

    public init(v: Int = RDConstants.protocolVersion, mode: HandshakeMode?, ephemeralKey: Data, nonce: Data, name: String, id: String, error: String? = nil) {
        self.v = v; self.mode = mode; self.ephemeralKey = ephemeralKey; self.nonce = nonce
        self.name = name; self.id = id; self.error = error
    }
}

public enum PairingSecret {
    /// Low-entropy pairing code → auth secret.
    public static func fromCode(_ code: String) -> Data {
        let normalized = code.filter(\.isNumber)
        return Data(SHA256.hash(data: Data(("rd-pair:" + normalized).utf8)))
    }

    public static func randomSecret() -> Data {
        SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
    }

    public static func randomCode() -> String {
        String(format: "%06d", Int.random(in: 0..<1_000_000))
    }
}

/// Derives the per-direction keys from the ECDH result, auth secret, and transcript.
public struct SessionKeys: Sendable {
    public let clientToHost: SymmetricKey
    public let hostToClient: SymmetricKey

    public static func derive(privateKey: Curve25519.KeyAgreement.PrivateKey,
                              peerPublicKey: Data,
                              authSecret: Data,
                              clientHello: Data,
                              hostHello: Data) throws -> SessionKeys {
        let peer = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: peerPublicKey)
        let shared = try privateKey.sharedSecretFromKeyAgreement(with: peer)
        var info = Data("rd1".utf8)
        info.append(contentsOf: SHA256.hash(data: clientHello + hostHello))
        let okm = shared.hkdfDerivedSymmetricKey(using: SHA256.self, salt: authSecret, sharedInfo: info, outputByteCount: 64)
        let bytes = okm.withUnsafeBytes { Data($0) }
        return SessionKeys(clientToHost: SymmetricKey(data: bytes.prefix(32)),
                           hostToClient: SymmetricKey(data: bytes.suffix(32)))
    }
}

/// ChaCha20-Poly1305 with implicit counter nonces (TCP guarantees order).
public struct SealedChannel: Sendable {
    private let sendKey: SymmetricKey
    private let recvKey: SymmetricKey
    private var sendCounter: UInt64 = 0
    private var recvCounter: UInt64 = 0

    public init(sendKey: SymmetricKey, recvKey: SymmetricKey) {
        self.sendKey = sendKey
        self.recvKey = recvKey
    }

    private static func nonce(_ counter: UInt64) -> ChaChaPoly.Nonce {
        var bytes = Data(repeating: 0, count: 4)
        bytes.appendBE(counter)
        return try! ChaChaPoly.Nonce(data: bytes)
    }

    public mutating func seal(_ plaintext: Data) throws -> Data {
        let box = try ChaChaPoly.seal(plaintext, using: sendKey, nonce: Self.nonce(sendCounter))
        sendCounter += 1
        return box.ciphertext + box.tag
    }

    public mutating func open(_ sealed: Data) throws -> Data {
        guard sealed.count >= 16 else { throw RDError.decryptFailed }
        let ct = sealed.prefix(sealed.count - 16)
        let tag = sealed.suffix(16)
        do {
            let box = try ChaChaPoly.SealedBox(nonce: Self.nonce(recvCounter), ciphertext: ct, tag: tag)
            let pt = try ChaChaPoly.open(box, using: recvKey)
            recvCounter += 1
            return pt
        } catch {
            throw RDError.decryptFailed
        }
    }
}
