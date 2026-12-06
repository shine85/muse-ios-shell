import Foundation
import CryptoKit

/// Client-side password encryption for muse.ai native auth
/// (`#PWD_BROWSER:5:<ts>:<base64>`), matching the web client's scheme:
/// AES-256-GCM under a random key, the key sealed to the server's
/// Curve25519 public key with a NaCl box (XSalsa20-Poly1305).
/// The NaCl primitives below are a direct port of a reference
/// implementation verified against PyNaCl.
enum PwdBrowser {
    static func encrypt(password: String, keyId: Int, publicKey: String) throws -> String {
        guard (0...255).contains(keyId) else { throw AuthClient.AuthError.message("密码密钥无效") }
        let recipient = try publicKeyBytes(publicKey)
        let stamp = String(Int(Date().timeIntervalSince1970))
        let aesKey = SymmetricKey(size: .bits256)
        let plain = Data(password.utf8)
        let nonce = try AES.GCM.Nonce(data: Data(count: 12))
        let sealedBox = try AES.GCM.seal(plain, using: aesKey, nonce: nonce, authenticating: Data(stamp.utf8))
        let encrypted = sealedBox.ciphertext + sealedBox.tag // WebCrypto layout: ct || tag

        let aesKeyBytes = aesKey.withUnsafeBytes { Data($0) }
        let ephemeral = Curve25519.KeyAgreement.PrivateKey()
        let recipientKey = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: recipient)
        let shared = try ephemeral.sharedSecretFromKeyAgreement(with: recipientKey)
        let sharedBytes = shared.withUnsafeBytes { Data($0) }
        let subkey = NaCl.hsalsa20(key: sharedBytes, nonce: Data(count: 16))
        let boxNonce = NaCl.blake2b(data: ephemeral.publicKey.rawRepresentation + recipient, outlen: 24)
        let boxed = NaCl.secretbox(message: aesKeyBytes, nonce: boxNonce, key: subkey)
        let sealed = ephemeral.publicKey.rawRepresentation + boxed

        var envelope = Data()
        envelope.append(0x01)
        envelope.append(UInt8(keyId))
        var len = UInt16(sealed.count).littleEndian
        withUnsafeBytes(of: &len) { envelope.append(contentsOf: $0) }
        envelope.append(sealed)
        envelope.append(encrypted.suffix(16)) // tag
        envelope.append(encrypted.dropLast(16)) // body
        return "#PWD_BROWSER:5:\(stamp):\(envelope.base64EncodedString())"
    }

    private static func publicKeyBytes(_ value: String) throws -> Data {
        if value.count == 64, value.allSatisfy({ $0.isHexDigit }) {
            var data = Data()
            var index = value.startIndex
            while index < value.endIndex {
                let next = value.index(index, offsetBy: 2)
                guard let byte = UInt8(value[index..<next], radix: 16) else { break }
                data.append(byte)
                index = next
            }
            if data.count == 32 { return data }
        }
        if let data = Data(base64Encoded: value), data.count == 32 { return data }
        throw AuthClient.AuthError.message("密码公钥无效")
    }
}

enum NaCl {
    // MARK: - Salsa20 core / HSalsa20 / XSalsa20

    private static func rotl(_ x: UInt32, _ n: UInt32) -> UInt32 { (x << n) | (x >> (32 - n)) }

    private static func quarterRound(_ y0: UInt32, _ y1: UInt32, _ y2: UInt32, _ y3: UInt32) -> (UInt32, UInt32, UInt32, UInt32) {
        var a = y0, b = y1, c = y2, d = y3
        b ^= rotl(a &+ d, 7)
        c ^= rotl(b &+ a, 9)
        d ^= rotl(c &+ b, 13)
        a ^= rotl(d &+ c, 18)
        return (a, b, c, d)
    }

    private static func salsaCore(_ input: [UInt32], add: Bool) -> [UInt32] {
        var x = input
        for _ in 0..<10 {
            (x[0], x[4], x[8], x[12]) = quarterRound(x[0], x[4], x[8], x[12])
            (x[5], x[9], x[13], x[1]) = quarterRound(x[5], x[9], x[13], x[1])
            (x[10], x[14], x[2], x[6]) = quarterRound(x[10], x[14], x[2], x[6])
            (x[15], x[3], x[7], x[11]) = quarterRound(x[15], x[3], x[7], x[11])
            (x[0], x[1], x[2], x[3]) = quarterRound(x[0], x[1], x[2], x[3])
            (x[5], x[6], x[7], x[4]) = quarterRound(x[5], x[6], x[7], x[4])
            (x[10], x[11], x[8], x[9]) = quarterRound(x[10], x[11], x[8], x[9])
            (x[15], x[12], x[13], x[14]) = quarterRound(x[15], x[12], x[13], x[14])
        }
        if add {
            for i in 0..<16 { x[i] = x[i] &+ input[i] }
        }
        return x
    }

    private static let constants: [UInt32] = [0x61707865, 0x3320646e, 0x79622d32, 0x6b206574] // "expand 32-byte k"

    private static func load32(_ data: Data, _ offset: Int) -> UInt32 {
        UInt32(data[offset]) | (UInt32(data[offset + 1]) << 8) | (UInt32(data[offset + 2]) << 16) | (UInt32(data[offset + 3]) << 24)
    }

    private static func store32(_ value: UInt32, into data: inout Data) {
        data.append(UInt8(value & 0xff))
        data.append(UInt8((value >> 8) & 0xff))
        data.append(UInt8((value >> 16) & 0xff))
        data.append(UInt8((value >> 24) & 0xff))
    }

    static func hsalsa20(key: Data, nonce: Data) -> Data {
        let k = (0..<8).map { load32(key, $0 * 4) }
        let n = (0..<4).map { load32(nonce, $0 * 4) }
        let state: [UInt32] = [constants[0], k[0], k[1], k[2], k[3], constants[1], n[0], n[1], n[2], n[3], constants[2], k[4], k[5], k[6], k[7], constants[3]]
        let out = salsaCore(state, add: false)
        var result = Data()
        for i in [0, 5, 10, 15, 6, 7, 8, 9] { store32(out[i], into: &result) }
        return result
    }

    private static func salsa20Stream(key: Data, nonce: Data, length: Int) -> Data {
        let k = (0..<8).map { load32(key, $0 * 4) }
        let n = (0..<2).map { load32(nonce, $0 * 4) }
        var out = Data()
        var counter: UInt64 = 0
        while out.count < length {
            let state: [UInt32] = [constants[0], k[0], k[1], k[2], k[3], constants[1], n[0], n[1],
                                   UInt32(counter & 0xffffffff), UInt32(counter >> 32),
                                   constants[2], k[4], k[5], k[6], k[7], constants[3]]
            let block = salsaCore(state, add: true)
            for word in block { store32(word, into: &out) }
            counter += 1
        }
        return out.prefix(length)
    }

    private static func xsalsa20Stream(key: Data, nonce: Data, length: Int) -> Data {
        // Data slices keep their original indices; re-base before subscripting.
        let sub = hsalsa20(key: key, nonce: Data(nonce.prefix(16)))
        return salsa20Stream(key: sub, nonce: Data(nonce.suffix(8)), length: length)
    }

    // MARK: - Poly1305 (radix 2^26)

    static func poly1305MAC(message: Data, key: Data) -> Data {
        let t0 = UInt64(load32(key, 0)), t1 = UInt64(load32(key, 4)), t2 = UInt64(load32(key, 8)), t3 = UInt64(load32(key, 12))
        let r0 = t0 & 0x3ffffff
        let r1 = ((t0 >> 26) | (t1 << 6)) & 0x3ffff03
        let r2 = ((t1 >> 20) | (t2 << 12)) & 0x3ffc0ff
        let r3 = ((t2 >> 14) | (t3 << 18)) & 0x3f03fff
        let r4 = (t3 >> 8) & 0x00fffff
        let s1 = r1 * 5, s2 = r2 * 5, s3 = r3 * 5, s4 = r4 * 5
        var h0: UInt64 = 0, h1: UInt64 = 0, h2: UInt64 = 0, h3: UInt64 = 0, h4: UInt64 = 0

        var offset = 0
        while offset < message.count {
            let blockLen = min(16, message.count - offset)
            var block = Data(message[offset..<(offset + blockLen)])
            if blockLen < 16 { block.append(0x01) }
            while block.count < 16 { block.append(0) }
            let m0 = UInt64(load32(block, 0)), m1 = UInt64(load32(block, 4)), m2 = UInt64(load32(block, 8)), m3 = UInt64(load32(block, 12))
            h0 += m0 & 0x3ffffff
            h1 += ((m0 >> 26) | (m1 << 6)) & 0x3ffffff
            h2 += ((m1 >> 20) | (m2 << 12)) & 0x3ffffff
            h3 += ((m2 >> 14) | (m3 << 18)) & 0x3ffffff
            h4 += ((m3 >> 8) & 0x3ffffff) + (blockLen == 16 ? (1 << 24) : 0)

            var d0 = h0 * r0 + h1 * s4 + h2 * s3 + h3 * s2 + h4 * s1
            var d1 = h0 * r1 + h1 * r0 + h2 * s4 + h3 * s3 + h4 * s2
            var d2 = h0 * r2 + h1 * r1 + h2 * r0 + h3 * s4 + h4 * s3
            var d3 = h0 * r3 + h1 * r2 + h2 * r1 + h3 * r0 + h4 * s4
            var d4 = h0 * r4 + h1 * r3 + h2 * r2 + h3 * r1 + h4 * r0

            var c = d0 >> 26; h0 = d0 & 0x3ffffff; d1 += c
            c = d1 >> 26; h1 = d1 & 0x3ffffff; d2 += c
            c = d2 >> 26; h2 = d2 & 0x3ffffff; d3 += c
            c = d3 >> 26; h3 = d3 & 0x3ffffff; d4 += c
            c = d4 >> 26; h4 = d4 & 0x3ffffff; h0 += c * 5
            c = h0 >> 26; h0 &= 0x3ffffff; h1 += c

            offset += blockLen
        }

        // full carry
        var c = h1 >> 26; h1 &= 0x3ffffff; h2 += c
        c = h2 >> 26; h2 &= 0x3ffffff; h3 += c
        c = h3 >> 26; h3 &= 0x3ffffff; h4 += c
        c = h4 >> 26; h4 &= 0x3ffffff; h0 += c * 5
        c = h0 >> 26; h0 &= 0x3ffffff; h1 += c

        // compute h + -p, select h if h < p else h-p
        var g0 = h0 &+ 5; c = g0 >> 26; g0 &= 0x3ffffff
        var g1 = h1 &+ c; c = g1 >> 26; g1 &= 0x3ffffff
        var g2 = h2 &+ c; c = g2 >> 26; g2 &= 0x3ffffff
        var g3 = h3 &+ c; c = g3 >> 26; g3 &= 0x3ffffff
        let g4 = h4 &+ c &- (1 << 26)
        // if h >= p then g4 doesn't borrow (top bit clear): mask = 0 - (g4 >> 63) ^ ... use sign trick
        let notNegative = (g4 >> 63) == 0
        if notNegative { h0 = g0; h1 = g1; h2 = g2; h3 = g3; h4 = g4 }

        // serialize h mod 2^128 (donna-style carry chaining)
        var f = h0 &+ (h1 << 26); let w0 = f & 0xffffffff
        f = (h2 << 20) &+ (f >> 32); let w1 = f & 0xffffffff
        f = (h3 << 14) &+ (f >> 32); let w2 = f & 0xffffffff
        f = (h4 << 8) &+ (f >> 32); let w3 = f & 0xffffffff
        // add pad (key[16:32])
        let pad0 = UInt64(load32(key, 16)), pad1 = UInt64(load32(key, 20)), pad2 = UInt64(load32(key, 24)), pad3 = UInt64(load32(key, 28))
        var sum = w0 &+ pad0; let o0 = sum & 0xffffffff; var carry = sum >> 32
        sum = w1 &+ pad1 &+ carry; let o1 = sum & 0xffffffff; carry = sum >> 32
        sum = w2 &+ pad2 &+ carry; let o2 = sum & 0xffffffff; carry = sum >> 32
        sum = w3 &+ pad3 &+ carry; let o3 = sum & 0xffffffff

        var mac = Data()
        for o in [o0, o1, o2, o3] { store32(UInt32(o), into: &mac) }
        return mac
    }

    static func secretbox(message: Data, nonce: Data, key: Data) -> Data {
        let stream = xsalsa20Stream(key: key, nonce: nonce, length: 32 + message.count)
        let polyKey = stream.prefix(32)
        var ct = Data()
        for i in 0..<message.count {
            ct.append(message[i] ^ stream[32 + i])
        }
        return poly1305MAC(message: ct, key: polyKey) + ct
    }

    // MARK: - Blake2b

    static func blake2b(data: Data, outlen: Int) -> Data {
        let iv: [UInt64] = [0x6a09e667f3bcc908, 0xbb67ae8584caa73b, 0x3c6ef372fe94f82b, 0xa54ff53a5f1d36f1,
                            0x510e527fade682d1, 0x9b05688c2b3e6c1f, 0x1f83d9abfb41bd6b, 0x5be0cd19137e2179]
        let sigma: [[Int]] = [
            [0,1,2,3,4,5,6,7,8,9,10,11,12,13,14,15],
            [14,10,4,8,9,15,13,6,1,12,0,2,11,7,5,3],
            [11,8,12,0,5,2,15,13,10,14,3,6,7,1,9,4],
            [7,9,3,1,13,12,11,14,2,6,5,10,4,0,15,8],
            [9,0,5,7,2,4,10,15,14,1,11,12,6,8,3,13],
            [2,12,6,10,0,11,8,3,4,13,7,5,15,14,1,9],
            [12,5,1,15,14,13,4,10,0,7,6,3,9,2,8,11],
            [13,11,7,14,12,1,3,9,5,0,15,4,8,6,2,10],
            [6,15,14,9,11,3,0,8,12,2,13,7,1,4,10,5],
            [10,2,8,4,7,6,1,5,15,11,9,14,3,12,13,0],
        ]
        func rotr(_ x: UInt64, _ n: UInt64) -> UInt64 { (x >> n) | (x << (64 - n)) }
        var h = iv
        h[0] ^= 0x01010000 ^ UInt64(outlen)

        func compress(block: Data, t: UInt64, last: Bool) {
            var m = [UInt64](repeating: 0, count: 16)
            for i in 0..<16 {
                m[i] = UInt64(load32(block, i * 8)) | (UInt64(load32(block, i * 8 + 4)) << 32)
            }
            var v = h + iv
            v[12] ^= t
            if last { v[14] ^= UInt64.max }
            func G(_ a: Int, _ b: Int, _ c: Int, _ d: Int, _ x: UInt64, _ y: UInt64) {
                v[a] = v[a] &+ v[b] &+ x; v[d] = rotr(v[d] ^ v[a], 32)
                v[c] = v[c] &+ v[d]; v[b] = rotr(v[b] ^ v[c], 24)
                v[a] = v[a] &+ v[b] &+ y; v[d] = rotr(v[d] ^ v[a], 16)
                v[c] = v[c] &+ v[d]; v[b] = rotr(v[b] ^ v[c], 63)
            }
            for r in 0..<12 {
                let s = sigma[r % 10]
                G(0,4,8,12, m[s[0]], m[s[1]]); G(1,5,9,13, m[s[2]], m[s[3]])
                G(2,6,10,14, m[s[4]], m[s[5]]); G(3,7,11,15, m[s[6]], m[s[7]])
                G(0,5,10,15, m[s[8]], m[s[9]]); G(1,6,11,12, m[s[10]], m[s[11]])
                G(2,7,8,13, m[s[12]], m[s[13]]); G(3,4,9,14, m[s[14]], m[s[15]])
            }
            for i in 0..<8 { h[i] ^= v[i] ^ v[i + 8] }
        }

        var offset = 0
        while data.count - offset > 128 {
            compress(block: Data(data[offset..<(offset + 128)]), t: UInt64(offset + 128), last: false)
            offset += 128
        }
        var lastBlock = offset < data.count ? Data(data[offset...]) : Data()
        while lastBlock.count < 128 { lastBlock.append(0) }
        compress(block: lastBlock, t: UInt64(data.count), last: true)

        var out = Data()
        for word in h {
            store32(UInt32(word & 0xffffffff), into: &out)
            store32(UInt32(word >> 32), into: &out)
        }
        return out.prefix(outlen)
    }
}
