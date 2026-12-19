import Foundation

/// 极简 HTML DOM：只为书源规则解析服务，不追求浏览器级容错。
/// 支持标签、属性、文本、void 元素、注释跳过、常见实体解码。
final class HTMLNode {
    enum Kind { case document, element, text }
    let kind: Kind
    var tag: String = ""                 // 小写标签名，document 为 #document
    var attributes: [String: String] = [:]
    var text: String = ""                // text 节点内容
    var children: [HTMLNode] = []
    weak var parent: HTMLNode?

    init(kind: Kind) { self.kind = kind }

    var elementChildren: [HTMLNode] { children.filter { $0.kind == .element } }

    /// 全部后代元素（不含自身），文档序。
    func descendants() -> [HTMLNode] {
        var out: [HTMLNode] = []
        func walk(_ node: HTMLNode) {
            for child in node.children where child.kind == .element {
                out.append(child)
                walk(child)
            }
        }
        walk(self)
        return out
    }

    /// 全部文本（含后代），空白折叠。
    var allText: String {
        if kind == .text { return text }
        return children.map(\.allText).joined(separator: " ")
            .replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// 直接文本子节点（ownText）。
    var ownText: String {
        children.filter { $0.kind == .text }.map(\.text).joined(separator: " ")
            .replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// 内部 HTML（粗略还原，供 @html 取值）。
    var innerHTML: String {
        children.map { $0.outerHTML }.joined()
    }

    var outerHTML: String {
        if kind == .text { return text }
        if kind == .document { return innerHTML }
        let attrs = attributes.map { " \($0.key)=\"\($0.value)\"" }.joined()
        return "<\(tag)\(attrs)>\(innerHTML)</\(tag)>"
    }

    func attr(_ name: String) -> String? { attributes[name.lowercased()] }
}

enum HTMLParser {
    private static let voidTags: Set<String> = [
        "area", "base", "br", "col", "embed", "hr", "img", "input",
        "link", "meta", "param", "source", "track", "wbr",
    ]

    static func parse(_ html: String) -> HTMLNode {
        let root = HTMLNode(kind: .document)
        root.tag = "#document"
        var stack: [HTMLNode] = [root]
        var i = html.startIndex

        func appendText(_ raw: String) {
            let decoded = decodeEntities(raw)
            guard !decoded.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    || decoded.contains("\n") else { return }
            let node = HTMLNode(kind: .text)
            node.text = decoded
            node.parent = stack.last
            stack.last?.children.append(node)
        }

        while i < html.endIndex {
            if html[i] == "<" {
                // 注释 / doctype
                if html[i...].hasPrefix("<!--") {
                    if let end = html.range(of: "-->", range: i..<html.endIndex) {
                        i = end.upperBound
                    } else { break }
                    continue
                }
                guard let close = html.range(of: ">", range: i..<html.endIndex) else { break }
                let inside = String(html[html.index(after: i)..<close.lowerBound])
                i = close.upperBound
                let trimmed = inside.trimmingCharacters(in: .whitespaces)
                if trimmed.hasPrefix("!") || trimmed.hasPrefix("?") { continue }

                if trimmed.hasPrefix("/") {
                    // 结束标签：弹栈到匹配
                    let name = trimmed.dropFirst()
                        .split(whereSeparator: { $0.isWhitespace }).first
                        .map { String($0).lowercased() } ?? ""
                    if let idx = stack.lastIndex(where: { $0.tag == name }), idx > 0 {
                        stack.removeSubrange(idx...)
                    }
                    continue
                }

                let selfClosing = trimmed.hasSuffix("/")
                let body = selfClosing ? String(trimmed.dropLast()) : trimmed
                let (name, attrs) = parseTag(body)
                guard !name.isEmpty else { continue }
                let node = HTMLNode(kind: .element)
                node.tag = name
                node.attributes = attrs
                node.parent = stack.last
                stack.last?.children.append(node)

                if name == "script" || name == "style" {
                    // 跳过脚本/样式内容
                    if let end = html.range(of: "</\(name)>",
                                            options: .caseInsensitive,
                                            range: i..<html.endIndex) {
                        i = end.upperBound
                    }
                    continue
                }
                if !selfClosing && !voidTags.contains(name) {
                    stack.append(node)
                }
            } else {
                let next = html.range(of: "<", range: i..<html.endIndex)?.lowerBound
                    ?? html.endIndex
                appendText(String(html[i..<next]))
                i = next
            }
        }
        return root
    }

    private static func parseTag(_ body: String) -> (String, [String: String]) {
        var attrs: [String: String] = [:]
        let scanner = Scanner(string: body)
        scanner.charactersToBeSkipped = .whitespaces
        let name = scanner.scanUpToCharacters(from: .whitespacesAndNewlines)?
            .lowercased() ?? ""
        while !scanner.isAtEnd {
            guard let attrName = scanner.scanUpToCharacters(
                from: CharacterSet(charactersIn: "= \t\n")) else { break }
            _ = scanner.scanString("=")
            var value = ""
            if scanner.scanString("\"") != nil {
                value = scanner.scanUpToString("\"") ?? ""
                _ = scanner.scanString("\"")
            } else if scanner.scanString("'") != nil {
                value = scanner.scanUpToString("'") ?? ""
                _ = scanner.scanString("'")
            } else {
                value = scanner.scanUpToCharacters(from: .whitespacesAndNewlines) ?? ""
            }
            if !attrName.isEmpty {
                attrs[attrName.lowercased()] = decodeEntities(value)
            }
        }
        return (name, attrs)
    }

    static func decodeEntities(_ text: String) -> String {
        var result = text
        // &amp; 必须最后解，否则 &amp;nbsp; 会被二次解码
        let map = [("&lt;", "<"), ("&gt;", ">"), ("&quot;", "\""),
                   ("&#39;", "'"), ("&apos;", "'"), ("&nbsp;", " "),
                   ("&amp;", "&")]
        for (k, v) in map { result = result.replacingOccurrences(of: k, with: v) }
        // &#x4e2d; 十六进制实体
        if let regex = try? NSRegularExpression(pattern: "&#[xX]([0-9a-fA-F]+);") {
            let ns = result as NSString
            var out = ""
            var last = 0
            for match in regex.matches(in: result, range: NSRange(location: 0, length: ns.length)) {
                out += ns.substring(with: NSRange(location: last,
                                                  length: match.range.location - last))
                if let code = UInt32(ns.substring(with: match.range(at: 1)), radix: 16),
                   let scalar = UnicodeScalar(code) {
                    out += String(scalar)
                }
                last = match.range.location + match.range.length
            }
            out += ns.substring(from: last)
            result = out
        }
        // &#12345; 数字实体
        if let regex = try? NSRegularExpression(pattern: "&#(\\d+);") {
            let ns = result as NSString
            var out = ""
            var last = 0
            for match in regex.matches(in: result, range: NSRange(location: 0, length: ns.length)) {
                out += ns.substring(with: NSRange(location: last,
                                                  length: match.range.location - last))
                if let code = UInt32(ns.substring(with: match.range(at: 1))),
                   let scalar = UnicodeScalar(code) {
                    out += String(scalar)
                }
                last = match.range.location + match.range.length
            }
            out += ns.substring(from: last)
            result = out
        }
        return result
    }
}
