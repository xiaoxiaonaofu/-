import Foundation
/// XPath 纯 Swift 子集（非 libxml2）。
/// 支持：
/// - 路径：//tag、/a/b、相对 a/b、*、ns:tag（按本地名匹配）、.、..
/// - 轴：child:: descendant:: descendant-or-self:: parent:: ancestor::
///   ancestor-or-self:: following-sibling:: preceding-sibling:: self::
///   following:: preceding:: attribute::
/// - 并集 a | b；括号表达式 (//li)[2]（位置按全局计，
///   普通 //li[2] 按 XPath 语义在每个父节点内计）
/// - 谓词：[@attr='v']、[@attr]、[contains(@attr,'v')]、
///   [contains(text(),'v')]、[starts-with(...)]、[ends-with(...)]、
///   [text()='v']、[normalize-space()='v']、[span]、[span='v']、
///   [span/@href]、[a[contains(@href,'x')]]、[n]、[last()]、
///   [position()>1]、[position()=last()]、[count(span)>1]、
///   [string-length(@title)>3]、and / or / not(...) / 括号组合、
///   比较 = != < > <= >=（数值与字符串）
/// - 终点 text() / @attr；外层函数 string(...) / count(...) /
///   normalize-space(...) / boolean(...)
/// 不支持的轴/函数/谓词明确返回 nil（上层记兼容性 issue），不静默返回空。
enum XPathQuery {
    struct Result {
        var nodes: [HTMLNode] = []
        var strings: [String]? = nil   // 结尾 text()/@attr 或外层函数时
    }

    static func evaluate(_ xpath: String, roots: [HTMLNode]) -> Result? {
        let expr = xpath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !expr.isEmpty else { return nil }

        // 外层函数 string(...) / count(...) / normalize-space(...) / boolean(...)
        for name in ["string", "count", "normalize-space", "boolean"] {
            let prefix = name + "("
            guard expr.hasPrefix(prefix), expr.hasSuffix(")"),
                  matchingParen(in: expr, openAt: expr.index(
                    expr.startIndex, offsetBy: name.count)) == expr.index(before: expr.endIndex)
            else { continue }
            let inner = String(expr.dropFirst(prefix.count).dropLast())
            guard let result = evaluate(inner, roots: roots) else { return nil }
            switch name {
            case "count":
                return Result(nodes: result.nodes,
                              strings: [String(result.strings?.count ?? result.nodes.count)])
            case "boolean":
                let hit = !(result.strings?.first?.isEmpty ?? result.nodes.isEmpty)
                return Result(nodes: result.nodes, strings: [hit ? "true" : "false"])
            default: // string / normalize-space
                let text = result.strings?.first
                    ?? result.nodes.first?.allText ?? ""
                return Result(nodes: result.nodes,
                              strings: [normalizeSpace(text)])
            }
        }

        // 并集：顶层单个 |（括号/中括号/引号外）
        let parts = splitTopLevel(expr, separator: "|")
        if parts.count > 1 {
            var nodes: [HTMLNode] = []
            var strings: [String] = []
            var sawStrings = false
            for part in parts {
                let trimmed = part.trimmingCharacters(in: .whitespaces)
                guard !trimmed.isEmpty,
                      let result = evaluate(trimmed, roots: roots) else { return nil }
                nodes += result.nodes
                if let values = result.strings {
                    sawStrings = true
                    strings += values
                }
            }
            return Result(nodes: dedupe(nodes),
                          strings: sawStrings ? strings : nil)
        }

        // 括号表达式 (expr)[谓词]...[/后续路径]
        if expr.hasPrefix("(") {
            guard let close = matchingParen(in: expr, openAt: expr.startIndex)
            else { return nil }
            let inner = String(expr[expr.index(after: expr.startIndex)..<close])
            var rest = String(expr[expr.index(after: close)...])
                .trimmingCharacters(in: .whitespaces)
            guard var result = evaluate(inner, roots: roots) else { return nil }
            // 紧跟的谓词按全局位置计：(//li)[2]
            while rest.hasPrefix("[") {
                guard let end = matchingBracket(in: rest, openAt: rest.startIndex)
                else { return nil }
                let predicate = String(rest[rest.index(after: rest.startIndex)..<end])
                guard let filtered = applyPredicate(predicate, to: result.nodes,
                                                    globalPosition: true)
                else { return nil }
                if let strings = result.strings, strings.count == result.nodes.count {
                    // 字符串终点再加位置谓词：按节点身份同步裁剪
                    let kept = Set(filtered.map(ObjectIdentifier.init))
                    result.strings = zip(result.nodes, strings)
                        .filter { kept.contains(ObjectIdentifier($0.0)) }
                        .map(\.1)
                }
                result.nodes = filtered
                rest = String(rest[rest.index(after: end)...])
                    .trimmingCharacters(in: .whitespaces)
            }
            if rest.isEmpty { return result }
            guard rest.hasPrefix("/") else { return nil }
            return evaluatePath(rest, roots: result.nodes)
        }

        return evaluatePath(expr, roots: roots)
    }

    // MARK: 路径求值

    private static func evaluatePath(_ rawExpr: String,
                                     roots: [HTMLNode]) -> Result? {
        var expr = rawExpr.trimmingCharacters(in: .whitespaces)
        var terminal: String?
        if expr == "text()" || expr == "string()" {
            return Result(nodes: roots, strings: roots.map(\.allText))
        }
        if expr == "/text()" || expr == "/string()" {
            return Result(nodes: roots, strings: roots.map(\.allText))
        }
        if expr.hasPrefix("/@"), isName(String(expr.dropFirst(2))) {
            let attr = String(expr.dropFirst(2))
            return Result(nodes: roots,
                          strings: roots.map { $0.attr(attr) ?? "" })
        }
        if expr.hasPrefix("@"), isName(String(expr.dropFirst())) {
            let attr = String(expr.dropFirst())
            return Result(nodes: roots,
                          strings: roots.map { $0.attr(attr) ?? "" })
        }
        if expr.hasSuffix("/text()") || expr.hasSuffix("/string()") {
            terminal = "text"
            expr = String(expr.dropLast(expr.hasSuffix("/text()") ? 7 : 9))
        } else if let m = expr.range(of: #"/@[\w-]+$"#, options: .regularExpression) {
            terminal = String(expr[expr.index(m.lowerBound, offsetBy: 2)...])
            expr = String(expr[..<m.lowerBound])
        }
        guard !expr.isEmpty else { return nil }

        // 切步骤：// 为后代轴，/ 为子轴（忽略括号/中括号/引号内）
        var steps: [(descendant: Bool, step: String)] = []
        var i = expr.startIndex
        var descendant = false
        if expr.hasPrefix("//") {
            descendant = true
            i = expr.index(i, offsetBy: 2)
        } else if expr.hasPrefix("/") {
            i = expr.index(after: i)
        } else if expr.hasPrefix(".//") {
            descendant = true
            i = expr.index(i, offsetBy: 3)
        } else if expr.hasPrefix("./") {
            i = expr.index(i, offsetBy: 2)
        }
        var depth = 0
        var parenDepth = 0
        var quote: Character?
        var start = i
        while i < expr.endIndex {
            let c = expr[i]
            if let q = quote {
                if c == q { quote = nil }
            } else if c == "'" || c == "\"" {
                quote = c
            } else if c == "[" {
                depth += 1
            } else if c == "]" {
                depth -= 1
            } else if c == "(" {
                parenDepth += 1
            } else if c == ")" {
                parenDepth -= 1
            } else if c == "/" && depth == 0 && parenDepth == 0 {
                steps.append((descendant, String(expr[start..<i])))
                let next = expr.index(after: i)
                if next < expr.endIndex && expr[next] == "/" {
                    descendant = true
                    i = expr.index(after: next)
                } else {
                    descendant = false
                    i = next
                }
                start = i
                continue
            }
            i = expr.index(after: i)
        }
        if start < expr.endIndex {
            steps.append((descendant, String(expr[start...])))
        }
        guard !steps.isEmpty, depth == 0, parenDepth == 0, quote == nil
        else { return nil }

        var current = roots
        for (index, entry) in steps.enumerated() {
            let step = entry.step.trimmingCharacters(in: .whitespaces)
            guard !step.isEmpty else { return nil }
            let isLast = index == steps.count - 1

            // attribute::href 作为终点
            if step.hasPrefix("attribute::") {
                guard isLast, terminal == nil else { return nil }
                let attr = String(step.dropFirst("attribute::".count))
                guard isName(attr) else { return nil }
                terminal = attr
                break
            }
            if step.hasPrefix("@") {
                guard isLast, terminal == nil,
                      isName(String(step.dropFirst())) else { return nil }
                terminal = String(step.dropFirst())
                break
            }

            // 拆轴 / 节点测试 / 谓词
            var axis = entry.descendant ? "descendant" : "child"
            var nodeTest = step
            if let axisRange = step.range(of: "::") {
                axis = String(step[..<axisRange.lowerBound])
                nodeTest = String(step[axisRange.upperBound...])
                guard knownAxes.contains(axis) else { return nil }
            }
            var predicates: [String] = []
            if let open = nodeTest.firstIndex(of: "[") {
                let tagPart = String(nodeTest[..<open])
                var rest = String(nodeTest[open...])
                while rest.hasPrefix("[") {
                    guard let end = matchingBracket(in: rest,
                                                    openAt: rest.startIndex)
                    else { return nil }
                    predicates.append(
                        String(rest[rest.index(after: rest.startIndex)..<end]))
                    rest = String(rest[rest.index(after: end)...])
                }
                guard rest.isEmpty else { return nil }
                nodeTest = tagPart
            }
            if step == "." || step == ".." {
                axis = step == "." ? "self" : "parent"
                nodeTest = "*"
            }
            guard isNodeTest(nodeTest) else { return nil }

            var matched: [HTMLNode] = []
            for node in current {
                matched += axisPool(axis, of: node)
                    .filter { matchesTag($0, nodeTest) }
            }
            matched = dedupe(matched)
            for predicate in predicates {
                guard let filtered = applyPredicate(predicate, to: matched,
                                                    globalPosition: false)
                else { return nil }
                matched = filtered
            }
            current = matched
            if current.isEmpty && !isLast {
                // 后续步骤在空集上仍为空，但语法需继续校验：
                // 继续循环，空集进空集出即可。
                continue
            }
        }

        if let terminal {
            let strings = current.map { node -> String in
                terminal == "text" ? node.allText : (node.attr(terminal) ?? "")
            }
            return Result(nodes: current, strings: strings)
        }
        return Result(nodes: current)
    }

    private static let knownAxes: Set<String> = [
        "child", "descendant", "descendant-or-self", "parent",
        "ancestor", "ancestor-or-self", "following-sibling",
        "preceding-sibling", "self", "following", "preceding",
    ]

    private static func axisPool(_ axis: String, of node: HTMLNode) -> [HTMLNode] {
        switch axis {
        case "child":
            return node.elementChildren
        case "descendant":
            return node.descendants()
        case "descendant-or-self":
            return (node.kind == .element ? [node] : []) + node.descendants()
        case "self":
            return node.kind == .element ? [node] : []
        case "parent":
            if let parent = node.parent, parent.kind == .element { return [parent] }
            return []
        case "ancestor", "ancestor-or-self":
            var out: [HTMLNode] = axis == "ancestor-or-self" && node.kind == .element
                ? [node] : []
            var current = node.parent
            while let parent = current {
                if parent.kind == .element { out.append(parent) }
                current = parent.parent
            }
            return out
        case "following-sibling", "preceding-sibling":
            guard let parent = node.parent else { return [] }
            let siblings = parent.elementChildren
            guard let index = siblings.firstIndex(where: { $0 === node })
            else { return [] }
            if axis == "following-sibling" {
                return Array(siblings[(index + 1)...])
            }
            // 轴序：最近的在前
            return Array(siblings[..<index].reversed())
        case "following", "preceding":
            var top = node
            while let parent = top.parent { top = parent }
            let all = top.descendants()
            guard let index = all.firstIndex(where: { $0 === node }) else { return [] }
            if axis == "following" {
                let own = Set(node.descendants().map(ObjectIdentifier.init))
                return all[(index + 1)...].filter {
                    !own.contains(ObjectIdentifier($0))
                }
            }
            var ancestors = Set<ObjectIdentifier>()
            var current = node.parent
            while let parent = current {
                ancestors.insert(ObjectIdentifier(parent))
                current = parent.parent
            }
            return all[..<index].filter {
                !ancestors.contains(ObjectIdentifier($0))
            }
        default:
            return []
        }
    }

    private static func matchesTag(_ node: HTMLNode, _ nodeTest: String) -> Bool {
        guard node.kind == .element else { return false }
        if nodeTest == "*" { return true }
        // ns:tag / ns:* 按本地名匹配（HTML 无命名空间）
        let local = nodeTest.split(separator: ":").last.map(String.init) ?? nodeTest
        return local == "*" || node.tag == local.lowercased()
    }

    private static func isNodeTest(_ text: String) -> Bool {
        if text == "*" { return true }
        let parts = text.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 1 || parts.count == 2 else { return false }
        return parts.allSatisfy { $0 == "*" || isName(String($0)) }
    }

    private static func isName(_ text: String) -> Bool {
        guard let first = text.first, first.isLetter || first == "_" else {
            return false
        }
        return text.allSatisfy {
            $0.isLetter || $0.isNumber || $0 == "_" || $0 == "-" || $0 == "."
        }
    }

    private static func dedupe(_ nodes: [HTMLNode]) -> [HTMLNode] {
        var seen = Set<ObjectIdentifier>()
        return nodes.filter { seen.insert(ObjectIdentifier($0)).inserted }
    }

    static func normalizeSpace(_ text: String) -> String {
        text.replacingOccurrences(of: "\\s+", with: " ",
                                  options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: 括号 / 分隔工具

    private static func matchingParen(in text: String,
                                      openAt: String.Index) -> String.Index? {
        matching(in: text, openAt: openAt, open: "(", close: ")")
    }

    private static func matchingBracket(in text: String,
                                        openAt: String.Index) -> String.Index? {
        matching(in: text, openAt: openAt, open: "[", close: "]")
    }

    private static func matching(in text: String, openAt: String.Index,
                                 open: Character, close: Character) -> String.Index? {
        var depth = 0
        var quote: Character?
        var i = openAt
        while i < text.endIndex {
            let c = text[i]
            if let q = quote {
                if c == q { quote = nil }
            } else if c == "'" || c == "\"" {
                quote = c
            } else if c == open {
                depth += 1
            } else if c == close {
                depth -= 1
                if depth == 0 { return i }
            }
            i = text.index(after: i)
        }
        return nil
    }

    private static func splitTopLevel(_ text: String,
                                      separator: Character) -> [String] {
        var parts: [String] = []
        var depth = 0
        var parenDepth = 0
        var quote: Character?
        var start = text.startIndex
        var i = text.startIndex
        while i < text.endIndex {
            let c = text[i]
            if let q = quote {
                if c == q { quote = nil }
            } else if c == "'" || c == "\"" {
                quote = c
            } else if c == "[" {
                depth += 1
            } else if c == "]" {
                depth -= 1
            } else if c == "(" {
                parenDepth += 1
            } else if c == ")" {
                parenDepth -= 1
            } else if c == separator && depth == 0 && parenDepth == 0 {
                parts.append(String(text[start..<i]))
                start = text.index(after: i)
            }
            i = text.index(after: i)
        }
        parts.append(String(text[start...]))
        return parts
    }

    // MARK: 谓词

    /// 谓词求值。含位置语义（[n] / position() / last()）且非全局时
    /// 按父节点分组计数（XPath 语义）；返回 nil 表示不支持该写法。
    private static func applyPredicate(_ raw: String, to nodes: [HTMLNode],
                                       globalPosition: Bool) -> [HTMLNode]? {
        let predicate = raw.trimmingCharacters(in: .whitespaces)
        guard !predicate.isEmpty else { return nil }
        let positional = predicate.range(
            of: #"(position|last)\s*\("#, options: .regularExpression) != nil
            || Int(predicate) != nil
        var groups: [[HTMLNode]] = []
        if positional && !globalPosition {
            var byParent: [ObjectIdentifier?: [HTMLNode]] = [:]
            var order: [ObjectIdentifier?] = []
            for node in nodes {
                let key = node.parent.map(ObjectIdentifier.init)
                if byParent[key] == nil { order.append(key) }
                byParent[key, default: []].append(node)
            }
            groups = order.compactMap { byParent[$0] }
        } else {
            groups = [nodes]
        }
        var matchedIDs = Set<ObjectIdentifier>()
        for group in groups {
            for (index, node) in group.enumerated() {
                var parser = PredicateParser(text: predicate, node: node,
                                             position: index + 1,
                                             size: group.count)
                guard let hit = parser.parse() else { return nil }
                if hit { matchedIDs.insert(ObjectIdentifier(node)) }
            }
        }
        return nodes.filter { matchedIDs.contains(ObjectIdentifier($0)) }
    }

    fileprivate enum Value {
        case strings([String], exists: Bool)
        case number(Double)
        case bool(Bool)

        var truthy: Bool {
            switch self {
            case .strings(_, let exists): return exists
            case .number(let n): return n != 0 && !n.isNaN
            case .bool(let b): return b
            }
        }

        var firstString: String {
            switch self {
            case .strings(let values, _): return values.first ?? ""
            case .number(let n): return XPathQuery.formatNumber(n)
            case .bool(let b): return b ? "true" : "false"
            }
        }

        var allStrings: [String] {
            switch self {
            case .strings(let values, _): return values
            default: return [firstString]
            }
        }
    }

    fileprivate static func formatNumber(_ n: Double) -> String {
        if n == n.rounded() && abs(n) < 1e15 { return String(Int64(n)) }
        return String(n)
    }

    /// 相对路径（谓词操作数用）：tag/tag/@attr、../tag、./tag、text()。
    /// 返回节点与可选字符串终点；nil 表示不支持。
    fileprivate static func relativePath(
        _ segments: [(tag: String, predicates: [String])],
        terminal: String?, from node: HTMLNode
    ) -> (nodes: [HTMLNode], strings: [String]?)? {
        var current = [node]
        for segment in segments {
            var matched: [HTMLNode] = []
            for item in current {
                switch segment.tag {
                case ".":
                    if item.kind == .element { matched.append(item) }
                case "..":
                    if let parent = item.parent, parent.kind == .element {
                        matched.append(parent)
                    }
                default:
                    matched += item.elementChildren
                        .filter { matchesTag($0, segment.tag) }
                }
            }
            matched = dedupe(matched)
            for predicate in segment.predicates {
                guard let filtered = applyPredicate(predicate, to: matched,
                                                    globalPosition: false)
                else { return nil }
                matched = filtered
            }
            current = matched
        }
        if let terminal {
            if terminal == "text" {
                return (current, current.map(\.allText))
            }
            // 属性只收集存在的，[@attr=''] 不应命中缺属性节点
            return (current, current.compactMap { $0.attr(terminal) })
        }
        return (current, nil)
    }
}

/// XPath 谓词递归下降解析器：or / and / not / 比较 / 函数 / 相对路径。
private struct PredicateParser {
    let chars: [Character]
    var pos = 0
    let node: HTMLNode
    let position: Int
    let size: Int

    init(text: String, node: HTMLNode, position: Int, size: Int) {
        self.chars = Array(text)
        self.node = node
        self.position = position
        self.size = size
    }

    mutating func parse() -> Bool? {
        guard let value = parseOr() else { return nil }
        skipSpaces()
        guard pos == chars.count else { return nil }
        // 裸数字谓词 [n]：位置相等
        if case .number(let n) = value { return Double(position) == n }
        return value.truthy
    }

    // MARK: 词法小工具

    mutating func skipSpaces() {
        while pos < chars.count && chars[pos] == " " { pos += 1 }
    }

    func peek() -> Character? {
        var i = pos
        while i < chars.count && chars[i] == " " { i += 1 }
        return i < chars.count ? chars[i] : nil
    }

    /// 消费关键字（and/or/not/mod/div），要求词边界。
    mutating func consumeWord(_ word: String) -> Bool {
        skipSpaces()
        let wordChars = Array(word)
        guard pos + wordChars.count <= chars.count,
              Array(chars[pos..<(pos + wordChars.count)]) == wordChars
        else { return false }
        let after = pos + wordChars.count
        if after < chars.count {
            let c = chars[after]
            if c.isLetter || c.isNumber || c == "_" || c == "-" { return false }
        }
        pos = after
        return true
    }

    mutating func consume(_ text: String) -> Bool {
        skipSpaces()
        let target = Array(text)
        guard pos + target.count <= chars.count,
              Array(chars[pos..<(pos + target.count)]) == target
        else { return false }
        pos += target.count
        return true
    }

    // MARK: 语法

    mutating func parseOr() -> XPathQuery.Value? {
        guard var left = parseAnd() else { return nil }
        while consumeWord("or") {
            guard let right = parseAnd() else { return nil }
            left = .bool(left.truthy || right.truthy)
        }
        return left
    }

    mutating func parseAnd() -> XPathQuery.Value? {
        guard var left = parseUnary() else { return nil }
        while consumeWord("and") {
            guard let right = parseUnary() else { return nil }
            left = .bool(left.truthy && right.truthy)
        }
        return left
    }

    mutating func parseUnary() -> XPathQuery.Value? {
        if consumeWord("not") {
            guard consume("("), let inner = parseOr(), consume(")")
            else { return nil }
            return .bool(!inner.truthy)
        }
        if peek() == "(" {
            // 括号布尔式；但 (//a) 这类路径括号在谓词内不支持
            let saved = pos
            _ = consume("(")
            if let inner = parseOr(), consume(")") {
                return finishComparison(left: inner)
            }
            pos = saved
            return nil
        }
        guard let left = parseOperand() else { return nil }
        return finishComparison(left: left)
    }

    mutating func finishComparison(left: XPathQuery.Value) -> XPathQuery.Value? {
        // position() mod 2 = 0 / div
        var left = left
        let isMod = consumeWord("mod")
        if isMod || consumeWord("div") {
            guard case .number(let a) = left,
                  let right = parseOperand(),
                  case .number(let b) = right, b != 0 else { return nil }
            left = .number(isMod ? a.truncatingRemainder(dividingBy: b)
                                 : (a / b).rounded(.down))
        }
        for op in ["!=", "<=", ">=", "=", "<", ">"] where consume(op) {
            guard let right = parseOperand() else { return nil }
            return .bool(compare(left, op, right))
        }
        return left
    }

    func compare(_ left: XPathQuery.Value, _ op: String,
                 _ right: XPathQuery.Value) -> Bool {
        // 任一侧为数字类型，或两侧都可转数字且 op 为大小比较：数值比较
        let numeric: Bool
        switch (left, right) {
        case (.number, _), (_, .number):
            numeric = true
        default:
            numeric = op != "=" && op != "!="
                && left.allStrings.allSatisfy { Double($0) != nil }
                && right.allStrings.allSatisfy { Double($0) != nil }
                && !left.allStrings.isEmpty && !right.allStrings.isEmpty
        }
        if numeric {
            let leftNumbers = left.allStrings.compactMap(Double.init)
            let rightNumbers = right.allStrings.compactMap(Double.init)
            // 数字类型操作数 allStrings 已格式化，可回转
            for a in leftNumbers {
                for b in rightNumbers where apply(op, a, b) { return true }
            }
            return false
        }
        for a in left.allStrings {
            for b in right.allStrings {
                switch op {
                case "=": if a == b { return true }
                case "!=": if a != b { return true }
                case "<": if a < b { return true }
                case ">": if a > b { return true }
                case "<=": if a <= b { return true }
                case ">=": if a >= b { return true }
                default: break
                }
            }
        }
        return false
    }

    func apply(_ op: String, _ a: Double, _ b: Double) -> Bool {
        switch op {
        case "=": return a == b
        case "!=": return a != b
        case "<": return a < b
        case ">": return a > b
        case "<=": return a <= b
        case ">=": return a >= b
        default: return false
        }
    }

    // MARK: 操作数

    mutating func parseOperand() -> XPathQuery.Value? {
        skipSpaces()
        guard pos < chars.count else { return nil }
        let c = chars[pos]

        // 字符串字面量
        if c == "'" || c == "\"" {
            pos += 1
            var text = ""
            while pos < chars.count && chars[pos] != c {
                text.append(chars[pos])
                pos += 1
            }
            guard pos < chars.count else { return nil }
            pos += 1
            return .strings([text], exists: true)
        }
        // 数字字面量（含负数）
        if c.isNumber || (c == "-" && pos + 1 < chars.count
                          && chars[pos + 1].isNumber) {
            var text = ""
            if c == "-" { text.append(c); pos += 1 }
            while pos < chars.count && (chars[pos].isNumber || chars[pos] == ".") {
                text.append(chars[pos])
                pos += 1
            }
            guard let number = Double(text) else { return nil }
            return .number(number)
        }
        // @attr（可后跟更多路径段的情况不存在，属性即终点）
        if c == "@" {
            pos += 1
            guard let name = parseName() else { return nil }
            if let value = node.attr(name) {
                return .strings([value], exists: true)
            }
            return .strings([], exists: false)
        }
        // . / .. 起头的相对路径，或 . 本身
        if c == "." {
            return parseRelativePath()
        }
        // 名字：函数或子元素路径
        guard let name = parseName() else { return nil }
        if peek() == "(" {
            return parseFunction(name)
        }
        return parseRelativePath(firstTag: name)
    }

    mutating func parseName() -> String? {
        skipSpaces()
        var name = ""
        while pos < chars.count {
            let c = chars[pos]
            if c.isLetter || c.isNumber || c == "_" || c == "-" || c == ":"
                || c == "*" {
                name.append(c)
                pos += 1
            } else { break }
        }
        // 尾随冒号不是名字的一部分（axis:: 在谓词路径里不支持）
        while name.hasSuffix(":") { name.removeLast(); pos -= 1 }
        return name.isEmpty ? nil : name
    }

    mutating func parseFunction(_ name: String) -> XPathQuery.Value? {
        guard consume("(") else { return nil }
        switch name {
        case "position":
            guard consume(")") else { return nil }
            return .number(Double(position))
        case "last":
            guard consume(")") else { return nil }
            return .number(Double(size))
        case "true":
            guard consume(")") else { return nil }
            return .bool(true)
        case "false":
            guard consume(")") else { return nil }
            return .bool(false)
        case "text":
            guard consume(")") else { return nil }
            // text() 可后跟更多段的情形不存在；作为操作数取全部文本
            return .strings([node.allText], exists: true)
        case "contains", "starts-with", "ends-with":
            guard let haystack = parseOperand(), consume(","),
                  let needle = parseOperand(), consume(")") else { return nil }
            let text = haystack.firstString
            let part = needle.firstString
            switch name {
            case "contains": return .bool(text.contains(part))
            case "starts-with": return .bool(text.hasPrefix(part))
            default: return .bool(text.hasSuffix(part))
            }
        case "normalize-space", "string":
            if consume(")") {
                return .strings([XPathQuery.normalizeSpace(node.allText)],
                                exists: true)
            }
            guard let inner = parseOperand(), consume(")") else { return nil }
            return .strings([XPathQuery.normalizeSpace(inner.firstString)],
                            exists: true)
        case "string-length":
            if consume(")") { return .number(Double(node.allText.count)) }
            guard let inner = parseOperand(), consume(")") else { return nil }
            return .number(Double(inner.firstString.count))
        case "count":
            // count(span) / count(*) / count(@attr)
            skipSpaces()
            if peek() == "@" {
                _ = consume("@")
                guard let attr = parseName(), consume(")") else { return nil }
                return .number(node.attr(attr) != nil ? 1 : 0)
            }
            guard let inner = parseOperand(), consume(")") else { return nil }
            if case .strings(let values, _) = inner {
                return .number(Double(values.count))
            }
            return nil
        case "boolean":
            guard let inner = parseOr(), consume(")") else { return nil }
            return .bool(inner.truthy)
        case "not":
            guard let inner = parseOr(), consume(")") else { return nil }
            return .bool(!inner.truthy)
        default:
            return nil
        }
    }

    /// 子元素相对路径：span、span/a、span/@href、span/text()、./span、../span，
    /// 每段可带谓词（递归）。
    mutating func parseRelativePath(firstTag: String? = nil) -> XPathQuery.Value? {
        var segments: [(tag: String, predicates: [String])] = []
        var terminal: String?

        func readPredicates() -> [String]? {
            var predicates: [String] = []
            while peek() == "[" {
                skipSpaces()
                // 找匹配 ]（引号/嵌套感知）
                var depth = 0
                var quote: Character?
                var i = pos
                var found: Int?
                while i < chars.count {
                    let c = chars[i]
                    if let q = quote {
                        if c == q { quote = nil }
                    } else if c == "'" || c == "\"" {
                        quote = c
                    } else if c == "[" {
                        depth += 1
                    } else if c == "]" {
                        depth -= 1
                        if depth == 0 { found = i; break }
                    }
                    i += 1
                }
                guard let end = found else { return nil }
                predicates.append(String(chars[(pos + 1)..<end]))
                pos = end + 1
            }
            return predicates
        }

        if let firstTag {
            guard let predicates = readPredicates() else { return nil }
            segments.append((firstTag, predicates))
        } else {
            // . 或 .. 起头
            if consume("..") {
                segments.append(("..", []))
            } else if consume(".") {
                segments.append((".", []))
            } else {
                return nil
            }
        }

        while peek() == "/" {
            // 谓词内 // 后代路径不支持（明确报错而非误读）
            let saved = pos
            _ = consume("/")
            if peek() == "/" { pos = saved; return nil }
            skipSpaces()
            if peek() == "@" {
                _ = consume("@")
                guard let attr = parseName() else { return nil }
                terminal = attr
                break
            }
            if consume("..") {
                segments.append(("..", []))
                continue
            }
            if peek() == "." && !consumeWord(".") {
                // 单个 . 段
                _ = consume(".")
                segments.append((".", []))
                continue
            }
            guard let tag = parseName() else { return nil }
            if tag == "text" && peek() == "(" {
                guard consume("("), consume(")") else { return nil }
                terminal = "text"
                break
            }
            guard let predicates = readPredicates() else { return nil }
            segments.append((tag, predicates))
        }

        guard let result = XPathQuery.relativePath(segments, terminal: terminal,
                                                   from: node)
        else { return nil }
        if let strings = result.strings {
            return .strings(strings, exists: !strings.isEmpty)
        }
        return .strings(result.nodes.map(\.allText),
                        exists: !result.nodes.isEmpty)
    }
}
