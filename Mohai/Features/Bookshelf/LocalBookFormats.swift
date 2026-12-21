import Foundation
import SwiftData
import PDFKit
import UIKit

/// build-117收尾 A组：本地书剩余格式解析，统一落 sourceId=local。
extension LocalBook {
    struct ParsedBook {
        var title: String; var author: String = "本地导入"
        var intro: String = ""; var chapters: [ParsedChapter]
        var coverData: Data? = nil
    }

    static func importFile(url: URL, context: ModelContext) throws -> Book {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let data = try Data(contentsOf: url)
        guard data.count <= 200 * 1024 * 1024 else { throw err("文件超过 200MB") }
        let ext = url.pathExtension.lowercased()
        let name = url.deletingPathExtension().lastPathComponent
        let parsed: ParsedBook
        switch ext {
        case "txt", "text": parsed = ParsedBook(title: name, chapters: splitChapters(try decodeText(data)))
        case "epub": parsed = try parseEPUB(data, fallback: name)
        case "md", "markdown": parsed = ParsedBook(title: name, chapters: splitMarkdown(try decodeText(data)))
        case "html", "htm": parsed = ParsedBook(title: name, chapters: splitHTML(try decodeText(data)))
        case "rtf": parsed = ParsedBook(title: name, chapters: splitChapters(try parseRTF(data)))
        case "docx": parsed = try parseDOCX(data, fallback: name)
        case "pdf": parsed = try parsePDF(data, fallback: name)
        case "fb2": parsed = try parseFB2(data, fallback: name)
        case "mobi", "azw3", "azw": parsed = try parseMOBI(data, fallback: name)
        case "umd": parsed = try parseUMD(data, fallback: name)
        case "doc": parsed = ParsedBook(title: name, chapters: splitChapters(try parseDOC(data)))
        default: throw err("不支持的格式 .\(ext)，请转 TXT/EPUB 后导入")
        }
        let chapters = parsed.chapters.filter { !$0.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        guard !chapters.isEmpty else { throw err("没解析出正文，文件可能损坏或带 DRM") }
        let id = "local|\(parsed.title)|\(data.count)|\(ext)"
        var coverPath = ""
        if let cover = parsed.coverData, let img = UIImage(data: cover),
           let jpg = img.jpegData(compressionQuality: 0.85) {
            let dir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
                .appendingPathComponent("covers", isDirectory: true)
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let file = dir.appendingPathComponent(
                id.replacingOccurrences(of: "/", with: "_") + ".jpg")
            if (try? jpg.write(to: file)) != nil { coverPath = "covers/" + file.lastPathComponent }
        }
        let book = Book(id: id, title: parsed.title, author: parsed.author,
                        coverURL: coverPath,
                        intro: parsed.intro.isEmpty
                            ? "本地 \(ext.uppercased()) 导入，共 \(chapters.count) 章" : parsed.intro,
                        sourceId: "local", bookURL: url.path,
                        totalChapters: chapters.count)
        context.insert(book)
        for (i, ch) in chapters.enumerated() {
            let chapter = Chapter(bookId: id, index: i, title: ch.title, url: "", volumeTitle: "")
            chapter.content = ch.content; chapter.isCached = true
            context.insert(chapter)
        }
        try context.save()
        return book
    }

    static func err(_ m: String) -> NSError {
        NSError(domain: "LocalBook", code: 3, userInfo: [NSLocalizedDescriptionKey: m])
    }
    static func decodeText(_ data: Data) throws -> String {
        let t = LegadoEngine.decode(data)
        guard !t.isEmpty else { throw err("文件为空或编码无法识别") }
        return t
    }

    // MARK: MD / HTML
    static func splitMarkdown(_ text: String) -> [ParsedChapter] {
        var chapters: [ParsedChapter] = []; var title = "正文"; var body: [String] = []
        func flush() {
            let b = body.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            if !b.isEmpty { chapters.append(ParsedChapter(title: title, content: b)) }
            body = []
        }
        for line in text.components(separatedBy: "\n") {
            if line.hasPrefix("# ") || line.hasPrefix("## ") {
                flush(); title = line.drop(while: { $0 == "#" || $0 == " " }).description
            } else {
                body.append(line.replacingOccurrences(of: "**", with: "")
                    .replacingOccurrences(of: "`", with: ""))
            }
        }
        flush()
        return chapters.isEmpty ? splitChapters(text) : chapters
    }

    static func htmlToText(_ html: String) -> String {
        var s = html
        for tag in ["</p>", "</div>", "<br>", "<br/>", "</li>", "</tr>"] {
            s = s.replacingOccurrences(of: tag, with: "\n", options: .caseInsensitive)
        }
        s = s.replacingOccurrences(of: "<script[\\s\\S]*?</script>", with: "",
                                   options: [.regularExpression, .caseInsensitive])
        s = s.replacingOccurrences(of: "<style[\\s\\S]*?</style>", with: "",
                                   options: [.regularExpression, .caseInsensitive])
        s = s.replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
        s = HTMLParser.decodeEntities(s)
        return s.components(separatedBy: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }.joined(separator: "\n")
    }

    static func splitHTML(_ html: String) -> [ParsedChapter] {
        let pattern = "(?is)<h[12][^>]*>(.*?)</h[12]>"
        guard let re = try? NSRegularExpression(pattern: pattern) else {
            return splitChapters(htmlToText(html))
        }
        let ns = html as NSString
        let ms = re.matches(in: html, range: NSRange(location: 0, length: ns.length))
        guard ms.count >= 2 else { return splitChapters(htmlToText(html)) }
        return ms.enumerated().map { i, m in
            let title = htmlToText(ns.substring(with: m.range(at: 1)))
            let start = m.range.location + m.range.length
            let end = i + 1 < ms.count ? ms[i + 1].range.location : ns.length
            return ParsedChapter(title: title.isEmpty ? "第\(i + 1)章" : title,
                                 content: htmlToText(ns.substring(
                                    with: NSRange(location: start, length: end - start))))
        }
    }

    // MARK: RTF / DOC
    static func parseRTF(_ data: Data) throws -> String {
        if let attr = try? NSAttributedString(
            data: data, options: [.documentType: NSAttributedString.DocumentType.rtf],
            documentAttributes: nil), attr.length > 0 { return attr.string }
        // 手工剥离兜底：\uN 与 \'xx，其余控制字丢弃
        var out = ""; let s = String(decoding: data, as: UTF8.self)
        var i = s.startIndex
        while i < s.endIndex {
            if s[i] == "\\" {
                let rest = s[i...]
                if rest.hasPrefix("\\u"), let m = rest.range(
                    of: #"\\u(-?\d+)\??"#, options: .regularExpression) {
                    let num = Int(rest[m].filter { $0.isNumber || $0 == "-" }) ?? 0
                    if let scalar = UnicodeScalar(UInt32(bitPattern: Int32(num))) {
                        out.append(Character(scalar))
                    }
                    i = m.upperBound; continue
                }
                if let m = rest.range(of: #"\\[a-zA-Z]+-?\d* ?|\\."#,
                                      options: .regularExpression) {
                    if rest[m].hasPrefix("\\par") { out += "\n" }
                    i = m.upperBound; continue
                }
            }
            if s[i] != "{" && s[i] != "}" { out.append(s[i]) }
            i = s.index(after: i)
        }
        guard out.count > 20 else { throw err("RTF 解析失败，请转 TXT") }
        return out
    }

    static func parseDOC(_ data: Data) throws -> String {
        // 老 DOC 二进制尽力：抽 UTF-16LE 可读串
        var runs: [String] = []; var cur = ""
        var i = 0; let b = [UInt8](data)
        while i + 1 < b.count {
            let v = UInt16(b[i]) | UInt16(b[i + 1]) << 8
            if (0x4E00...0x9FFF).contains(v) || (0x20...0x7E).contains(v)
                || v == 0x0D || v == 0x3002 || v == 0xFF0C {
                if let sc = UnicodeScalar(v) { cur.append(Character(sc)) }
            } else {
                if cur.count >= 8 { runs.append(cur) }; cur = ""
            }
            i += 2
        }
        if cur.count >= 8 { runs.append(cur) }
        let text = runs.joined(separator: "\n")
        guard text.count > 100 else { throw err("DOC 解析失败，请转 DOCX/TXT") }
        return text
    }

    // MARK: EPUB / DOCX (ZipArchive)
    static func attrValue(_ tag: String, _ name: String) -> String? {
        guard let re = try? NSRegularExpression(
            pattern: "\(name)\\s*=\\s*\"([^\"]*)\"|\(name)\\s*=\\s*'([^']*)'"),
              let m = re.firstMatch(in: tag, range: NSRange(tag.startIndex..., in: tag))
        else { return nil }
        for g in 1...2 where m.range(at: g).location != NSNotFound {
            return (tag as NSString).substring(with: m.range(at: g))
        }
        return nil
    }
    static func tagText(_ xml: String, _ name: String) -> String? {
        guard let re = try? NSRegularExpression(
            pattern: "<\(name)[^>]*>([\\s\\S]*?)</\(name)>", options: .caseInsensitive),
              let m = re.firstMatch(in: xml, range: NSRange(xml.startIndex..., in: xml))
        else { return nil }
        return htmlToText((xml as NSString).substring(with: m.range(at: 1)))
    }

    static func parseEPUB(_ data: Data, fallback: String) throws -> ParsedBook {
        let entries = try ZipArchive.read(data)
        let byName = Dictionary(entries.map { ($0.name, $0.data) },
                                uniquingKeysWith: { a, _ in a })
        guard let container = entries.first(where: { $0.name.hasSuffix("container.xml") }),
              let opfPath = attrValue(String(decoding: container.data, as: UTF8.self), "full-path"),
              let opfData = byName[opfPath] else { throw err("EPUB 结构损坏：找不到 OPF") }
        let opf = String(decoding: opfData, as: UTF8.self)
        let base = (opfPath as NSString).deletingLastPathComponent
        func resolve(_ href: String) -> Data? {
            let decoded = href.removingPercentEncoding ?? href
            let path = base.isEmpty ? decoded : base + "/" + decoded
            return byName[path] ?? byName[decoded]
                ?? entries.first { $0.name.hasSuffix("/" + decoded) }?.data
        }
        var manifest: [String: String] = [:]; var coverHref: String?
        if let re = try? NSRegularExpression(pattern: "<item\\b[^>]*>", options: .caseInsensitive) {
            for m in re.matches(in: opf, range: NSRange(opf.startIndex..., in: opf)) {
                let tag = (opf as NSString).substring(with: m.range)
                if let id = attrValue(tag, "id"), let href = attrValue(tag, "href") {
                    manifest[id] = href
                    if (attrValue(tag, "properties") ?? "").contains("cover-image")
                        || id.lowercased().contains("cover") { coverHref = href }
                }
            }
        }
        if coverHref == nil, let meta = opf.range(of: #"name="cover"[^>]*content="([^"]+)""#,
                                                  options: .regularExpression) {
            coverHref = manifest[String(opf[meta]).components(separatedBy: "\"").last ?? ""]
        }
        var spine: [String] = []
        if let re = try? NSRegularExpression(pattern: "<itemref\\b[^>]*>", options: .caseInsensitive) {
            for m in re.matches(in: opf, range: NSRange(opf.startIndex..., in: opf)) {
                if let idref = attrValue((opf as NSString).substring(with: m.range), "idref"),
                   let href = manifest[idref] { spine.append(href) }
            }
        }
        var chapters: [ParsedChapter] = []
        for href in spine {
            guard let d = resolve(href) else { continue }
            let html = String(decoding: d, as: UTF8.self)
            let text = htmlToText(html)
            guard text.count > 10 else { continue }
            let title = tagText(html, "h1") ?? tagText(html, "h2")
                ?? tagText(html, "title") ?? "第\(chapters.count + 1)章"
            chapters.append(ParsedChapter(title: title, content: text))
        }
        guard !chapters.isEmpty else { throw err("EPUB 没解析出正文，可能带 DRM") }
        return ParsedBook(title: tagText(opf, "dc:title") ?? fallback,
                          author: tagText(opf, "dc:creator") ?? "本地导入",
                          intro: tagText(opf, "dc:description") ?? "",
                          chapters: chapters,
                          coverData: coverHref.flatMap { resolve($0) })
    }

    static func parseDOCX(_ data: Data, fallback: String) throws -> ParsedBook {
        let entries = try ZipArchive.read(data)
        guard let doc = entries.first(where: { $0.name == "word/document.xml" })
        else { throw err("DOCX 结构损坏") }
        let xml = String(decoding: doc.data, as: UTF8.self)
        var chapters: [ParsedChapter] = []; var title = "正文"; var body: [String] = []
        func flush() {
            let b = body.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            if !b.isEmpty { chapters.append(ParsedChapter(title: title, content: b)) }
            body = []
        }
        let paraRe = try? NSRegularExpression(pattern: "<w:p\\b[\\s\\S]*?</w:p>")
        let textRe = try? NSRegularExpression(pattern: "<w:t[^>]*>([\\s\\S]*?)</w:t>")
        for m in paraRe?.matches(in: xml, range: NSRange(xml.startIndex..., in: xml)) ?? [] {
            let para = (xml as NSString).substring(with: m.range)
            let text = (textRe?.matches(in: para, range: NSRange(para.startIndex..., in: para)) ?? [])
                .map { HTMLParser.decodeEntities(
                    (para as NSString).substring(with: $0.range(at: 1))) }.joined()
            guard !text.isEmpty else { continue }
            if para.contains("Heading") || para.contains("标题") {
                flush(); title = text
            } else { body.append(text) }
        }
        flush()
        guard !chapters.isEmpty else { throw err("DOCX 没解析出正文") }
        let cover = entries.first { $0.name.hasPrefix("word/media/") }?.data
        return ParsedBook(title: fallback, chapters: chapters, coverData: cover)
    }

    // MARK: PDF / FB2
    static func parsePDF(_ data: Data, fallback: String) throws -> ParsedBook {
        guard let doc = PDFDocument(data: data) else { throw err("PDF 损坏或加密") }
        var chapters: [ParsedChapter] = []; var total = 0
        for i in 0..<doc.pageCount {
            let text = doc.page(at: i)?.string?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            total += text.count
            if !text.isEmpty {
                chapters.append(ParsedChapter(title: "第 \(i + 1) 页", content: text))
            }
        }
        guard total > 100 else { throw err("扫描版 PDF 无文字层，需 OCR 暂不支持") }
        let title = doc.documentAttributes?[PDFDocumentAttribute.titleAttribute] as? String
        let author = doc.documentAttributes?[PDFDocumentAttribute.authorAttribute] as? String
        var cover: Data?
        if let page = doc.page(at: 0) {
            let rect = page.bounds(for: .mediaBox)
            let img = page.thumbnail(of: CGSize(width: 300, height: 420), for: .mediaBox)
            _ = rect; cover = img.jpegData(compressionQuality: 0.8)
        }
        return ParsedBook(title: (title?.isEmpty == false ? title! : fallback),
                          author: author ?? "本地导入",
                          chapters: chapters, coverData: cover)
    }

    static func parseFB2(_ data: Data, fallback: String) throws -> ParsedBook {
        let delegate = FB2Delegate()
        let parser = XMLParser(data: data); parser.delegate = delegate
        guard parser.parse(), !delegate.chapters.isEmpty else {
            throw err("FB2 解析失败")
        }
        return ParsedBook(title: delegate.bookTitle.isEmpty ? fallback : delegate.bookTitle,
                          author: delegate.author.isEmpty ? "本地导入" : delegate.author,
                          chapters: delegate.chapters)
    }

    // MARK: MOBI/AZW3 (PalmDOC) / UMD 尽力
    static func parseMOBI(_ data: Data, fallback: String) throws -> ParsedBook {
        let b = [UInt8](data)
        guard b.count > 78 else { throw err("MOBI 损坏") }
        func u16(_ o: Int) -> Int { Int(b[o]) << 8 | Int(b[o + 1]) }
        func u32(_ o: Int) -> Int {
            Int(b[o]) << 24 | Int(b[o + 1]) << 16 | Int(b[o + 2]) << 8 | Int(b[o + 3])
        }
        let recordCount = u16(76)
        guard recordCount > 1, 78 + recordCount * 8 <= b.count else { throw err("MOBI 损坏") }
        var offsets: [Int] = []
        for i in 0..<recordCount { offsets.append(u32(78 + i * 8)) }
        func record(_ i: Int) -> [UInt8] {
            let start = offsets[i]
            let end = i + 1 < offsets.count ? offsets[i + 1] : b.count
            guard start < end, end <= b.count else { return [] }
            return Array(b[start..<end])
        }
        let r0 = record(0)
        guard r0.count >= 16 else { throw err("MOBI 损坏") }
        func r16(_ o: Int) -> Int { Int(r0[o]) << 8 | Int(r0[o + 1]) }
        let compression = r16(0), textLength = Int(r0[4]) << 24 | Int(r0[5]) << 16
            | Int(r0[6]) << 8 | Int(r0[7])
        let textRecords = r16(8), encryption = r16(12)
        guard encryption == 0 else { throw err("MOBI 带 DRM，无法导入") }
        var bytes: [UInt8] = []
        for i in 1...min(textRecords, recordCount - 1) {
            let rec = record(i)
            // KF8 尾部多字节标志：按 extra flags 粗略截尾（尽力）
            bytes += compression == 2 ? palmDocDecompress(rec) : rec
            if bytes.count >= textLength { break }
        }
        if textLength > 0, bytes.count > textLength { bytes = Array(bytes[..<textLength]) }
        let html = LegadoEngine.decode(Data(bytes))
        let text = html.contains("<") ? htmlToText(html) : html
        guard text.count > 100 else { throw err("MOBI 解析失败（KF8/DRM 请转 EPUB）") }
        return ParsedBook(title: fallback, chapters: splitChapters(text))
    }

    static func palmDocDecompress(_ input: [UInt8]) -> [UInt8] {
        var out: [UInt8] = []; var i = 0
        while i < input.count {
            let c = input[i]; i += 1
            switch c {
            case 0: out.append(0)
            case 1...8:
                out += input[i..<min(i + Int(c), input.count)]; i += Int(c)
            case 0x09...0x7F: out.append(c)
            case 0x80...0xBF:
                guard i < input.count else { return out }
                let pair = Int(c) << 8 | Int(input[i]); i += 1
                let dist = (pair >> 3) & 0x7FF, len = (pair & 0x7) + 3
                guard dist > 0, dist <= out.count else { continue }
                var start = out.count - dist
                for _ in 0..<len { out.append(out[start]); start += 1 }
            default:
                out.append(0x20); out.append(c ^ 0x80)
            }
        }
        return out
    }

    static func parseUMD(_ data: Data, fallback: String) throws -> ParsedBook {
        // 尽力：扫 zlib 流（78 xx）inflate 后按 UTF-16LE/UTF-8 取文本
        let b = [UInt8](data); var texts: [String] = []
        var i = 0
        while i + 2 < b.count {
            if b[i] == 0x78, [0x01, 0x5E, 0x9C, 0xDA].contains(b[i + 1]),
               let inflated = Inflate.decompress(Array(b[i + 2..<min(b.count, i + 2 + 1_000_000)]),
                                                 maxOutput: 4_000_000),
               inflated.count > 100 {
                let d = Data(inflated)
                let utf16 = String(data: d, encoding: .utf16LittleEndian) ?? ""
                let utf8 = LegadoEngine.decode(d)
                let best = utf16.filter(\.isLetter).count > utf8.filter(\.isLetter).count
                    ? utf16 : utf8
                if best.count > 100 { texts.append(best) }
                i += 1000
            } else { i += 1 }
        }
        let text = texts.joined(separator: "\n")
        guard text.count > 200 else { throw err("UMD 解析失败，请转 TXT/EPUB") }
        return ParsedBook(title: fallback, chapters: splitChapters(text))
    }
}

private final class FB2Delegate: NSObject, XMLParserDelegate {
    var bookTitle = ""; var author = ""
    var chapters: [LocalBook.ParsedChapter] = []
    private var stack: [String] = []; private var buf = ""
    private var sectionTitle = ""; private var body: [String] = []
    private var inBody = false; private var inTitleInfo = false
    func parser(_ p: XMLParser, didStartElement e: String, namespaceURI: String?,
                qualifiedName: String?, attributes: [String: String] = [:]) {
        stack.append(e); buf = ""
        if e == "body" { inBody = true }
        if e == "title-info" { inTitleInfo = true }
        if e == "section", inBody, !body.isEmpty { flush() }
    }
    func parser(_ p: XMLParser, foundCharacters s: String) { buf += s }
    func parser(_ p: XMLParser, didEndElement e: String, namespaceURI: String?,
                qualifiedName: String?) {
        let text = buf.trimmingCharacters(in: .whitespacesAndNewlines)
        if inTitleInfo, e == "book-title" { bookTitle = text }
        if inTitleInfo, e == "first-name" || e == "last-name" {
            author += text
        }
        if inBody, e == "title", !text.isEmpty {
            if !body.isEmpty { flush() }
            sectionTitle = text
        } else if inBody, e == "p", !text.isEmpty,
                  !stack.dropLast().contains("title") {
            body.append(text)
        }
        if e == "body" { flush(); inBody = false }
        if e == "title-info" { inTitleInfo = false }
        stack.removeLast(); buf = ""
    }
    private func flush() {
        let b = body.joined(separator: "\n")
        if !b.isEmpty {
            chapters.append(.init(title: sectionTitle.isEmpty
                ? "第\(chapters.count + 1)章" : sectionTitle, content: b))
        }
        body = []; sectionTitle = ""
    }
}
