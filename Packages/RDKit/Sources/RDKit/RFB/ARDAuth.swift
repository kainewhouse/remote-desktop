import Foundation
import CryptoKit
import CommonCrypto

/// Apple Remote Desktop authentication (RFB security type 30): DH key agreement, then
/// AES-128-ECB(MD5(shared)) over 64-byte username + 64-byte password.
public enum ARDAuth {
    public static func response(generator: Data, prime: Data, serverPublicKey: Data,
                                username: String, password: String) throws -> Data {
        let keyLen = prime.count
        var priv = Data(count: keyLen)
        priv.withUnsafeMutableBytes { _ = SecRandomCopyBytes(kSecRandomDefault, keyLen, $0.baseAddress!) }
        let clientPub = ModArith.modPow(base: generator, exponent: priv, modulus: prime)
        let shared = ModArith.modPow(base: serverPublicKey, exponent: priv, modulus: prime)
        let key = Data(Insecure.MD5.hash(data: shared))
        let ciphertext = try encryptCredentials(username: username, password: password, key: key)
        return ciphertext + clientPub
    }

    static func credentialBlock(username: String, password: String) -> Data {
        var block = Data(count: 128)
        block.withUnsafeMutableBytes { _ = SecRandomCopyBytes(kSecRandomDefault, 128, $0.baseAddress!) }
        func put(_ s: String, at offset: Int) {
            let bytes = Array(s.utf8.prefix(63))
            block.replaceSubrange(offset..<(offset + bytes.count), with: bytes)
            block[offset + bytes.count] = 0
        }
        put(username, at: 0)
        put(password, at: 64)
        return block
    }

    static func encryptCredentials(username: String, password: String, key: Data) throws -> Data {
        try aesECB(credentialBlock(username: username, password: password), key: key, operation: CCOperation(kCCEncrypt))
    }

    static func aesECB(_ input: Data, key: Data, operation: CCOperation) throws -> Data {
        var out = Data(count: input.count + kCCBlockSizeAES128)
        var moved = 0
        let outCount = out.count
        let status = out.withUnsafeMutableBytes { o in
            input.withUnsafeBytes { i in
                key.withUnsafeBytes { k in
                    CCCrypt(operation, CCAlgorithm(kCCAlgorithmAES128), CCOptions(kCCOptionECBMode),
                            k.baseAddress, key.count, nil, i.baseAddress, input.count,
                            o.baseAddress, outCount, &moved)
                }
            }
        }
        guard status == kCCSuccess else { throw RDError.malformed("AES failed (\(status))") }
        return out.prefix(moved)
    }
}
