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
        let storage = NSTextStorage(attributedString: attributed)
        let layout = NSLayoutManager()
        storage.addLayoutManager(layout)

        var pages: [NSAttributedString] = []
        var glyphIndex = 0
        let totalGlyphs = layout.numberOfGlyphs
        let maxPages = 2000
        var guardCount = 0
        while glyphIndex < totalGlyphs {
            guardCount += 1
            if guardCount > maxPages {
                pages = [attributed]
                break
            }
            let container = NSTextContainer(size: size)
            container.lineFragmentPadding = 0
            layout.addTextContainer(container)
            let glyphRange = layout.glyphRange(for: container)
            if glyphRange.length == 0 {
                layout.removeTextContainer(
                    at: layout.textContainers.count - 1)
                pages = [attributed]
                break
            }
            let charRange = layout.characterRange(
                forGlyphRange: glyphRange, actualGlyphRange: nil)
            guard charRange.length > 0 else {
                pages = [attributed]; break
            }
            let sub = NSMutableAttributedString(
                attributedString: attributed.attributedSubstring(from: charRange))
            let full = attributed.string as NSString
            let atParaStart = charRange.location == 0
                || full.character(at: charRange.location - 1) == 10
            if !atParaStart {
                let s = sub.string as NSString
                let nl = s.range(of: "\n")
                let firstParaLen = nl.location == NSNotFound ? sub.length : nl.location
                sub.enumerateAttribute(.paragraphStyle,
                                       in: NSRange(location: 0, length: firstParaLen),
                                       options: []) { v, range, _ in
                    guard let ps = v as? NSParagraphStyle else { return }
                    let m = ps.mutableCopy() as! NSMutableParagraphStyle
                    m.firstLineHeadIndent = 0
                    sub.addAttribute(.paragraphStyle, value: m, range: range)
                }
            }
            pages.append(sub)
            glyphIndex = glyphRange.location + glyphRange.length
        }
        return pages.isEmpty ? [attributed] : pages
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
