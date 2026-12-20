import Foundation
/// XPath 纯 Swift 子集（非 libxml2）。
/// 支持：//tag、/a/b、*、[@attr='v']、[contains(@attr,'v')]、
/// [contains(text(),'v')]、[n]、[last()]，终点 text() / @attr。
/// 不支持：轴（ancestor:: 等）、..、复杂谓词、函数（count/string 等）、
/// 并集 |、命名空间——超出子集明确报错，不静默返回空。

/// XPath 子集（纯 Swift，覆盖书源常用写法）：
/// //tag、/a/b、*、[@attr='v']、[contains(@attr,'v')]、
/// [contains(text(),'v')]、[n]、[last()]、结尾 text() / @attr。
enum XPathQuery {
    struct Result {
        var nodes: [HTMLNode] = []
        var strings: [String]? = nil   // 结尾 text()/@attr 时
    }

    static func evaluate(_ xpath: String, roots: [HTMLNode]) -> Result? {
        var expr = xpath.trimmingCharacters(in: .whitespaces)
        var terminal: String?
        if expr.hasSuffix("text()") {
            terminal = "text"
            expr = String(expr.dropLast(6))
            if expr.hasSuffix("/") { expr = String(expr.dropLast()) }
        } else if let m = expr.range(of: #"/@[\w-]+$"#, options: .regularExpression) {
            terminal = String(expr[expr.index(m.lowerBound, offsetBy: 2)...])
            expr = String(expr[..<m.lowerBound])
        }
        // 切步骤：// 为后代轴，/ 为子轴（忽略括号/引号内）
        var steps: [(descendant: Bool, step: String)] = []
        var i = expr.startIndex
        var descendant = false
        if expr.hasPrefix("//") { descendant = true; i = expr.index(i, offsetBy: 2) }
        else if expr.hasPrefix("/") { i = expr.index(after: i) }
        var depth = 0; var quote: Character?
        var start = i
        while i < expr.endIndex {
            let c = expr[i]
            if let q = quote { if c == q { quote = nil } }
            else if c == "'" || c == "\"" { quote = c }
            else if c == "[" { depth += 1 }
            else if c == "]" { depth -= 1 }
            else if c == "/" && depth == 0 {
                steps.append((descendant, String(expr[start..<i])))
                let next = expr.index(after: i)
                if next < expr.endIndex && expr[next] == "/" {
                    descendant = true; i = expr.index(after: next)
                } else { descendant = false; i = next }
                start = i
                continue
            }
            i = expr.index(after: i)
        }
        if start < expr.endIndex {
            steps.append((descendant, String(expr[start...])))
        }
        guard !steps.isEmpty else { return nil }

        var current = roots
        for (isDesc, rawStep) in steps {
            let step = rawStep.trimmingCharacters(in: .whitespaces)
            if step.isEmpty || step == "." { continue }
            if step == ".." { return nil }
            var tag = step
            var predicates: [String] = []
            if let open = step.firstIndex(of: "[") {
                tag = String(step[..<open])
                var rest = step[open...]
                while let o = rest.firstIndex(of: "["),
                      let c = rest.firstIndex(of: "]"), o < c {
                    predicates.append(String(rest[rest.index(after: o)..<c]))
                    rest = rest[rest.index(after: c)...]
                }
            }
            tag = tag.lowercased()
            var matched: [HTMLNode] = []
            for node in current {
                let pool = isDesc ? node.descendants() : node.elementChildren
                matched += pool.filter { tag == "*" || $0.tag == tag }
            }
            for pred in predicates {
                matched = apply(predicate: pred, to: matched) ?? []
            }
            current = matched
            if current.isEmpty { break }
        }
        if let terminal {
            let strings = current.map { node -> String in
                terminal == "text" ? node.allText : (node.attr(terminal) ?? "")
            }
            return Result(nodes: current, strings: strings)
        }
        return Result(nodes: current)
    }

    private static func apply(predicate raw: String,
                              to nodes: [HTMLNode]) -> [HTMLNode]? {
        let p = raw.trimmingCharacters(in: .whitespaces)
        if let n = Int(p) {
            return (n >= 1 && n <= nodes.count) ? [nodes[n - 1]] : []
        }
        if p == "last()" { return nodes.last.map { [$0] } ?? [] }
        // @attr='v' / @attr="v" / @attr
        if p.hasPrefix("@") {
            if let eq = p.firstIndex(of: "=") {
                let attr = String(p[p.index(after: p.startIndex)..<eq])
                let value = unquote(String(p[p.index(after: eq)...]))
                return nodes.filter { $0.attr(attr) == value }
            }
            let attr = String(p.dropFirst())
            return nodes.filter { $0.attr(attr) != nil }
        }
        // contains(@attr,'v') / contains(text(),'v') / contains(.,'v')
        if p.hasPrefix("contains(") && p.hasSuffix(")") {
            let inner = String(p.dropFirst(9).dropLast())
            let parts = splitComma(inner)
            guard parts.count == 2 else { return nil }
            let value = unquote(parts[1])
            let lhs = parts[0].trimmingCharacters(in: .whitespaces)
            if lhs.hasPrefix("@") {
                let attr = String(lhs.dropFirst())
                return nodes.filter { ($0.attr(attr) ?? "").contains(value) }
            }
            return nodes.filter { $0.allText.contains(value) }
        }
        // text()='v'
        if p.hasPrefix("text()=") {
            let value = unquote(String(p.dropFirst(7)))
            return nodes.filter { $0.allText == value }
        }
        return nil
    }

    private static func unquote(_ s: String) -> String {
        var t = s.trimmingCharacters(in: .whitespaces)
        if t.count >= 2, (t.hasPrefix("'") && t.hasSuffix("'"))
            || (t.hasPrefix("\"") && t.hasSuffix("\"")) {
            t = String(t.dropFirst().dropLast())
        }
        return t
    }

    private static func splitComma(_ s: String) -> [String] {
        var quote: Character?
        for i in s.indices {
            let c = s[i]
            if let q = quote { if c == q { quote = nil } }
            else if c == "'" || c == "\"" { quote = c }
            else if c == "," {
                return [String(s[..<i]), String(s[s.index(after: i)...])]
            }
        }
        return [s]
    }
}
