import UIKit

/// 阅读排版参数（设置面板实时改，分页随之重算）。
struct ReaderTypography: Equatable {
    var fontSize: CGFloat = 19
    var lineSpacing: CGFloat = 1.65         // 行距倍数
    var paragraphSpacing: CGFloat = 4
    var indentChars: Double = 2             // 0 不缩进，1/2 缩进字符数
    var alignment: String = "justify"       // justify 两端对齐 / left 左对齐
    var fontWeight: CGFloat = 0.3           // 0~1 字重微调
    var customFontName: String = ""

    let font: UIFont
    let titleFont: UIFont

    init(fontSize: CGFloat = 19, lineSpacing: CGFloat = 1.65,
         paragraphSpacing: CGFloat = 4, indentChars: Double = 2,
         alignment: String = "justify", fontWeight: CGFloat = 0.3,
         customFontName: String = "") {
        self.fontSize = fontSize
        self.lineSpacing = lineSpacing
        self.paragraphSpacing = paragraphSpacing
        self.indentChars = indentChars
        self.alignment = alignment
        self.fontWeight = fontWeight
        self.customFontName = customFontName
        let weight = UIFont.Weight(rawValue: -0.4 + fontWeight)
        // "" / "sans" = 系统黑体；中文没有 SF Serif，旧版 withDesign(.serif)
        // 实际回退苹方，这里直接用系统字体，观感不变、语义诚实。
        // 具名字体加载失败时同样落回系统字体（选项层已保证只列可用字体）。
        let custom = customFontName.isEmpty || customFontName == "sans"
            ? nil : UIFont(name: customFontName, size: fontSize)
        font = custom ?? UIFont.systemFont(ofSize: fontSize, weight: weight)
        // 标题跟随正文字体：同族加粗；TTF 无粗体变体时用 trait 合成，
        // 不再永远用系统黑体，避免「选了楷体标题还是苹方」。
        if let custom {
            let boldDesc = custom.fontDescriptor.withSymbolicTraits(.traitBold)
                ?? custom.fontDescriptor
            titleFont = UIFont(descriptor: boldDesc, size: fontSize + 6)
        } else {
            titleFont = UIFont.systemFont(ofSize: fontSize + 6, weight: .bold)
        }
    }

    static func == (l: ReaderTypography, r: ReaderTypography) -> Bool {
        l.fontSize == r.fontSize && l.lineSpacing == r.lineSpacing
            && l.paragraphSpacing == r.paragraphSpacing
            && l.indentChars == r.indentChars && l.alignment == r.alignment
            && l.fontWeight == r.fontWeight
            && l.customFontName == r.customFontName
    }

    /// 正文属性串：首行缩进 2 字符、行距倍数、段距、两端对齐、高亮。
    func attributedText(title: String, body: String,
                        foreground: UIColor,
                        highlights: [String] = []) -> NSAttributedString {
        let paragraph = NSMutableParagraphStyle()
        paragraph.firstLineHeadIndent = fontSize * indentChars
        paragraph.headIndent = 0
        paragraph.lineHeightMultiple = lineSpacing
        paragraph.paragraphSpacing = paragraphSpacing
        paragraph.alignment = alignment == "left" ? .left : .justified

        let result = NSMutableAttributedString()
        if !title.isEmpty {
            let titleStyle = NSMutableParagraphStyle()
            titleStyle.paragraphSpacing = paragraphSpacing * 2
            result.append(NSAttributedString(string: title + "\n", attributes: [
                .font: titleFont, .foregroundColor: foreground,
                .paragraphStyle: titleStyle,
            ]))
        }
        // 清洗放在这里：已缓存章节也生效，避免原文缩进与排版缩进叠加
        let cleaned = ParagraphText.normalize(body)
        result.append(NSAttributedString(string: cleaned, attributes: [
            .font: font, .foregroundColor: foreground,
            .paragraphStyle: paragraph,
        ]))
        // 高亮划线：选中文本的全部出现处加底色
        let full = result.string as NSString
        for text in highlights where !text.isEmpty {
            var searchRange = NSRange(location: 0, length: full.length)
            while true {
                let found = full.range(of: text, range: searchRange)
                if found.location == NSNotFound { break }
                result.addAttribute(.backgroundColor,
                                    value: UIColor.systemYellow.withAlphaComponent(0.45),
                                    range: found)
                let next = found.location + found.length
                if next >= full.length { break }
                searchRange = NSRange(location: next, length: full.length - next)
            }
        }
        return result
    }
}

/// 正文清洗：统一换行、去掉每段开头的全角/半角空格与空行，
/// 防止原文自带缩进和排版的首行缩进叠加成 4 字宽。
enum ParagraphText {
    static func normalize(_ raw: String) -> String {
        let unified = raw.replacingOccurrences(of: "\r\n", with: "\n")
                          .replacingOccurrences(of: "\r", with: "\n")
        let lines: [String] = unified.components(separatedBy: "\n").compactMap { line in
            var l = line
            while let f = l.first,
                  f == "\u{3000}" || f == "\u{00A0}" || f == " " || f == "\t" {
                l.removeFirst()
            }
            let t = l.trimmingCharacters(in: .whitespacesAndNewlines)
            return t.isEmpty ? nil : t
        }
        return lines.joined(separator: "\n")
    }
}

/// TextKit 真分页：按实际排版切页，2 万字一章也是毫秒级。
/// 三种翻页模式共用同一份页模型，切换不丢进度。
enum ReaderPaginator {
    /// B39：正文超过 60000 字截断分页时回调原字数，
    /// 调用方（ReaderView）据此弹 toast 告知用户，
    /// 不再只 print 静默截断。默认 nil 保持旧调用兼容。
    static func paginate(title: String, body: String, size: CGSize,
                         typography: ReaderTypography,
                         foreground: UIColor,
                         highlights: [String] = [],
                         onTruncate: ((Int) -> Void)? = nil)
        -> [NSAttributedString] {
        guard size.width > 40, size.height > 40 else { return [] }
        var body = body
        if body.count > 60000 {
            onTruncate?(body.count)
            body = String(body.prefix(60000))
        }
        let attributed = typography.attributedText(
            title: title, body: body, foreground: foreground,
            highlights: highlights)
        var pages: [NSAttributedString] = []
        var offset = 0
        let fullNS = attributed.string as NSString
        var remaining = attributed
        var guardCount = 0
        while remaining.length > 0 {
            guardCount += 1
            if guardCount > 2000 { pages = [attributed]; break }
            let atParaStart = offset == 0 || fullNS.character(at: offset - 1) == 10
            let work = NSMutableAttributedString(attributedString: remaining)
            if !atParaStart {
                let s = work.string as NSString
                let nl = s.range(of: "\n").location
                let len = nl == NSNotFound ? work.length : nl
                work.enumerateAttribute(.paragraphStyle,
                    in: NSRange(location: 0, length: len), options: []) { v, r, _ in
                    guard let ps = v as? NSParagraphStyle else { return }
                    let m = ps.mutableCopy() as! NSMutableParagraphStyle
                    m.firstLineHeadIndent = 0
                    work.addAttribute(.paragraphStyle, value: m, range: r)
                }
            }
            let storage = NSTextStorage(attributedString: work)
            let layout = NSLayoutManager()
            storage.addLayoutManager(layout)
            let container = NSTextContainer(size: size)
            container.lineFragmentPadding = 0
            layout.addTextContainer(container)
            let gr = layout.glyphRange(for: container)
            let cr = layout.characterRange(forGlyphRange: gr, actualGlyphRange: nil)
            guard cr.length > 0 else { pages.append(work); break }
            pages.append(work.attributedSubstring(from: cr))
            offset += cr.length
            remaining = remaining.attributedSubstring(from:
                NSRange(location: cr.length, length: remaining.length - cr.length))
        }
        return pages.isEmpty ? [attributed] : pages
    }

    /// v1.4 页切片：startY/height/charRange。height=该页内容高（末行 maxY-startY），
    /// 渲染端按 height 裁剪（而非固定页高 h），杜绝「页边界落行中间」导致的
    /// 半行下沉/上下页重叠或跳字。下一页 startY=本页 startY+height，严格铺满。
    struct PageSlice {
        var startY: CGFloat
        var height: CGFloat
        var charRange: NSRange
    }

    /// 单一整章排版按行框切页（测量源）。渲染端可用自身 layoutManager 复核同源切片。
    static func slice(full: NSAttributedString, size: CGSize) -> [PageSlice] {
        guard size.width > 40, size.height > 40, full.length > 0 else {
            return [PageSlice(startY: 0, height: size.height,
                              charRange: NSRange(location: 0, length: full.length))]
        }
        let storage = NSTextStorage(attributedString: full)
        let layout = NSLayoutManager()
        storage.addLayoutManager(layout)
        let container = NSTextContainer(size: CGSize(width: size.width,
                                                    height: .greatestFiniteMagnitude))
        container.lineFragmentPadding = 0
        layout.addTextContainer(container)
        layout.ensureLayout(for: container)
        let all = NSRange(location: 0, length: layout.numberOfGlyphs)
        var slices: [PageSlice] = []
        var pageStartY: CGFloat = 0
        var pageStartGlyph = 0
        var lastMaxY: CGFloat = 0
        var lastEndGlyph = 0
        layout.enumerateLineFragments(forGlyphRange: all) { _, used, _, glyphRange, stop in
            if used.maxY - pageStartY > size.height, lastEndGlyph > pageStartGlyph {
                let cr = layout.characterRange(
                    forGlyphRange: NSRange(location: pageStartGlyph,
                                           length: lastEndGlyph - pageStartGlyph),
                    actualGlyphRange: nil)
                slices.append(PageSlice(startY: pageStartY,
                                        height: lastMaxY - pageStartY, charRange: cr))
                pageStartY = used.minY
                pageStartGlyph = glyphRange.location
            }
            lastMaxY = used.maxY
            lastEndGlyph = glyphRange.location + glyphRange.length
            _ = stop
        }
        let cr = layout.characterRange(
            forGlyphRange: NSRange(location: pageStartGlyph,
                                   length: lastEndGlyph - pageStartGlyph),
            actualGlyphRange: nil)
        slices.append(PageSlice(startY: pageStartY,
                                height: max(lastMaxY - pageStartY, 1), charRange: cr))
        return slices
    }

    /// v1.4 一次返回 页子串(供统计/搜索/TTS) + 切片(供偏移渲染) + 整章全文。
    static func paginateWithSlices(title: String, body: String, size: CGSize,
                                   typography: ReaderTypography,
                                   foreground: UIColor,
                                   highlights: [String] = [],
                                   onTruncate: ((Int) -> Void)? = nil)
        -> (pages: [NSAttributedString], slices: [PageSlice], full: NSAttributedString) {
        var body = body
        if body.count > 60000 {
            onTruncate?(body.count)
            body = String(body.prefix(60000))
        }
        let full = typography.attributedText(
            title: title, body: body, foreground: foreground, highlights: highlights)
        let slices = slice(full: full, size: size)
        let pages = slices.map { full.attributedSubstring(from: $0.charRange) }
        return (pages.isEmpty ? [full] : pages, slices, full)
    }
}

/// 繁简转换（ICU 转写，系统自带）。
enum ChineseConverter {
    static func convert(_ text: String, mode: String) -> String {
        let transform: String
        switch mode {
        case "simplified": transform = "Hant-Hans"
        case "traditional": transform = "Hans-Hant"
        default: return text
        }
        let mutable = NSMutableString(string: text)
        CFStringTransform(mutable, nil, transform as CFString, false)
        return mutable as String
    }
}
