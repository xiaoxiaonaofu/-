import Foundation

/// 规则解析上下文：一份响应要么是 HTML，要么是 JSON。
enum RuleContext {
    case html(HTMLNode)
    case json(Any)

    /// 上下文的原始文本（@js 的 result 注入用）。
    var rawString: String {
        switch self {
        case .html(let node): return node.outerHTML
        case .json(let value):
            if let data = try? JSONSerialization.data(withJSONObject: value),
               let text = String(data: data, encoding: .utf8) { return text }
            return "\(value)"
        }
    }

    static func from(_ raw: String) -> RuleContext {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("{") || trimmed.hasPrefix("["),
           let data = trimmed.data(using: .utf8),
           let obj = try? JSONSerialization.jsonObject(with: data) {
            return .json(obj)
        }
        return .html(HTMLParser.parse(raw))
    }
}

/// 字段级容错：失败记 issue 并返回 nil，绝不抛断整条链路。
final class IssueCollector {
    private(set) var issues: [CompatibilityIssue] = []
    func add(field: String, reason: String) {
        let issue = CompatibilityIssue(field: field, reason: reason)
        if !issues.contains(where: { $0.id == issue.id }) { issues.append(issue) }
    }
}

final class PutBox { var values: [String: String] = [:] }

struct RuleEngine {
    let putBox = PutBox()
    var baseURL: String
    var variables: [String: String] = [:]     // key / page
    let collector: IssueCollector
    /// @js 执行器：(脚本, result 注入值, 字段名) -> 返回字符串。
    /// 由 LegadoEngine 按书源注入 JSEngine；nil 表示该源无 JS 规则。
    var jsRunner: ((String, String, String) -> String?)?

    // MARK: 入口

    /// 取字符串列表（搜索字段、目录字段、正文等）。
    func strings(rule: String?, field: String, in context: RuleContext) -> [String] {
        guard let rule, !rule.trimmingCharacters(in: .whitespaces).isEmpty else {
            collector.add(field: field, reason: "规则缺失")
            return []
        }
        return evaluate(rule: rule, field: field, in: context)
    }

    func firstString(rule: String?, field: String, in context: RuleContext) -> String? {
        strings(rule: rule, field: field, in: context).first
    }

    /// 取元素列表（bookList / chapterList）。JSON 源返回 JSON 子上下文。
    func elements(rule: String?, field: String, in context: RuleContext) -> [RuleContext] {
        guard let rule, !rule.trimmingCharacters(in: .whitespaces).isEmpty else {
            collector.add(field: field, reason: "规则缺失")
            return []
        }
        let prepared = prepare(rule, field: field)
        guard let prepared else { return [] }
        if let jsRange = prepared.range(of: "@js:") {
            // bookList@js:脚本返回 JSON 数组/HTML 文本，再拆成元素列表
            let prefix = String(prepared[..<jsRange.lowerBound])
                .trimmingCharacters(in: .whitespaces)
            let script = String(prepared[jsRange.upperBound...])
            let resultValue = prefix.isEmpty
                ? context.rawString
                : evaluate(rule: prefix, field: field, in: context)
                    .joined(separator: "\n")
            guard let jsRunner,
                  let output = jsRunner(script, resultValue, field),
                  !output.isEmpty else {
                if jsRunner == nil {
                    collector.add(field: field, reason: "@js 规则但 JS 引擎未接入")
                }
                return []
            }
            let parsed = RuleContext.from(output)
            if case .json(let value) = parsed {
                if let array = value as? [Any] { return array.map { .json($0) } }
                return [.json(value)]
            }
            return [parsed]
        }
        // && / || 对列表同样适用：|| 取第一个非空
        if prepared.contains("||") {
            for part in splitTopLevel(prepared, by: "||") {
                let result = elementsSingle(rule: part, field: field, in: context)
                if !result.isEmpty { return result }
            }
            return []
        }
        return splitTopLevel(prepared, by: "&&").flatMap {
            elementsSingle(rule: $0, field: field, in: context)
        }
    }

    // MARK: 预处理：变量、净化、不支持语法

    private func prepare(_ rule: String, field: String) -> String? {
        var text = rule.trimmingCharacters(in: .whitespacesAndNewlines)
        for (k, v) in variables {
            text = text.replacingOccurrences(of: "{{\(k)}}", with: v)
        }
        // <js>...</js> 形式统一成 @js:
        if text.contains("<js>") {
            text = text.replacingOccurrences(of: "<js>", with: "@js:")
                .replacingOccurrences(of: "</js>", with: "")
        }
        return text
    }

    private func evaluate(rule: String, field: String, in context: RuleContext) -> [String] {
        guard var prepared = prepare(rule, field: field) else { return [] }
        // @put:{"key":"规则"} 存变量，@get:{key} 取变量
        if let range = prepared.range(of: "@put:") {
            let tail = String(prepared[range.upperBound...])
            if let open = tail.firstIndex(of: "{"),
               let close = tail.lastIndex(of: "}"),
               let data = String(tail[open...close]).data(using: .utf8),
               let obj = try? JSONSerialization.jsonObject(with: data)
                    as? [String: String] {
                for (k, v) in obj {
                    putBox.values[k] = evaluate(rule: v, field: field,
                                                in: context).first ?? ""
                }
            }
            prepared = String(prepared[..<range.lowerBound])
                .trimmingCharacters(in: .whitespaces)
            if prepared.isEmpty { return [] }
        }
        if prepared.contains("@get:") {
            for (k, v) in putBox.values {
                prepared = prepared.replacingOccurrences(
                    of: "@get:{\(k)}", with: v)
            }
        }
        // ##正则##替换 净化（可只有 ##正则 表示删除）
        var main = prepared
        var purify: (regex: String, replacement: String)?
        if let range = prepared.range(of: "##") {
            main = String(prepared[..<range.lowerBound])
            let rest = String(prepared[range.upperBound...])
            let parts = rest.components(separatedBy: "##")
            purify = (parts.first ?? "", parts.count > 1 ? parts[1] : "")
        }
        var values: [String]
        if let jsRange = main.range(of: "@js:") {
            // 规则@js:脚本 —— 前半段结果注入 result；纯 @js: 时 result 为原始响应
            let prefix = String(main[..<jsRange.lowerBound])
                .trimmingCharacters(in: .whitespaces)
            let script = String(main[jsRange.upperBound...])
            let resultValue = prefix.isEmpty
                ? context.rawString
                : evaluate(rule: prefix, field: field, in: context)
                    .joined(separator: "\n")
            if let jsRunner, let output = jsRunner(script, resultValue, field) {
                values = [output]
            } else {
                if jsRunner == nil {
                    collector.add(field: field, reason: "@js 规则但 JS 引擎未接入")
                }
                values = []
            }
        } else if main.contains("||") {
            values = []
            for part in splitTopLevel(main, by: "||") {
                let result = evaluateSingle(rule: part, field: field, in: context)
                if result.contains(where: { !$0.isEmpty }) { values = result; break }
            }
        } else if main.contains("&&") {
            values = splitTopLevel(main, by: "&&").flatMap {
                evaluateSingle(rule: $0, field: field, in: context)
            }
        } else {
            values = evaluateSingle(rule: main, field: field, in: context)
        }
        if let purify, !purify.regex.isEmpty {
            values = values.map {
                $0.replacingOccurrences(of: purify.regex, with: purify.replacement,
                                        options: .regularExpression)
            }
        }
        return values.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
    }

    private func splitTopLevel(_ text: String, by separator: String) -> [String] {
        // 第一层不处理括号/引号内的分隔符，书源规则里极少出现。
        text.components(separatedBy: separator)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
    }

    // MARK: 单条规则

    private func fillTemplate(_ rule: String, field: String,
                              in context: RuleContext) -> String? {
        var text = rule
        for pattern in ["\\{\\{(\\$[^}]*)\\}\\}",
                        "(?<!\\{)\\{(\\$[^}]*)\\}(?!\\})"] {
            guard let regex = try? NSRegularExpression(pattern: pattern)
            else { continue }
            let matches = regex.matches(
                in: text, range: NSRange(text.startIndex..., in: text))
            for match in matches.reversed() {
                guard let whole = Range(match.range, in: text),
                      let inner = Range(match.range(at: 1), in: text)
                else { continue }
                var value = ""
                for part in String(text[inner])
                    .components(separatedBy: "||") {
                    let v = jsonPath(
                        part.trimmingCharacters(in: .whitespaces),
                        field: field, in: context)
                        .first.map(stringify) ?? ""
                    if !v.isEmpty { value = v; break }
                }
                text.replaceSubrange(whole, with: value)
            }
        }
        return text.contains("{") && text.contains("$") ? nil : text
    }

    private func evaluateSingle(rule: String, field: String,
                                in context: RuleContext) -> [String] {
        var rule = rule.trimmingCharacters(in: .whitespaces)
        // {{$.path}} 变量式 JSONPath
        if rule.hasPrefix("{{") && rule.hasSuffix("}}") {
            let inner = String(rule.dropFirst(2).dropLast(2))
            if inner.hasPrefix("$") {
                return jsonPath(inner, field: field, in: context).map(stringify)
            }
            collector.add(field: field, reason: "变量 {{\(inner)}} 不支持")
            return []
        }
        if rule.hasPrefix("@json:") {
            rule = String(rule.dropFirst(6))
            return jsonPath(rule, field: field, in: context).map(stringify)
        }
        // 模板式规则：{{$.id}} 与 {$.id} 两种括号都替换，支持 || 默认值
        if rule.contains("{") && rule.contains("$") {
            if let filled = fillTemplate(rule, field: field, in: context) {
                return [filled]
            }
        }
        if rule.hasPrefix("@css:") {
            return cssStrings(rule: String(rule.dropFirst(5)), field: field, in: context)
        }
        if rule.hasPrefix("@xpath:") {
            guard case .html(let root) = context else {
                collector.add(field: field, reason: "XPath 规则用于 JSON 响应")
                return []
            }
            guard let result = XPathQuery.evaluate(
                String(rule.dropFirst(7)), roots: [root]) else {
                collector.add(field: field,
                              reason: "该源使用 XPath 规则，当前版本不支持该写法")
                return []
            }
            if let strings = result.strings { return strings }
            return result.nodes.map { value(of: $0, getter: nil) }
        }
        if rule.hasPrefix("$") {
            return jsonPath(rule, field: field, in: context).map(stringify)
        }
        // JSON 上下文的裸键名规则（title、url）按 $.键 处理
        if case .json = context {
            if rule.range(of: "^[A-Za-z_]\\w*$", options: .regularExpression) != nil {
                return jsonPath("$." + rule, field: field, in: context).map(stringify)
            }
            collector.add(field: field, reason: "定位符规则用于 JSON 响应")
            return []
        }
        // 默认 Legado 定位符语法
        guard case .html(let root) = context else { return [] }
        let (nodes, getter) = locate(rule: rule, field: field, roots: [root])
        return nodes.map { value(of: $0, getter: getter) }
    }

    private func elementsSingle(rule: String, field: String,
                                in context: RuleContext) -> [RuleContext] {
        var rule = rule.trimmingCharacters(in: .whitespaces)
        if rule.hasPrefix("@json:") { rule = String(rule.dropFirst(6)) }
        if rule.hasPrefix("$") {
            return jsonPath(rule, field: field, in: context).map { .json($0) }
        }
        if rule.hasPrefix("@xpath:") {
            guard case .html(let root) = context else { return [] }
            guard let result = XPathQuery.evaluate(
                String(rule.dropFirst(7)), roots: [root]) else {
                collector.add(field: field,
                              reason: "该源使用 XPath 规则，当前版本不支持该写法")
                return []
            }
            return result.nodes.map { .html($0) }
        }
        if rule.hasPrefix("@css:") {
            guard case .html(let root) = context else { return [] }
            let (selector, _) = splitGetter(String(rule.dropFirst(5)))
            return CSSSelector.select(selector, roots: [root]).map { .html($0) }
        }
        guard case .html(let root) = context else {
            collector.add(field: field, reason: "定位符规则用于 JSON 响应")
            return []
        }
        let (nodes, _) = locate(rule: rule, field: field, roots: [root])
        return nodes.map { .html($0) }
    }

    // MARK: Legado 定位符

    private static let getters: Set<String> = [
        "text", "html", "href", "src", "ownText", "content",
    ]

    /// 返回命中的节点与取值方式。最后一段若是已知 getter 或属性名则作取值。
    private func locate(rule: String, field: String,
                        roots: [HTMLNode]) -> ([HTMLNode], String?) {
        var segments = rule.components(separatedBy: "@")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        var getter: String?
        if let last = segments.last,
           Self.getters.contains(last)
            || (!last.contains(".") && !last.contains("[")
                && segments.count > 1
                && !["children"].contains(last)
                && roots.first?.descendants().contains(where: { $0.attr(last) != nil }) == true) {
            getter = segments.removeLast()
        }
        var current = roots
        for segment in segments {
            current = applyLocator(segment, to: current, field: field)
            if current.isEmpty { break }
        }
        if current.isEmpty {
            collector.add(field: field, reason: "规则未命中：\(rule)")
        }
        return (current, getter)
    }

    private func applyLocator(_ segment: String, to nodes: [HTMLNode],
                              field: String) -> [HTMLNode] {
        // 索引后缀：[0:2] / [0,2] / [!0] / .0 / .-1
        var body = segment
        var indexSpec: String?
        if let open = segment.firstIndex(of: "["),
           segment.hasSuffix("]") {
            body = String(segment[..<open])
            indexSpec = String(segment[segment.index(after: open)..<segment.index(before: segment.endIndex)])
        }

        var matched: [HTMLNode] = []
        if body == "children" || body.hasPrefix("children.") {
            if indexSpec == nil, body.hasPrefix("children.") {
                indexSpec = String(body.dropFirst("children.".count))
            }
            matched = nodes.flatMap(\.elementChildren)
        } else if body.hasPrefix("class.") || body.hasPrefix("id.")
                    || body.hasPrefix("tag.") || body.hasPrefix("text.") {
            let kind = String(body.prefix(while: { $0 != "." }))
            var rest = String(body.dropFirst(kind.count + 1))
            // .N / .-N 索引后缀（class 名本身不含点）
            if indexSpec == nil, let dot = rest.lastIndex(of: ".") {
                let suffix = String(rest[rest.index(after: dot)...])
                if Int(suffix) != nil {
                    indexSpec = suffix
                    rest = String(rest[..<dot])
                }
            }
            for node in nodes {
                let pool = node.descendants()
                switch kind {
                case "class":
                    let wanted = rest.split(separator: " ").map(String.init)
                    matched += pool.filter { node in
                        let classes = Set((node.attr("class") ?? "")
                            .split(separator: " ").map(String.init))
                        return !wanted.isEmpty
                            && wanted.allSatisfy(classes.contains)
                    }
                case "id":
                    matched += pool.filter { $0.attr("id") == rest }
                case "tag":
                    matched += pool.filter { $0.tag == rest.lowercased() }
                case "text":
                    let hits = pool.filter { $0.allText.contains(rest) }
                    // 只留最深层命中，避免祖先重复
                    matched += hits.filter { hit in
                        !hits.contains { other in
                            other !== hit && isDescendant(other, of: hit)
                        }
                    }
                default: break
                }
            }
        } else {
            // 裸标签名
            let tag = body.lowercased()
            matched = nodes.flatMap { $0.descendants().filter { $0.tag == tag } }
        }
        // 去重保序
        var seen = Set<ObjectIdentifier>()
        matched = matched.filter { seen.insert(ObjectIdentifier($0)).inserted }
        if let indexSpec {
            matched = applyIndex(indexSpec, to: matched)
        }
        return matched
    }

    private func isDescendant(_ node: HTMLNode, of ancestor: HTMLNode) -> Bool {
        var current = node.parent
        while let c = current {
            if c === ancestor { return true }
            current = c.parent
        }
        return false
    }

    private func applyIndex(_ spec: String, to nodes: [HTMLNode]) -> [HTMLNode] {
        func normalize(_ i: Int) -> Int { i < 0 ? nodes.count + i : i }
        if spec.hasPrefix("!") {
            let excluded = Set(spec.dropFirst().split(separator: ",")
                .compactMap { Int($0.trimmingCharacters(in: .whitespaces)) }
                .map(normalize))
            return nodes.enumerated().filter { !excluded.contains($0.offset) }.map(\.element)
        }
        if spec.contains(":") {
            let parts = spec.split(separator: ":", omittingEmptySubsequences: false)
            let start = parts.first.flatMap { Int($0) }.map(normalize) ?? 0
            let end = (parts.count > 1 ? Int(parts[1]) : nil).map(normalize) ?? nodes.count
            let lo = max(0, min(start, nodes.count))
            let hi = max(lo, min(end, nodes.count))
            return Array(nodes[lo..<hi])
        }
        let indexes = spec.split(separator: ",")
            .compactMap { Int($0.trimmingCharacters(in: .whitespaces)) }
            .map(normalize)
        return indexes.compactMap { nodes.indices.contains($0) ? nodes[$0] : nil }
    }

    private func value(of node: HTMLNode, getter: String?) -> String {
        switch getter {
        case "text", nil: return node.allText
        case "html", "content": return node.innerHTML
        case "ownText": return node.ownText
        case "href", "src":
            let raw = node.attr(getter!) ?? ""
            return URLResolver.resolve(raw, base: baseURL)?.absoluteString ?? raw
        case .some(let attr):
            let raw = node.attr(attr) ?? ""
            if attr.hasSuffix("src") || attr.hasSuffix("href") {
                return URLResolver.resolve(raw, base: baseURL)?.absoluteString ?? raw
            }
            return raw
        }
    }

    // MARK: @css:

    private func splitGetter(_ rule: String) -> (String, String?) {
        // 形如 div.book a@text / a.title@href；@ 后是 getter 或属性名
        guard let at = rule.lastIndex(of: "@") else { return (rule, nil) }
        let tail = String(rule[rule.index(after: at)...])
        if Self.getters.contains(tail)
            || tail.allSatisfy({ $0.isLetter || $0 == "-" || $0 == "_" }) {
            return (String(rule[..<at]), tail)
        }
        return (rule, nil)
    }

    private func cssStrings(rule: String, field: String,
                            in context: RuleContext) -> [String] {
        guard case .html(let root) = context else {
            collector.add(field: field, reason: "@css: 规则用于 JSON 响应")
            return []
        }
        let (selector, getter) = splitGetter(rule)
        let nodes = CSSSelector.select(selector, roots: [root])
        if nodes.isEmpty {
            collector.add(field: field, reason: "CSS 未命中：\(selector)")
        }
        return nodes.map { value(of: $0, getter: getter) }
    }

    // MARK: @json: JSONPath 子集
    // 支持 $.a.b、$.a[0]、$.a[*]、$..title、$['a']；过滤器 [?(...)] 不支持。

    func jsonPath(_ path: String, field: String, in context: RuleContext) -> [Any] {
        guard case .json(let root) = context else {
            collector.add(field: field, reason: "JSONPath 规则用于 HTML 响应")
            return []
        }
        if path.contains("[?(") {
            collector.add(field: field, reason: "JSONPath 过滤器第一层不支持")
            return []
        }
        var current: [Any] = [root]
        var rest = path
        if rest.hasPrefix("$") { rest = String(rest.dropFirst()) }
        while !rest.isEmpty {
            if rest.hasPrefix("..") {
                rest = String(rest.dropFirst(2))
                let key = String(rest.prefix(while: { $0 != "." && $0 != "[" }))
                rest = String(rest.dropFirst(key.count))
                current = current.flatMap { recursiveValues($0, key: key) }
            } else if rest.hasPrefix(".") {
                rest = String(rest.dropFirst())
                if rest.hasPrefix("[") {
                    continue   // $. [*] / $. [0] 形式，交给下一轮括号分支
                } else if rest.hasPrefix("*") {
                    rest = String(rest.dropFirst())
                    current = current.flatMap { childrenValues($0) }
                } else {
                    let key = String(rest.prefix(while: { $0 != "." && $0 != "[" }))
                    rest = String(rest.dropFirst(key.count))
                    current = current.compactMap { ($0 as? [String: Any])?[key] }
                }
            } else if rest.hasPrefix("[") {
                guard let close = rest.firstIndex(of: "]") else { break }
                let inner = String(rest[rest.index(after: rest.startIndex)..<close])
                rest = String(rest[rest.index(after: close)...])
                if inner == "*" {
                    current = current.flatMap { childrenValues($0) }
                } else if let idx = Int(inner) {
                    current = current.compactMap { value in
                        guard let array = value as? [Any] else { return nil }
                        let i = idx < 0 ? array.count + idx : idx
                        return array.indices.contains(i) ? array[i] : nil
                    }
                } else {
                    let key = inner.trimmingCharacters(
                        in: CharacterSet(charactersIn: "'\""))
                    current = current.compactMap { ($0 as? [String: Any])?[key] }
                }
            } else {
                collector.add(field: field, reason: "JSONPath 无法解析：\(path)")
                return []
            }
        }
        if current.isEmpty {
            collector.add(field: field, reason: "JSONPath 未命中：\(path)")
        }
        return current
    }

    private func childrenValues(_ value: Any) -> [Any] {
        if let array = value as? [Any] { return array }
        if let dict = value as? [String: Any] {
            let keys = dict.keys.sorted { a, b in
                if let x = Int(a), let y = Int(b) { return x < y }
                return a < b
            }
            return keys.compactMap { dict[$0] }
        }
        return []
    }

    private func recursiveValues(_ value: Any, key: String) -> [Any] {
        var out: [Any] = []
        if let dict = value as? [String: Any] {
            if let hit = dict[key] { out.append(hit) }
            for k in dict.keys.sorted() {
                if let v = dict[k] { out += recursiveValues(v, key: key) }
            }
        } else if let array = value as? [Any] {
            for item in array { out += recursiveValues(item, key: key) }
        }
        return out
    }

    func stringify(_ value: Any) -> String {
        switch value {
        case let s as String: return s
        case let n as NSNumber: return n.stringValue
        case is NSNull: return ""
        default:
            if let data = try? JSONSerialization.data(withJSONObject: value),
               let text = String(data: data, encoding: .utf8) {
                return text
            }
            return "\(value)"
        }
    }
}

// MARK: - CSS 选择器子集
// 支持 tag、.class、#id、[attr]、[attr=v]、[attr*=v]、后代、子代 >、
// :first-child、:last-child、:nth-child(n)、逗号分组、*。

enum CSSSelector {
    static func select(_ selector: String, roots: [HTMLNode]) -> [HTMLNode] {
        var out: [HTMLNode] = []
        for group in selector.split(separator: ",") {
            out += selectGroup(String(group).trimmingCharacters(in: .whitespaces),
                               roots: roots)
        }
        var seen = Set<ObjectIdentifier>()
        return out.filter { seen.insert(ObjectIdentifier($0)).inserted }
    }

    private static func selectGroup(_ selector: String,
                                    roots: [HTMLNode]) -> [HTMLNode] {
        // 切分组合子：> 或空白（括号内不切）
        var parts: [(combinator: String, simple: String)] = []
        var current = ""
        var depth = 0
        var combinator = " "
        var chars = Array(selector)
        chars.append(" ")
        for ch in chars {
            if ch == "[" { depth += 1 }
            if ch == "]" { depth -= 1 }
            if depth == 0 && (ch == ">" || ch.isWhitespace) {
                let simple = current.trimmingCharacters(in: .whitespaces)
                if !simple.isEmpty {
                    parts.append((combinator, simple))
                    current = ""
                    combinator = " "
                }
                if ch == ">" { combinator = ">" }
            } else {
                current.append(ch)
            }
        }
        var nodes = roots
        for (index, part) in parts.enumerated() {
            let pool: [HTMLNode]
            if index == 0 {
                pool = nodes.flatMap { [$0] + $0.descendants() }
                    .filter { $0.kind == .element }
            } else if part.combinator == ">" {
                pool = nodes.flatMap(\.elementChildren)
            } else {
                pool = nodes.flatMap { $0.descendants() }
            }
            nodes = pool.filter { matches($0, simple: part.simple) }
            if nodes.isEmpty { break }
        }
        return nodes
    }

    private static func matches(_ node: HTMLNode, simple: String) -> Bool {
        var rest = simple
        // :nth-child(n) / :first-child / :last-child
        if let colon = rest.firstIndex(of: ":") {
            let pseudo = String(rest[rest.index(after: colon)...])
            rest = String(rest[..<colon])
            let siblings = node.parent?.elementChildren ?? [node]
            guard let position = siblings.firstIndex(where: { $0 === node }) else {
                return false
            }
            switch pseudo {
            case "first-child": if position != 0 { return false }
            case "last-child": if position != siblings.count - 1 { return false }
            default:
                if pseudo.hasPrefix("nth-child("),
                   let n = Int(pseudo.dropFirst(10).dropLast()) {
                    if position + 1 != n { return false }
                } else { return false }
            }
        }
        // [attr] / [attr=v] / [attr*=v]
        while let open = rest.firstIndex(of: "["),
              let close = rest.firstIndex(of: "]"), open < close {
            let inner = String(rest[rest.index(after: open)..<close])
            rest = String(rest[..<open]) + String(rest[rest.index(after: close)...])
            if let star = inner.range(of: "*=") {
                let name = String(inner[..<star.lowerBound])
                let value = String(inner[star.upperBound...])
                    .trimmingCharacters(in: CharacterSet(charactersIn: "'\""))
                guard node.attr(name)?.contains(value) == true else { return false }
            } else if let eq = inner.firstIndex(of: "=") {
                let name = String(inner[..<eq])
                let value = String(inner[inner.index(after: eq)...])
                    .trimmingCharacters(in: CharacterSet(charactersIn: "'\""))
                guard node.attr(name) == value else { return false }
            } else {
                guard node.attr(inner) != nil else { return false }
            }
        }
        // tag / .class / #id 组合
        var tag = ""
        var i = rest.startIndex
        while i < rest.endIndex && rest[i] != "." && rest[i] != "#" {
            tag.append(rest[i])
            i = rest.index(after: i)
        }
        if !tag.isEmpty && tag != "*" && node.tag != tag.lowercased() {
            return false
        }
        while i < rest.endIndex {
            let marker = rest[i]
            i = rest.index(after: i)
            var name = ""
            while i < rest.endIndex && rest[i] != "." && rest[i] != "#" {
                name.append(rest[i])
                i = rest.index(after: i)
            }
            if marker == "." {
                let classes = (node.attr("class") ?? "").split(separator: " ")
                if !classes.contains(Substring(name)) { return false }
            } else if marker == "#" {
                if node.attr("id") != name { return false }
            }
        }
        return true
    }
}
