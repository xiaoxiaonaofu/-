import Foundation

/// 最小 ZIP 读写（无第三方依赖）：读支持 stored + deflate，写用 stored。
/// 给 Legado 备份 ZIP 导入/导出与 WebDAV 备份用。
enum ZipArchive {
    struct Entry {
        var name: String
        var data: Data
    }

    enum ZipError: Error, LocalizedError {
        case notZip, unsupportedMethod(Int), corrupt(String), tooLarge(String)
        var errorDescription: String? {
            switch self {
            case .notZip: return "不是有效的 ZIP 文件"
            case .unsupportedMethod(let m): return "ZIP 压缩方式 \(m) 不支持"
            case .corrupt(let why): return "ZIP 损坏：\(why)"
            case .tooLarge(let why): return "ZIP 超出安全上限：\(why)"
            }
        }
    }

    // MARK: 读

    static func read(_ data: Data) throws -> [Entry] {
        guard data.count <= 100 * 1024 * 1024 else {
            throw ZipError.tooLarge("文件超过 100MB")
        }
        let bytes = [UInt8](data)
        // 找 End of Central Directory（从尾部向前扫签名 0x06054b50）
        guard bytes.count >= 22 else { throw ZipError.notZip }
        var eocd: Int?
        for i in stride(from: bytes.count - 22, through: max(0, bytes.count - 22 - 65536), by: -1) {
            if bytes[i] == 0x50, bytes[i + 1] == 0x4B,
               bytes[i + 2] == 0x05, bytes[i + 3] == 0x06 {
                eocd = i; break
            }
        }
        guard let eocd else { throw ZipError.notZip }
        func u16(_ offset: Int) -> Int {
            Int(bytes[offset]) | Int(bytes[offset + 1]) << 8
        }
        func u32(_ offset: Int) -> Int {
            Int(bytes[offset]) | Int(bytes[offset + 1]) << 8
                | Int(bytes[offset + 2]) << 16 | Int(bytes[offset + 3]) << 24
        }
        let count = u16(eocd + 10)
        guard count <= 2000 else {
            throw ZipError.tooLarge("条目超过 2000 个")
        }
        // B32 边界：中央目录偏移/大小必须落在文件内且不与 EOCD 重叠
        let centralSize = u32(eocd + 12)
        var offset = u32(eocd + 16)
        guard offset <= eocd, centralSize <= eocd - offset else {
            throw ZipError.corrupt("中央目录偏移越界")
        }
        var totalSize = 0
        var entries: [Entry] = []
        for _ in 0..<count {
            let entryOffset = offset
            guard offset + 46 <= bytes.count,
                  bytes[offset] == 0x50, bytes[offset + 1] == 0x4B,
                  bytes[offset + 2] == 0x01, bytes[offset + 3] == 0x02
            else { throw ZipError.corrupt("中央目录") }
            let method = u16(offset + 10)
            let compressedSize = u32(offset + 20)
            let nameLength = u16(offset + 28)
            let extraLength = u16(offset + 30)
            let commentLength = u16(offset + 32)
            let localOffset = u32(offset + 42)
            let nameStart = offset + 46
            // B32 边界：文件名/extra/comment 不得越过文件尾（旧版直接切片会崩）
            guard nameLength <= bytes.count - nameStart,
                  extraLength <= bytes.count - nameStart - nameLength,
                  commentLength
                    <= bytes.count - nameStart - nameLength - extraLength
            else { throw ZipError.corrupt("中央目录条目越界") }
            let name = String(bytes: bytes[nameStart..<nameStart + nameLength],
                              encoding: .utf8) ?? ""
            offset = nameStart + nameLength + extraLength + commentLength
            if name.hasSuffix("/") { continue }   // 目录项
            // 本地头：跳过文件名与 extra 找到数据
            // B32 边界：本地头完整签名 + 各长度防溢出式校验
            guard localOffset <= bytes.count - 30,
                  bytes[localOffset] == 0x50, bytes[localOffset + 1] == 0x4B,
                  bytes[localOffset + 2] == 0x03, bytes[localOffset + 3] == 0x04
            else { throw ZipError.corrupt(name) }
            let localNameLength = u16(localOffset + 26)
            let localExtraLength = u16(localOffset + 28)
            let afterLocalHeader = localOffset + 30
            guard localNameLength <= bytes.count - afterLocalHeader,
                  localExtraLength
                    <= bytes.count - afterLocalHeader - localNameLength
            else { throw ZipError.corrupt(name) }
            let dataStart = afterLocalHeader + localNameLength + localExtraLength
            guard compressedSize <= bytes.count - dataStart else {
                throw ZipError.corrupt(name)
            }
            // 中央目录声明的解压大小先行拦截（zip bomb 不等解完才发现）
            let declaredSize = u32(entryOffset + 24)
            guard declaredSize <= 50 * 1024 * 1024 else {
                throw ZipError.tooLarge("\(name) 声明解压超过 50MB")
            }
            let compressed = Array(bytes[dataStart..<dataStart + compressedSize])
            let content: Data
            switch method {
            case 0:
                content = Data(compressed)
            case 8:
                // B32：inflate 输出硬上限，解压过程内就截停
                guard let inflated = Inflate.decompress(
                    compressed, maxOutput: 50 * 1024 * 1024) else {
                    throw ZipError.corrupt(name)
                }
                content = Data(inflated)
            default:
                throw ZipError.unsupportedMethod(method)
            }
            guard content.count <= 50 * 1024 * 1024 else {
                throw ZipError.tooLarge("\(name) 解压超过 50MB")
            }
            totalSize += content.count
            guard totalSize <= 200 * 1024 * 1024 else {
                throw ZipError.tooLarge("解压总量超过 200MB")
            }
            entries.append(Entry(name: name, data: content))
        }
        return entries
    }

    // MARK: 写（stored，不压缩；备份 JSON 体积可接受）

    static func write(_ entries: [Entry]) -> Data {
        var out = Data()
        var central = Data()
        func append16(_ value: Int, to data: inout Data) {
            data.append(UInt8(value & 0xFF))
            data.append(UInt8((value >> 8) & 0xFF))
        }
        func append32(_ value: Int, to data: inout Data) {
            for shift in [0, 8, 16, 24] {
                data.append(UInt8((value >> shift) & 0xFF))
            }
        }
        for entry in entries {
            let nameBytes = [UInt8](entry.name.utf8)
            let crc = CRC32.checksum([UInt8](entry.data))
            let localOffset = out.count
            append32(0x04034B50, to: &out)
            append16(20, to: &out)          // version needed
            append16(0x0800, to: &out)      // UTF-8 文件名
            append16(0, to: &out)           // stored
            append16(0, to: &out); append16(0x21, to: &out)  // time/date
            append32(Int(crc), to: &out)
            append32(entry.data.count, to: &out)
            append32(entry.data.count, to: &out)
            append16(nameBytes.count, to: &out)
            append16(0, to: &out)
            out.append(contentsOf: nameBytes)
            out.append(entry.data)

            append32(0x02014B50, to: &central)
            append16(20, to: &central); append16(20, to: &central)
            append16(0x0800, to: &central)
            append16(0, to: &central)
            append16(0, to: &central); append16(0x21, to: &central)
            append32(Int(crc), to: &central)
            append32(entry.data.count, to: &central)
            append32(entry.data.count, to: &central)
            append16(nameBytes.count, to: &central)
            append16(0, to: &central); append16(0, to: &central)
            append16(0, to: &central); append16(0, to: &central)
            append32(0, to: &central)
            append32(localOffset, to: &central)
            central.append(contentsOf: nameBytes)
        }
        let centralOffset = out.count
        out.append(central)
        append32(0x06054B50, to: &out)
        append16(0, to: &out); append16(0, to: &out)
        append16(entries.count, to: &out)
        append16(entries.count, to: &out)
        append32(central.count, to: &out)
        append32(centralOffset, to: &out)
        append16(0, to: &out)
        return out
    }
}

enum CRC32 {
    private static let table: [UInt32] = (0..<256).map { i in
        var crc = UInt32(i)
        for _ in 0..<8 {
            crc = crc & 1 == 1 ? 0xEDB88320 ^ (crc >> 1) : crc >> 1
        }
        return crc
    }
    static func checksum(_ bytes: [UInt8]) -> UInt32 {
        var crc: UInt32 = 0xFFFF_FFFF
        for byte in bytes {
            crc = table[Int((crc ^ UInt32(byte)) & 0xFF)] ^ (crc >> 8)
        }
        return crc ^ 0xFFFF_FFFF
    }
}

/// 纯 Swift inflate（RFC 1951），解 ZIP 的 deflate 数据。
enum Inflate {
    private struct BitReader {
        let bytes: [UInt8]
        var position = 0   // bit 位置
        mutating func bits(_ count: Int) -> Int? {
            var value = 0
            for i in 0..<count {
                let byteIndex = position / 8
                guard byteIndex < bytes.count else { return nil }
                let bit = (bytes[byteIndex] >> (position % 8)) & 1
                value |= Int(bit) << i
                position += 1
            }
            return value
        }
        mutating func alignByte() {
            position = (position + 7) / 8 * 8
        }
    }

    private struct Huffman {
        // 规范哈夫曼：按码长计数 + 符号表，逐位解码
        var counts: [Int]          // 每种码长的码数，index=码长
        var symbols: [Int]
        init(lengths: [Int]) {
            counts = [Int](repeating: 0, count: 16)
            for length in lengths where length > 0 { counts[length] += 1 }
            var offsets = [Int](repeating: 0, count: 16)
            for i in 1..<16 { offsets[i] = offsets[i - 1] + counts[i - 1] }
            symbols = [Int](repeating: 0, count: lengths.filter { $0 > 0 }.count)
            for (symbol, length) in lengths.enumerated() where length > 0 {
                symbols[offsets[length]] = symbol
                offsets[length] += 1
            }
        }
        func decode(_ reader: inout BitReader) -> Int? {
            var code = 0, first = 0, index = 0
            for length in 1..<16 {
                guard let bit = reader.bits(1) else { return nil }
                code |= bit
                let count = counts[length]
                if code - first < count {
                    let symbolIndex = index + (code - first)
                    // B32：非法码长表可能让下标越界，守卫后判损坏
                    guard symbolIndex >= 0, symbolIndex < symbols.count
                    else { return nil }
                    return symbols[symbolIndex]
                }
                index += count
                first = (first + count) << 1
                code <<= 1
            }
            return nil
        }
    }

    private static let lengthBase = [3, 4, 5, 6, 7, 8, 9, 10, 11, 13, 15, 17,
                                     19, 23, 27, 31, 35, 43, 51, 59, 67, 83,
                                     99, 115, 131, 163, 195, 227, 258]
    private static let lengthExtra = [0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 1, 1, 2, 2,
                                      2, 2, 3, 3, 3, 3, 4, 4, 4, 4, 5, 5, 5, 5, 0]
    private static let distBase = [1, 2, 3, 4, 5, 7, 9, 13, 17, 25, 33, 49, 65,
                                   97, 129, 193, 257, 385, 513, 769, 1025,
                                   1537, 2049, 3073, 4097, 6145, 8193,
                                   12289, 16385, 24577]
    private static let distExtra = [0, 0, 0, 0, 1, 1, 2, 2, 3, 3, 4, 4, 5, 5,
                                    6, 6, 7, 7, 8, 8, 9, 9, 10, 10, 11, 11,
                                    12, 12, 13, 13]

    static func decompress(_ bytes: [UInt8],
                           maxOutput: Int = 50 * 1024 * 1024) -> [UInt8]? {
        var reader = BitReader(bytes: bytes)
        var output: [UInt8] = []
        while true {
            guard let final = reader.bits(1), let type = reader.bits(2)
            else { return nil }
            switch type {
            case 0:   // stored
                reader.alignByte()
                let start = reader.position / 8
                guard start + 4 <= bytes.count else { return nil }
                let length = Int(bytes[start]) | Int(bytes[start + 1]) << 8
                guard length <= bytes.count - start - 4,
                      output.count + length <= maxOutput else { return nil }
                output += bytes[start + 4..<start + 4 + length]
                reader.position = (start + 4 + length) * 8
            case 1, 2:
                let literal: Huffman, distance: Huffman
                if type == 1 {
                    var litLengths = [Int](repeating: 8, count: 288)
                    for i in 144..<256 { litLengths[i] = 9 }
                    for i in 256..<280 { litLengths[i] = 7 }
                    literal = Huffman(lengths: litLengths)
                    distance = Huffman(lengths: [Int](repeating: 5, count: 32))
                } else {
                    guard let tables = dynamicTables(&reader) else { return nil }
                    literal = tables.0; distance = tables.1
                }
                guard inflateBlock(&reader, literal: literal,
                                   distance: distance, output: &output,
                                   maxOutput: maxOutput)
                else { return nil }
            default:
                return nil
            }
            if final == 1 { break }
        }
        return output
    }

    private static func dynamicTables(_ reader: inout BitReader)
        -> (Huffman, Huffman)? {
        guard let hlit = reader.bits(5), let hdist = reader.bits(5),
              let hclen = reader.bits(4) else { return nil }
        let order = [16, 17, 18, 0, 8, 7, 9, 6, 10, 5, 11, 4, 12, 3, 13, 2, 14, 1, 15]
        var codeLengths = [Int](repeating: 0, count: 19)
        for i in 0..<(hclen + 4) {
            guard let value = reader.bits(3) else { return nil }
            codeLengths[order[i]] = value
        }
        let codeHuffman = Huffman(lengths: codeLengths)
        var lengths: [Int] = []
        let total = hlit + 257 + hdist + 1
        while lengths.count < total {
            guard let symbol = codeHuffman.decode(&reader) else { return nil }
            switch symbol {
            case 0...15:
                lengths.append(symbol)
            case 16:
                guard let last = lengths.last, let extra = reader.bits(2)
                else { return nil }
                lengths += [Int](repeating: last, count: extra + 3)
            case 17:
                guard let extra = reader.bits(3) else { return nil }
                lengths += [Int](repeating: 0, count: extra + 3)
            case 18:
                guard let extra = reader.bits(7) else { return nil }
                lengths += [Int](repeating: 0, count: extra + 11)
            default:
                return nil
            }
        }
        // B32：重复码长展开不得远超声明总数
        guard lengths.count >= total, lengths.count <= total + 138
        else { return nil }
        let litLengths = Array(lengths[..<(hlit + 257)])
        let distLengths = Array(lengths[(hlit + 257)..<total])
        return (Huffman(lengths: litLengths), Huffman(lengths: distLengths))
    }

    private static func inflateBlock(_ reader: inout BitReader,
                                     literal: Huffman, distance: Huffman,
                                     output: inout [UInt8],
                                     maxOutput: Int) -> Bool {
        while true {
            guard let symbol = literal.decode(&reader) else { return false }
            switch symbol {
            case 0..<256:
                guard output.count < maxOutput else { return false }
                output.append(UInt8(symbol))
            case 256:
                return true
            case 257...285:
                let index = symbol - 257
                guard index < lengthBase.count,
                      let extra = reader.bits(lengthExtra[index]),
                      let distSymbol = distance.decode(&reader),
                      distSymbol < distBase.count,
                      let distExtraBits = reader.bits(distExtra[distSymbol])
                else { return false }
                let length = lengthBase[index] + extra
                let dist = distBase[distSymbol] + distExtraBits
                guard dist <= output.count,
                      length <= maxOutput - output.count else { return false }
                var start = output.count - dist
                for _ in 0..<length {
                    output.append(output[start])
                    start += 1
                }
            default:
                return false
            }
        }
    }
}
