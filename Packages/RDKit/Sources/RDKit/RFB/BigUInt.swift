import Foundation

/// Minimal unsigned big-integer modular exponentiation (Montgomery, CIOS) for the ARD Diffie-Hellman.
enum ModArith {
    /// Little-endian 32-bit limbs from big-endian bytes.
    static func limbs(_ bytes: Data, count: Int) -> [UInt32] {
        var out = [UInt32](repeating: 0, count: count)
        let b = [UInt8](bytes)
        for (i, byte) in b.reversed().enumerated() where i / 4 < count {
            out[i / 4] |= UInt32(byte) << (8 * UInt32(i % 4))
        }
        return out
    }

    /// Big-endian bytes, left-padded/truncated to `length`.
    static func bytes(_ limbs: [UInt32], length: Int) -> Data {
        var out = [UInt8](repeating: 0, count: length)
        for i in 0..<length {
            let limb = i / 4
            guard limb < limbs.count else { break }
            out[length - 1 - i] = UInt8(truncatingIfNeeded: limbs[limb] >> (8 * UInt32(i % 4)))
        }
        return Data(out)
    }

    static func compare(_ a: [UInt32], _ b: [UInt32]) -> Int {
        for i in stride(from: a.count - 1, through: 0, by: -1) {
            if a[i] != b[i] { return a[i] < b[i] ? -1 : 1 }
        }
        return 0
    }

    /// a -= b (same length), returns borrow.
    @discardableResult
    static func subtract(_ a: inout [UInt32], _ b: [UInt32]) -> UInt32 {
        var borrow: UInt64 = 0
        for i in 0..<a.count {
            let d = UInt64(a[i]) &- UInt64(b[i]) &- borrow
            a[i] = UInt32(truncatingIfNeeded: d)
            borrow = (d >> 63) & 1
        }
        return UInt32(borrow)
    }

    static func montMul(_ a: [UInt32], _ b: [UInt32], _ m: [UInt32], _ mInv: UInt32) -> [UInt32] {
        let n = m.count
        var t = [UInt32](repeating: 0, count: n + 2)
        for i in 0..<n {
            var carry: UInt64 = 0
            let ai = UInt64(a[i])
            for j in 0..<n {
                let s = UInt64(t[j]) + ai * UInt64(b[j]) + carry
                t[j] = UInt32(truncatingIfNeeded: s)
                carry = s >> 32
            }
            var s = UInt64(t[n]) + carry
            t[n] = UInt32(truncatingIfNeeded: s)
            t[n + 1] = UInt32(s >> 32)

            let mm = UInt64(t[0] &* mInv)
            s = UInt64(t[0]) + mm * UInt64(m[0])
            carry = s >> 32
            for j in 1..<n {
                s = UInt64(t[j]) + mm * UInt64(m[j]) + carry
                t[j - 1] = UInt32(truncatingIfNeeded: s)
                carry = s >> 32
            }
            s = UInt64(t[n]) + carry
            t[n - 1] = UInt32(truncatingIfNeeded: s)
            t[n] = t[n + 1] &+ UInt32(s >> 32)
        }
        var result = Array(t[0..<n])
        if t[n] != 0 || compare(result, m) >= 0 {
            subtract(&result, m)
        }
        return result
    }

    /// base^exp mod m. `m` must be odd. All big-endian byte strings; result has m's byte length.
    static func modPow(base: Data, exponent: Data, modulus: Data) -> Data {
        let n = (modulus.count + 3) / 4
        let m = limbs(modulus, count: n)
        precondition(m[0] & 1 == 1, "modulus must be odd")
        // -m^-1 mod 2^32 via Newton iteration.
        var inv: UInt32 = 1
        for _ in 0..<5 { inv = inv &* (2 &- m[0] &* inv) }
        let mInv = 0 &- inv

        // R^2 mod m by repeated doubling from 1.
        var r2 = [UInt32](repeating: 0, count: n)
        r2[0] = 1
        for _ in 0..<(64 * n) {
            var carry: UInt32 = 0
            for i in 0..<n {
                let v = r2[i]
                r2[i] = (v << 1) | carry
                carry = v >> 31
            }
            if carry != 0 || compare(r2, m) >= 0 { subtract(&r2, m) }
        }
        var one = [UInt32](repeating: 0, count: n)
        one[0] = 1

        let baseLimbs = limbs(base.suffix(4 * n), count: n)
        let b = montMul(baseLimbs, r2, m, mInv)
        var acc = montMul(one, r2, m, mInv) // R mod m (Montgomery 1)
        for byte in exponent {
            for bit in stride(from: 7, through: 0, by: -1) {
                acc = montMul(acc, acc, m, mInv)
                if (byte >> UInt8(bit)) & 1 == 1 { acc = montMul(acc, b, m, mInv) }
            }
        }
        let result = montMul(acc, one, m, mInv)
        return bytes(result, length: modulus.count)
    }
}
