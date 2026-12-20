import Foundation
#if canImport(JavaScriptCore)
import JavaScriptCore
#endif
#if canImport(CommonCrypto)
import CommonCrypto
#endif

/// 已支持的 java.* 桥接 API。兼容性检查与运行时共用这一份名单：
/// 名单外的 java.* 调用不崩溃，记 CompatibilityIssue 并标「部分兼容」。
enum JavaBridge {
    static let supported: Set<String> = [
        "ajax", "ajaxAll", "base64Encode", "base64Decode",
        "md5Encode", "timeFormat", "log",
        "connect", "get", "post", "base64", "encodeURI", "md5",
        "put", "getString", "getInt",
        "sha1Encode", "sha256Encode", "md5Encode16", "digestHex",
        "HMacHex", "HMacBase64", "createSymmetricCrypto",
        "hexEncodeToString", "hexDecodeToString", "randomUUID",
        "base64EncodeToString",
    ]
}

/// 纯 Swift MD5（跨平台，Linux 上也能测）。
enum MD5 {
    static func hex(_ string: String) -> String {
        let digest = hash(Array(string.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    static func hash(_ input: [UInt8]) -> [UInt8] {
        let s: [UInt32] = [
            7, 12, 17, 22, 7, 12, 17, 22, 7, 12, 17, 22, 7, 12, 17, 22,
            5, 9, 14, 20, 5, 9, 14, 20, 5, 9, 14, 20, 5, 9, 14, 20,
            4, 11, 16, 23, 4, 11, 16, 23, 4, 11, 16, 23, 4, 11, 16, 23,
            6, 10, 15, 21, 6, 10, 15, 21, 6, 10, 15, 21, 6, 10, 15, 21,
        ]
        let k: [UInt32] = (0..<64).map {
            UInt32(floor(abs(sin(Double($0 + 1))) * 4294967296.0))
        }
        var message = input
        let bitLength = UInt64(input.count) * 8
        message.append(0x80)
        while message.count % 64 != 56 { message.append(0) }
        for i in 0..<8 {
            message.append(UInt8((bitLength >> UInt64(i * 8)) & 0xff))
        }
        var a0: UInt32 = 0x67452301, b0: UInt32 = 0xefcdab89
        var c0: UInt32 = 0x98badcfe, d0: UInt32 = 0x10325476
        for chunkStart in stride(from: 0, to: message.count, by: 64) {
            var m = [UInt32](repeating: 0, count: 16)
            for i in 0..<16 {
                let j = chunkStart + i * 4
                m[i] = UInt32(message[j]) | UInt32(message[j + 1]) << 8
                    | UInt32(message[j + 2]) << 16 | UInt32(message[j + 3]) << 24
            }
            var (a, b, c, d) = (a0, b0, c0, d0)
            for i in 0..<64 {
                let (f, g): (UInt32, Int)
                switch i / 16 {
                case 0: f = (b & c) | (~b & d); g = i
                case 1: f = (d & b) | (~d & c); g = (5 * i + 1) % 16
                case 2: f = b ^ c ^ d; g = (3 * i + 5) % 16
                default: f = c ^ (b | ~d); g = (7 * i) % 16
                }
                let tmp = d
                d = c
                c = b
                let sum = a &+ f &+ k[i] &+ m[g]
                b = b &+ ((sum << s[i]) | (sum >> (32 - s[i])))
                a = tmp
            }
            a0 &+= a; b0 &+= b; c0 &+= c; d0 &+= d
        }
        return [a0, b0, c0, d0].flatMap { value in
            (0..<4).map { UInt8((value >> UInt32($0 * 8)) & 0xff) }
        }
    }
}

/// java.* 加密桥接（Legado JsExtensions 常用面）：
/// sha1Encode / sha256Encode / md5Encode16 / digestHex /
/// HMacHex / HMacBase64 / createSymmetricCrypto(transformation, key, iv)
/// （Hutool SymmetricCrypto 的 encryptBase64 / encryptHex / decryptStr）。
/// SHA-1/SHA-256/HMAC/AES 纯 Swift 实现（Linux 单测可跑，与 iOS 同一份代码）；
/// DES/3DES 走 CommonCrypto（仅 Apple 平台，非 Apple 返回 nil 记 issue）。
/// transformation 形如 "AES/CBC/PKCS5Padding"、"AES/ECB/PKCS7Padding"、
/// "AES/CTR/NoPadding"、"DES/CBC/PKCS5Padding"；裸 "AES" 按 Java 默认
/// ECB/PKCS5Padding。key/iv 先按 UTF-8 字节取，长度不合法时再试
/// hex / base64 解码（书源两种写法都有）；CBC 缺 iv 时用全零 iv。
enum JavaCrypto {
    // MARK: 摘要

    static func digestHex(algorithm: String, _ text: String) -> String? {
        guard let digest = digest(algorithm: algorithm, Array(text.utf8))
        else { return nil }
        return hex(digest)
    }

    static func digest(algorithm: String, _ input: [UInt8]) -> [UInt8]? {
        switch normalize(algorithm) {
        case "MD5": return MD5.hash(input)
        case "SHA1": return SHA1.hash(input)
        case "SHA256": return SHA256.hash(input)
        default: return nil
        }
    }

    static func hmac(algorithm: String, key: String, data: String) -> [UInt8]? {
        let name = normalize(algorithm).replacingOccurrences(of: "HMAC", with: "")
        guard ["MD5", "SHA1", "SHA256"].contains(name) else { return nil }
        var keyBytes = Array(key.utf8)
        if keyBytes.count > 64 {
            keyBytes = digest(algorithm: name, keyBytes) ?? []
        }
        keyBytes += [UInt8](repeating: 0, count: 64 - keyBytes.count)
        let inner = keyBytes.map { $0 ^ 0x36 } + Array(data.utf8)
        let outer = keyBytes.map { $0 ^ 0x5c }
            + (digest(algorithm: name, inner) ?? [])
        return digest(algorithm: name, outer)
    }

    static func hmacHex(algorithm: String, key: String, data: String) -> String? {
        hmac(algorithm: algorithm, key: key, data: data).map(hex)
    }

    static func hmacBase64(algorithm: String, key: String, data: String) -> String? {
        hmac(algorithm: algorithm, key: key, data: data)
            .map { Data($0).base64EncodedString() }
    }

    private static func normalize(_ algorithm: String) -> String {
        algorithm.uppercased()
            .replacingOccurrences(of: "-", with: "")
            .replacingOccurrences(of: "_", with: "")
            .replacingOccurrences(of: " ", with: "")
    }

    static func hex(_ bytes: [UInt8]) -> String {
        bytes.map { String(format: "%02x", $0) }.joined()
    }

    static func bytesFromHex(_ text: String) -> [UInt8]? {
        let cleaned = text.trimmingCharacters(in: .whitespaces)
        guard cleaned.count % 2 == 0, !cleaned.isEmpty else { return nil }
        var out: [UInt8] = []
        var index = cleaned.startIndex
        while index < cleaned.endIndex {
            let next = cleaned.index(index, offsetBy: 2)
            guard let byte = UInt8(cleaned[index..<next], radix: 16)
            else { return nil }
            out.append(byte)
            index = next
        }
        return out
    }

    // MARK: 对称加密

    struct Spec {
        let algorithm: String   // AES / DES / DESede
        let mode: String        // CBC / ECB / CTR / CFB / OFB
        let padding: Bool       // PKCS5/PKCS7 为 true，NoPadding 为 false
    }

    static func parseTransformation(_ transformation: String) -> Spec? {
        let parts = transformation.uppercased()
            .split(separator: "/").map { $0.trimmingCharacters(in: .whitespaces) }
        guard let first = parts.first else { return nil }
        let algorithm: String
        switch first {
        case "AES": algorithm = "AES"
        case "DES": algorithm = "DES"
        case "DESEDE", "3DES", "TRIPLEDES": algorithm = "DESede"
        default: return nil
        }
        let mode = parts.count > 1 ? parts[1] : "ECB"
        guard ["CBC", "ECB", "CTR", "CFB", "OFB"].contains(mode) else { return nil }
        var padding = true
        if parts.count > 2 {
            switch parts[2] {
            case "PKCS5PADDING", "PKCS7PADDING": padding = true
            case "NOPADDING": padding = false
            default: return nil
            }
        }
        return Spec(algorithm: algorithm, mode: mode, padding: padding)
    }

    /// key/iv 字节：一般按 UTF-8；但全 hex 且解码后长度合法的长串
    /// （32 字符 hex = AES-128 key，而非 32 字节 AES-256 口令）、
    /// 带填充的 base64 串，优先按编码解码。书源里 hex key 远比
    /// 全 hex 字符的长口令常见。
    static func keyBytes(_ text: String, validLengths: Set<Int>) -> [UInt8]? {
        let utf8 = Array(text.utf8)
        if text.count >= 32, text.allSatisfy({ $0.isHexDigit }),
           let hexBytes = bytesFromHex(text),
           validLengths.contains(hexBytes.count) {
            return hexBytes
        }
        if text.hasSuffix("=") || text.contains("+") || text.contains("/"),
           let data = Data(base64Encoded: text),
           validLengths.contains(data.count) {
            return Array(data)
        }
        if validLengths.contains(utf8.count) { return utf8 }
        if let hexBytes = bytesFromHex(text),
           validLengths.contains(hexBytes.count) { return hexBytes }
        if let data = Data(base64Encoded: text),
           validLengths.contains(data.count) { return Array(data) }
        return nil
    }

    static func crypt(encrypt: Bool, transformation: String,
                      key: String, iv: String?, data: Data) -> Data? {
        guard let spec = parseTransformation(transformation) else { return nil }
        let blockSize = spec.algorithm == "AES" ? 16 : 8
        let keyLengths: Set<Int> = spec.algorithm == "AES"
            ? [16, 24, 32] : (spec.algorithm == "DES" ? [8] : [16, 24])
        guard let keyMaterial = keyBytes(key, validLengths: keyLengths)
        else { return nil }
        var ivBytes = [UInt8](repeating: 0, count: blockSize)
        if spec.mode != "ECB", let iv, !iv.isEmpty {
            guard let parsed = keyBytes(iv, validLengths: [blockSize])
            else { return nil }
            ivBytes = parsed
        }
        if spec.algorithm == "AES" {
            return AES.crypt(encrypt: encrypt, mode: spec.mode,
                             padding: spec.padding, key: keyMaterial,
                             iv: ivBytes, data: Array(data)).map { Data($0) }
        }
        #if canImport(CommonCrypto)
        guard spec.mode == "CBC" || spec.mode == "ECB" else { return nil }
        return commonCrypt(encrypt: encrypt, spec: spec,
                           key: keyMaterial, iv: ivBytes, data: data)
        #else
        return nil
        #endif
    }

    static func encryptBase64(transformation: String, key: String,
                              iv: String?, plain: String) -> String? {
        crypt(encrypt: true, transformation: transformation, key: key, iv: iv,
              data: Data(plain.utf8))?.base64EncodedString()
    }

    static func encryptHex(transformation: String, key: String,
                           iv: String?, plain: String) -> String? {
        crypt(encrypt: true, transformation: transformation, key: key, iv: iv,
              data: Data(plain.utf8)).map { hex(Array($0)) }
    }

    /// Hutool decryptStr：入参 hex 或 base64 自动识别，返回 UTF-8 明文。
    static func decryptString(transformation: String, key: String,
                              iv: String?, cipher: String) -> String? {
        let trimmed = cipher.trimmingCharacters(in: .whitespacesAndNewlines)
        let data: Data?
        if let hexBytes = bytesFromHex(trimmed),
           trimmed.allSatisfy({ $0.isHexDigit }) {
            data = Data(hexBytes)
        } else {
            data = Data(base64Encoded: trimmed)
        }
        guard let data,
              let plain = crypt(encrypt: false, transformation: transformation,
                                key: key, iv: iv, data: data)
        else { return nil }
        return String(data: plain, encoding: .utf8)
    }

    #if canImport(CommonCrypto)
    private static func commonCrypt(encrypt: Bool, spec: Spec,
                                    key: [UInt8], iv: [UInt8],
                                    data: Data) -> Data? {
        let algorithm = CCAlgorithm(
            spec.algorithm == "DES" ? kCCAlgorithmDES : kCCAlgorithm3DES)
        var options = CCOptions(spec.padding ? kCCOptionPKCS7Padding : 0)
        if spec.mode == "ECB" { options |= CCOptions(kCCOptionECBMode) }
        let blockSize = 8
        var out = [UInt8](repeating: 0, count: data.count + blockSize)
        var outLength = 0
        let status = CCCrypt(
            CCOperation(encrypt ? kCCEncrypt : kCCDecrypt),
            algorithm, options,
            key, key.count,
            iv,   // ECB 时 CCCrypt 忽略 iv
            Array(data), data.count,
            &out, out.count, &outLength)
        guard status == kCCSuccess else { return nil }
        return Data(out[..<outLength])
    }
    #endif
}

/// 纯 Swift SHA-1。
enum SHA1 {
    static func hash(_ input: [UInt8]) -> [UInt8] {
        var message = input
        let bitLength = UInt64(input.count) * 8
        message.append(0x80)
        while message.count % 64 != 56 { message.append(0) }
        for i in (0..<8).reversed() {
            message.append(UInt8((bitLength >> UInt64(i * 8)) & 0xff))
        }
        var h: [UInt32] = [0x67452301, 0xefcdab89, 0x98badcfe,
                           0x10325476, 0xc3d2e1f0]
        for chunkStart in stride(from: 0, to: message.count, by: 64) {
            var w = [UInt32](repeating: 0, count: 80)
            for i in 0..<16 {
                let j = chunkStart + i * 4
                w[i] = UInt32(message[j]) << 24 | UInt32(message[j + 1]) << 16
                    | UInt32(message[j + 2]) << 8 | UInt32(message[j + 3])
            }
            for i in 16..<80 {
                w[i] = rotateLeft(w[i - 3] ^ w[i - 8] ^ w[i - 14] ^ w[i - 16], 1)
            }
            var (a, b, c, d, e) = (h[0], h[1], h[2], h[3], h[4])
            for i in 0..<80 {
                let (f, k): (UInt32, UInt32)
                switch i {
                case 0..<20: (f, k) = ((b & c) | (~b & d), 0x5a827999)
                case 20..<40: (f, k) = (b ^ c ^ d, 0x6ed9eba1)
                case 40..<60: (f, k) = ((b & c) | (b & d) | (c & d), 0x8f1bbcdc)
                default: (f, k) = (b ^ c ^ d, 0xca62c1d6)
                }
                let temp = rotateLeft(a, 5) &+ f &+ e &+ k &+ w[i]
                e = d; d = c; c = rotateLeft(b, 30); b = a; a = temp
            }
            h = zip(h, [a, b, c, d, e]).map(&+)
        }
        return h.flatMap { value in
            (0..<4).reversed().map { UInt8((value >> UInt32($0 * 8)) & 0xff) }
        }
    }

    static func rotateLeft(_ x: UInt32, _ n: UInt32) -> UInt32 {
        (x << n) | (x >> (32 - n))
    }
}

/// 纯 Swift SHA-256（K/H 常量由素数立方根/平方根小数部生成，单测向量校验）。
enum SHA256 {
    private static let k: [UInt32] = primes(64).map {
        UInt32((pow(Double($0), 1.0 / 3.0).truncatingRemainder(dividingBy: 1))
            * 4294967296.0)
    }
    private static let h0: [UInt32] = primes(8).map {
        UInt32((sqrt(Double($0)).truncatingRemainder(dividingBy: 1))
            * 4294967296.0)
    }

    private static func primes(_ count: Int) -> [Int] {
        var result: [Int] = []
        var candidate = 2
        while result.count < count {
            if result.allSatisfy({ candidate % $0 != 0 }) {
                result.append(candidate)
            }
            candidate += 1
        }
        return result
    }

    static func hash(_ input: [UInt8]) -> [UInt8] {
        var message = input
        let bitLength = UInt64(input.count) * 8
        message.append(0x80)
        while message.count % 64 != 56 { message.append(0) }
        for i in (0..<8).reversed() {
            message.append(UInt8((bitLength >> UInt64(i * 8)) & 0xff))
        }
        var h = h0
        for chunkStart in stride(from: 0, to: message.count, by: 64) {
            var w = [UInt32](repeating: 0, count: 64)
            for i in 0..<16 {
                let j = chunkStart + i * 4
                w[i] = UInt32(message[j]) << 24 | UInt32(message[j + 1]) << 16
                    | UInt32(message[j + 2]) << 8 | UInt32(message[j + 3])
            }
            for i in 16..<64 {
                let s0 = rotateRight(w[i - 15], 7) ^ rotateRight(w[i - 15], 18)
                    ^ (w[i - 15] >> 3)
                let s1 = rotateRight(w[i - 2], 17) ^ rotateRight(w[i - 2], 19)
                    ^ (w[i - 2] >> 10)
                w[i] = w[i - 16] &+ s0 &+ w[i - 7] &+ s1
            }
            var (a, b, c, d, e, f, g, hh) =
                (h[0], h[1], h[2], h[3], h[4], h[5], h[6], h[7])
            for i in 0..<64 {
                let s1 = rotateRight(e, 6) ^ rotateRight(e, 11)
                    ^ rotateRight(e, 25)
                let ch = (e & f) ^ (~e & g)
                let temp1 = hh &+ s1 &+ ch &+ k[i] &+ w[i]
                let s0 = rotateRight(a, 2) ^ rotateRight(a, 13)
                    ^ rotateRight(a, 22)
                let maj = (a & b) ^ (a & c) ^ (b & c)
                let temp2 = s0 &+ maj
                hh = g; g = f; f = e; e = d &+ temp1
                d = c; c = b; b = a; a = temp1 &+ temp2
            }
            h = zip(h, [a, b, c, d, e, f, g, hh]).map(&+)
        }
        return h.flatMap { value in
            (0..<4).reversed().map { UInt8((value >> UInt32($0 * 8)) & 0xff) }
        }
    }

    static func rotateRight(_ x: UInt32, _ n: UInt32) -> UInt32 {
        (x >> n) | (x << (32 - n))
    }
}

/// 纯 Swift AES（128/192/256，ECB/CBC/CTR/CFB/OFB，PKCS7 填充）。
enum AES {
    static func crypt(encrypt: Bool, mode: String, padding: Bool,
                      key: [UInt8], iv: [UInt8], data: [UInt8]) -> [UInt8]? {
        let cipher = Cipher(key: key)
        switch mode {
        case "ECB", "CBC":
            var input = data
            if encrypt && padding {
                let pad = 16 - (input.count % 16)
                input += [UInt8](repeating: UInt8(pad), count: pad)
            }
            guard input.count % 16 == 0 else { return nil }
            var out: [UInt8] = []
            var previous = iv
            for start in stride(from: 0, to: input.count, by: 16) {
                let block = Array(input[start..<(start + 16)])
                if encrypt {
                    let mixed = mode == "CBC"
                        ? zip(block, previous).map(^) : block
                    let encrypted = cipher.encryptBlock(mixed)
                    out += encrypted
                    previous = encrypted
                } else {
                    let decrypted = cipher.decryptBlock(block)
                    out += mode == "CBC"
                        ? zip(decrypted, previous).map(^) : decrypted
                    previous = block
                }
            }
            if !encrypt && padding {
                guard let pad = out.last, pad >= 1, pad <= 16,
                      out.count >= Int(pad),
                      out.suffix(Int(pad)).allSatisfy({ $0 == pad })
                else { return nil }
                out.removeLast(Int(pad))
            }
            return out
        case "CTR", "CFB", "OFB":
            // 流模式不填充；CFB 为 CFB128
            var out: [UInt8] = []
            var register = iv
            var offset = 0
            while offset < data.count {
                let keystream = cipher.encryptBlock(register)
                let chunk = Array(data[offset..<min(offset + 16, data.count)])
                let result = zip(chunk, keystream).map(^)
                out += result
                switch mode {
                case "CTR":
                    var counter = register
                    var i = 15
                    while i >= 0 {
                        counter[i] &+= 1
                        if counter[i] != 0 { break }
                        i -= 1
                    }
                    register = counter
                case "CFB":
                    register = encrypt ? result + Array(
                        repeating: 0, count: 16 - result.count) : chunk + Array(
                        repeating: 0, count: 16 - chunk.count)
                default: // OFB
                    register = keystream
                }
                offset += chunk.count
            }
            return out
        default:
            return nil
        }
    }

    struct Cipher {
        let roundKeys: [[UInt8]]   // 每轮 16 字节
        let rounds: Int

        init(key: [UInt8]) {
            let nk = key.count / 4
            rounds = nk + 6
            var words: [[UInt8]] = stride(from: 0, to: key.count, by: 4)
                .map { Array(key[$0..<($0 + 4)]) }
            var rcon: UInt8 = 1
            while words.count < 4 * (rounds + 1) {
                var temp = words[words.count - 1]
                if words.count % nk == 0 {
                    temp = [AES.sbox[Int(temp[1])] ^ rcon,
                            AES.sbox[Int(temp[2])],
                            AES.sbox[Int(temp[3])],
                            AES.sbox[Int(temp[0])]]
                    rcon = AES.gfMul(rcon, 2)
                } else if nk > 6 && words.count % nk == 4 {
                    temp = temp.map { AES.sbox[Int($0)] }
                }
                let base = words[words.count - nk]
                words.append(zip(base, temp).map(^))
            }
            roundKeys = (0...rounds).map { round in
                // state 列主序：state[col*4+row] ^= word[col][row]
                (0..<4).flatMap { col in words[round * 4 + col] }
            }
        }

        func encryptBlock(_ input: [UInt8]) -> [UInt8] {
            var state = zip(input, roundKeys[0]).map(^)
            for round in 1..<rounds {
                state = AES.shiftRows(state.map { AES.sbox[Int($0)] })
                state = AES.mixColumns(state)
                state = zip(state, roundKeys[round]).map(^)
            }
            state = AES.shiftRows(state.map { AES.sbox[Int($0)] })
            return zip(state, roundKeys[rounds]).map(^)
        }

        func decryptBlock(_ input: [UInt8]) -> [UInt8] {
            var state = zip(input, roundKeys[rounds]).map(^)
            for round in (1..<rounds).reversed() {
                state = AES.invShiftRows(state)
                    .map { AES.invSbox[Int($0)] }
                state = zip(state, roundKeys[round]).map(^)
                state = AES.invMixColumns(state)
            }
            state = AES.invShiftRows(state).map { AES.invSbox[Int($0)] }
            return zip(state, roundKeys[0]).map(^)
        }
    }

    // S 盒由 GF(2^8) 求逆 + 仿射变换生成，避免手抄 256 项表出错
    static let sbox: [UInt8] = (0...255).map { value in
        let inv = value == 0 ? UInt8(0) : gfInverse(UInt8(value))
        var s = inv
        for shift in 1...4 {
            s ^= (inv << shift) | (inv >> (8 - shift))
        }
        return s ^ 0x63
    }
    static let invSbox: [UInt8] = {
        var inverse = [UInt8](repeating: 0, count: 256)
        for (index, value) in sbox.enumerated() {
            inverse[Int(value)] = UInt8(index)
        }
        return inverse
    }()

    static func gfMul(_ a: UInt8, _ b: UInt8) -> UInt8 {
        var x = a
        var y = b
        var result: UInt8 = 0
        while y != 0 {
            if y & 1 != 0 { result ^= x }
            x = (x & 0x80) != 0 ? (x << 1) ^ 0x1b : x << 1
            y >>= 1
        }
        return result
    }

    static func gfInverse(_ a: UInt8) -> UInt8 {
        // a^254
        var result: UInt8 = 1
        var base = a
        var exponent = 254
        while exponent > 0 {
            if exponent & 1 != 0 { result = gfMul(result, base) }
            base = gfMul(base, base)
            exponent >>= 1
        }
        return result
    }

    static func shiftRows(_ state: [UInt8]) -> [UInt8] {
        (0..<16).map { index in
            let row = index % 4
            let col = index / 4
            return state[((col + row) % 4) * 4 + row]
        }
    }

    static func invShiftRows(_ state: [UInt8]) -> [UInt8] {
        (0..<16).map { index in
            let row = index % 4
            let col = index / 4
            return state[((col - row + 4) % 4) * 4 + row]
        }
    }

    static func mixColumns(_ state: [UInt8]) -> [UInt8] {
        var out = state
        for col in 0..<4 {
            let s = Array(state[(col * 4)..<(col * 4 + 4)])
            out[col * 4] = gfMul(s[0], 2) ^ gfMul(s[1], 3) ^ s[2] ^ s[3]
            out[col * 4 + 1] = s[0] ^ gfMul(s[1], 2) ^ gfMul(s[2], 3) ^ s[3]
            out[col * 4 + 2] = s[0] ^ s[1] ^ gfMul(s[2], 2) ^ gfMul(s[3], 3)
            out[col * 4 + 3] = gfMul(s[0], 3) ^ s[1] ^ s[2] ^ gfMul(s[3], 2)
        }
        return out
    }

    static func invMixColumns(_ state: [UInt8]) -> [UInt8] {
        var out = state
        for col in 0..<4 {
            let s = Array(state[(col * 4)..<(col * 4 + 4)])
            out[col * 4] = gfMul(s[0], 14) ^ gfMul(s[1], 11)
                ^ gfMul(s[2], 13) ^ gfMul(s[3], 9)
            out[col * 4 + 1] = gfMul(s[0], 9) ^ gfMul(s[1], 14)
                ^ gfMul(s[2], 11) ^ gfMul(s[3], 13)
            out[col * 4 + 2] = gfMul(s[0], 13) ^ gfMul(s[1], 9)
                ^ gfMul(s[2], 14) ^ gfMul(s[3], 11)
            out[col * 4 + 3] = gfMul(s[0], 11) ^ gfMul(s[1], 13)
                ^ gfMul(s[2], 9) ^ gfMul(s[3], 14)
        }
        return out
    }
}

/// 登录 Cookie 持久化：按书源地址存 Cookie 头，请求时自动带上。
enum CookieStore {
    static func save(cookieHeader: String, for sourceId: String) {
        UserDefaults.standard.set(cookieHeader, forKey: "cookies.\(sourceId)")
    }

    static func cookieHeader(for sourceId: String) -> String? {
        UserDefaults.standard.string(forKey: "cookies.\(sourceId)")
    }
}

#if canImport(JavaScriptCore)
/// JavaScriptCore 运行时：一个书源一个上下文，jsLib 预加载一次。
/// 注入 java.* 桥接与 result / baseUrl / book / chapter / source。
/// 不支持的 java.* 经 Proxy 抛错，捕获后记 issue 并返回 nil，绝不崩溃。
final class JSEngine {
    /// 按 bookSourceUrl 缓存 JSContext + jsLib 已执行状态，最多 20 个源。
    private nonisolated(unsafe) static let contextCache: NSCache<NSString, JSContext> = {
        let cache = NSCache<NSString, JSContext>()
        cache.countLimit = 20
        return cache
    }()
    private let context: JSContext
    private var collector: IssueCollector
    private var ajaxHandler: (String) -> String
    private var lastException: String?

    /// ajaxHandler: 同步取 URL 内容（Legado 的 java.ajax 是同步语义）。
    init(source: LegadoSource, collector: IssueCollector,
         ajaxHandler: @escaping (String) -> String) {
        self.collector = collector
        self.ajaxHandler = ajaxHandler
        if let cached = Self.contextCache.object(
            forKey: source.bookSourceUrl as NSString) {
            // 复用已跑过 jsLib 的上下文，只更新桥接指向
            self.context = cached
            context.exceptionHandler = { [weak self] _, exception in
                self?.lastException = exception?.toString()
            }
            let ajax: @convention(block) (String) -> String = { [weak self] url in
                self?.ajaxHandler(url) ?? ""
            }
            context.setObject(ajax, forKeyedSubscript: "__ajax" as NSString)
            context.evaluateScript("java.ajax = __ajax;")
            return
        }
        self.context = JSContext()!
        context.exceptionHandler = { [weak self] _, exception in
            self?.lastException = exception?.toString()
        }

        let ajax: @convention(block) (String) -> String = { [weak self] url in
            self?.ajaxHandler(url) ?? ""
        }
        let ajaxAll: @convention(block) ([String]) -> [String] = { urls in
            // 并发取，保序返回
            var results = [String](repeating: "", count: urls.count)
            let group = DispatchGroup()
            let lock = NSLock()
            for (index, url) in urls.enumerated() {
                group.enter()
                DispatchQueue.global().async {
                    let text = ajaxHandler(url)
                    lock.lock(); results[index] = text; lock.unlock()
                    group.leave()
                }
            }
            _ = group.wait(timeout: .now() + 30)
            return results
        }
        let base64Encode: @convention(block) (String) -> String = {
            Data($0.utf8).base64EncodedString()
        }
        let base64Decode: @convention(block) (String) -> String = { text in
            guard let data = Data(base64Encoded: text) else { return "" }
            return String(data: data, encoding: .utf8) ?? ""
        }
        let md5Encode: @convention(block) (String) -> String = { MD5.hex($0) }
        let timeFormat: @convention(block) (JSValue, JSValue) -> String = { time, format in
            let millis = time.toDouble()
            let seconds = millis > 1e12 ? millis / 1000 : millis
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.timeZone = TimeZone(identifier: "Asia/Shanghai")
            formatter.dateFormat = (format.isUndefined || format.isNull)
                ? "yyyy-MM-dd HH:mm:ss"
                : Self.javaDatePattern(format.toString() ?? "")
            return formatter.string(from: Date(timeIntervalSince1970: seconds))
        }
        let log: @convention(block) (String) -> Void = { message in
            print("[墨海 JS] \(message)")
        }

        let digestHex: @convention(block) (String, String) -> String = {
            [weak self] algorithm, text in
            guard let value = JavaCrypto.digestHex(algorithm: algorithm, text)
            else {
                self?.collector.add(field: "java.crypto",
                                    reason: "不支持的摘要算法 \(algorithm)")
                return ""
            }
            return value
        }
        let hmac: @convention(block) (String, String, String, Bool) -> String = {
            [weak self] algorithm, key, data, asBase64 in
            let value = asBase64
                ? JavaCrypto.hmacBase64(algorithm: algorithm, key: key, data: data)
                : JavaCrypto.hmacHex(algorithm: algorithm, key: key, data: data)
            guard let value else {
                self?.collector.add(field: "java.crypto",
                                    reason: "不支持的 HMAC 算法 \(algorithm)")
                return ""
            }
            return value
        }
        // op: encryptBase64 / encryptHex / decryptStr（hex/base64 自识别）
        let crypto: @convention(block)
            (String, String, String, String, String) -> String = {
            [weak self] op, transformation, key, iv, data in
            let ivValue: String? = iv.isEmpty ? nil : iv
            let value: String?
            switch op {
            case "encryptBase64":
                value = JavaCrypto.encryptBase64(
                    transformation: transformation, key: key, iv: ivValue,
                    plain: data)
            case "encryptHex":
                value = JavaCrypto.encryptHex(
                    transformation: transformation, key: key, iv: ivValue,
                    plain: data)
            default:
                value = JavaCrypto.decryptString(
                    transformation: transformation, key: key, iv: ivValue,
                    cipher: data)
            }
            guard let value else {
                self?.collector.add(
                    field: "java.crypto",
                    reason: "加密/解密失败：\(transformation)（算法/模式/key 长度不支持）")
                return ""
            }
            return value
        }

        context.setObject(ajax, forKeyedSubscript: "__ajax" as NSString)
        context.setObject(ajaxAll, forKeyedSubscript: "__ajaxAll" as NSString)
        context.setObject(base64Encode, forKeyedSubscript: "__base64Encode" as NSString)
        context.setObject(base64Decode, forKeyedSubscript: "__base64Decode" as NSString)
        context.setObject(md5Encode, forKeyedSubscript: "__md5Encode" as NSString)
        context.setObject(timeFormat, forKeyedSubscript: "__timeFormat" as NSString)
        context.setObject(log, forKeyedSubscript: "__log" as NSString)
        context.setObject(digestHex, forKeyedSubscript: "__digestHex" as NSString)
        context.setObject(hmac, forKeyedSubscript: "__hmac" as NSString)
        context.setObject(crypto, forKeyedSubscript: "__crypto" as NSString)

        // java 经 Proxy：名单外 API 抛带名字的错，Swift 侧捕获记 issue。
        context.evaluateScript("""
        var java = new Proxy({
          ajax: __ajax, ajaxAll: __ajaxAll,
          base64Encode: __base64Encode, base64Decode: __base64Decode,
          md5Encode: __md5Encode, timeFormat: __timeFormat, log: __log,
          connect: function(url) { return __ajax(String(url)); },
          get: function(url) { return __ajax(String(url)); },
          post: function(url, body) {
            return __ajax(String(url) + ',{"method":"POST","body":'
              + JSON.stringify(String(body || '')) + '}');
          },
          base64: __base64Encode,
          encodeURI: function(s) { return encodeURIComponent(String(s)); },
          md5: __md5Encode,
          _store: {},
          put: function(k, v) { this._store[String(k)] = v; return v; },
          getString: function(k) {
            var v = this._store[String(k)];
            return v === undefined ? '' : String(v);
          },
          getInt: function(k) {
            var v = parseInt(this._store[String(k)], 10);
            return isNaN(v) ? 0 : v;
          },
          sha1Encode: function(s) { return __digestHex('SHA1', String(s)); },
          sha256Encode: function(s) { return __digestHex('SHA256', String(s)); },
          md5Encode16: function(s) {
            return __digestHex('MD5', String(s)).substring(8, 24);
          },
          digestHex: function(algorithm, s) {
            return __digestHex(String(algorithm), String(s));
          },
          HMacHex: function(algorithm, key, data) {
            return __hmac(String(algorithm), String(key), String(data), false);
          },
          HMacBase64: function(algorithm, key, data) {
            return __hmac(String(algorithm), String(key), String(data), true);
          },
          createSymmetricCrypto: function(transformation, key, iv) {
            var t = String(transformation), k = String(key);
            var v = (iv === undefined || iv === null) ? '' : String(iv);
            return {
              encryptBase64: function(d) {
                return __crypto('encryptBase64', t, k, v, String(d));
              },
              encryptHex: function(d) {
                return __crypto('encryptHex', t, k, v, String(d));
              },
              decryptStr: function(d) {
                return __crypto('decryptStr', t, k, v, String(d));
              },
              decrypt: function(d) {
                return __crypto('decryptStr', t, k, v, String(d));
              }
            };
          },
          hexEncodeToString: function(s) {
            var bytes = unescape(encodeURIComponent(String(s))), out = '';
            for (var i = 0; i < bytes.length; i++) {
              out += ('0' + bytes.charCodeAt(i).toString(16)).slice(-2);
            }
            return out;
          },
          hexDecodeToString: function(hex) {
            var h = String(hex), bytes = '';
            for (var i = 0; i + 1 < h.length; i += 2) {
              bytes += String.fromCharCode(parseInt(h.substr(i, 2), 16));
            }
            return decodeURIComponent(escape(bytes));
          },
          randomUUID: function() {
            return 'xxxxxxxx-xxxx-4xxx-yxxx-xxxxxxxxxxxx'.replace(
              /[xy]/g, function(c) {
                var r = Math.random() * 16 | 0;
                return (c === 'x' ? r : (r & 0x3 | 0x8)).toString(16);
              });
          },
          base64EncodeToString: __base64Encode
        }, {
          get: function(target, prop) {
            if (prop in target) return target[prop];
            return function() {
              throw new Error('UNSUPPORTED_JAVA_API:' + String(prop));
            };
          }
        });
        """)
        context.setObject(source.bookSourceUrl, forKeyedSubscript: "baseUrl" as NSString)
        context.setObject([
            "bookSourceUrl": source.bookSourceUrl,
            "bookSourceName": source.bookSourceName,
            "bookSourceGroup": source.bookSourceGroup ?? "",
        ] as NSDictionary, forKeyedSubscript: "source" as NSString)

        if let jsLib = source.jsLib, !jsLib.isEmpty {
            _ = run(script: jsLib, result: "", field: "jsLib",
                    book: [:], chapter: [:], isPreload: true)
        }
        Self.contextCache.setObject(context,
                                    forKey: source.bookSourceUrl as NSString)
    }

    /// Java 的 yyyy-MM-dd HH:mm:ss 与 iOS 基本一致，个别符号转换。
    private static func javaDatePattern(_ pattern: String) -> String {
        pattern
            .replacingOccurrences(of: "YYYY", with: "yyyy")
            .replacingOccurrences(of: "DD", with: "dd")
    }

    /// 执行脚本，返回 String。异常/不支持 API 时记 issue 并返回 nil。
    func run(script: String, result: String, field: String,
             book: [String: Any], chapter: [String: Any],
             isPreload: Bool = false, currentURL: String? = nil) -> String? {
        lastException = nil
        if let currentURL {
            context.setObject(currentURL, forKeyedSubscript: "baseUrl" as NSString)
        }
        context.setObject(result, forKeyedSubscript: "result" as NSString)
        context.setObject(book as NSDictionary, forKeyedSubscript: "book" as NSString)
        context.setObject(chapter as NSDictionary, forKeyedSubscript: "chapter" as NSString)
        let value = context.evaluateScript(script)
        if let exception = lastException {
            if let range = exception.range(of: "UNSUPPORTED_JAVA_API:") {
                let api = String(exception[range.upperBound...])
                    .split(whereSeparator: { !$0.isLetter && !$0.isNumber && $0 != "_" })
                    .first.map(String.init) ?? "未知"
                collector.add(field: field,
                              reason: "不支持的 java.\(api) API，该源部分兼容")
            } else {
                collector.add(field: field, reason: "JS 执行出错：\(exception)")
            }
            return nil
        }
        if isPreload { return "" }
        guard let value, !value.isUndefined, !value.isNull else { return nil }
        return value.toString()
    }
}
#else
/// 非 Apple 平台（本地 Linux 测试）无 JavaScriptCore：明确记 issue，不崩溃。
final class JSEngine {
    private let collector: IssueCollector
    init(source: LegadoSource, collector: IssueCollector,
         ajaxHandler: @escaping (String) -> String) {
        self.collector = collector
    }
    func run(script: String, result: String, field: String,
             book: [String: Any], chapter: [String: Any],
             isPreload: Bool = false, currentURL: String? = nil) -> String? {
        collector.add(field: field, reason: "当前平台无 JavaScriptCore，@js 规则未执行")
        return nil
    }
}
#endif
