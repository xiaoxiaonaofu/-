import Foundation

// MARK: - Legado 书源结构（字段与开源阅读保持一致，导入导出不丢字段）

struct LegadoSource: Codable, Sendable {
    var bookSourceUrl: String
    var bookSourceName: String
    var bookSourceGroup: String?
    var bookSourceType: Int?
    var enabled: Bool?
    var searchUrl: String?
    var exploreUrl: String?
    var header: String?
    var loginUrl: String?
    var jsLib: String?
    var ruleSearch: [String: String]?
    var ruleBookInfo: [String: String]?
    var ruleToc: [String: String]?
    var ruleContent: [String: String]?
    var ruleExplore: [String: String]?

    /// 全部规则文本拼起来，供兼容性扫描。
    var allRuleText: String {
        [searchUrl, exploreUrl, header, loginUrl, jsLib]
            .compactMap { $0 }
            .joined(separator: "\n")
            + [ruleSearch, ruleBookInfo, ruleToc, ruleContent, ruleExplore]
                .compactMap { $0 }
                .flatMap { $0.values }
                .joined(separator: "\n")
    }
}

// MARK: - 引擎产出模型（与 SwiftData 模型解耦）

/// 同一本书在一个书源上的出处。
struct SourceRef: Identifiable, Sendable, Hashable {
    var id: String { sourceId + bookURL }
    let sourceId: String
    let sourceName: String
    let bookURL: String
}

struct SearchResult: Identifiable, Sendable, Hashable {
    var id: String { sourceId + bookURL }
    let sourceId: String
    let sourceName: String
    let title: String
    let author: String
    let coverURL: String
    let intro: String
    let bookURL: String
    /// 同书多源合并后的全部来源（含自己）。
    var sources: [SourceRef] = []
    /// 其余来源数（不含自己）。
    var otherSourceCount: Int { max(0, sources.count - 1) }
}

struct ChapterInfo: Identifiable, Sendable, Hashable {
    var id: Int { index }
    let index: Int
    let title: String
    let url: String
    let volumeTitle: String
}

enum SourceEngineError: LocalizedError, Sendable {
    case notImplemented(String)
    case network(String)
    case parse(field: String, reason: String)
    case partiallyCompatible(String)
    case xpathUnsupported
    case jsRequired
    case httpStatus(Int)
    case timeout
    case ruleMiss(field: String)

    var errorDescription: String? {
        switch self {
        case .notImplemented(let what): return "引擎尚未接入：\(what)"
        case .network(let msg): return "网络错误：\(msg)"
        case .parse(let field, let reason): return "字段 \(field) 解析失败：\(reason)"
        case .partiallyCompatible(let msg): return "该源部分兼容：\(msg)"
        case .xpathUnsupported:
            return "该源使用 XPath 规则，当前版本不支持"
        case .jsRequired:
            return "该源需要 JS 渲染 / 登录，当前版本不支持"
        case .httpStatus(let code):
            return "HTTP \(code)，站点可能反爬"
        case .timeout:
            return "请求超时（20s）"
        case .ruleMiss(let field):
            return "规则未命中：字段 \(field) 为空"
        }
    }
}

// MARK: - 引擎协议
// 执行顺序：searchUrl 取列表 → ruleSearch 解析书 → ruleBookInfo 补详情
//          → ruleToc 取目录 → ruleContent 取正文（nextContentUrl 翻页合并）。
// 规则语法（下一版实现）：class./id./tag./text./children 定位符与索引，
// @text/@html/@href/@src/@content/@ownText 取值，@css:/@json:/@xpath:/@js: 前缀，
// && 拼接、|| 取首个非空、{{ }} 变量、##正则##替换 净化、@put/@get 变量存取。

protocol SourceEngineProtocol: Sendable {
    func search(source: LegadoSource, keyword: String, page: Int) async throws -> [SearchResult]
    func explore(source: LegadoSource, url: String, page: Int) async throws -> [SearchResult]
    func bookInfo(source: LegadoSource, result: SearchResult) async throws -> SearchResult
    func tableOfContents(source: LegadoSource, bookURL: String) async throws -> [ChapterInfo]
    func chapterContent(source: LegadoSource, chapter: ChapterInfo) async throws -> String
    /// 单源调试：返回每一步的原始响应文本，供书源详情页展示。
    func debug(source: LegadoSource, keyword: String) async -> [(step: String, raw: String)]
}

/// 第一版空实现：协议先行，解析器下一版接入。所有方法明确抛错，不静默失败。
struct StubSourceEngine: SourceEngineProtocol {
    func search(source: LegadoSource, keyword: String, page: Int) async throws -> [SearchResult] {
        throw SourceEngineError.notImplemented("search")
    }
    func explore(source: LegadoSource, url: String, page: Int) async throws -> [SearchResult] {
        throw SourceEngineError.notImplemented("explore")
    }
    func bookInfo(source: LegadoSource, result: SearchResult) async throws -> SearchResult {
        throw SourceEngineError.notImplemented("bookInfo")
    }
    func tableOfContents(source: LegadoSource, bookURL: String) async throws -> [ChapterInfo] {
        throw SourceEngineError.notImplemented("tableOfContents")
    }
    func chapterContent(source: LegadoSource, chapter: ChapterInfo) async throws -> String {
        throw SourceEngineError.notImplemented("chapterContent")
    }
    func debug(source: LegadoSource, keyword: String) async -> [(step: String, raw: String)] {
        [("引擎", "第一版为 UI 壳，解析引擎尚未接入。")]
    }
}

// MARK: - 兼容性检查
// 遇到 java.*、加密、验证码、强依赖 WebView 的规则不静默失败：
// 标记为「部分兼容」，并逐条给出哪个字段、什么原因。

struct CompatibilityIssue: Identifiable, Sendable {
    var id: String { field + reason }
    let field: String
    let reason: String
}

enum CompatibilityChecker {
    static func check(_ source: LegadoSource) -> [CompatibilityIssue] {
        var issues: [CompatibilityIssue] = []
        let fields: [(String, String?)] = [
            ("searchUrl", source.searchUrl),
            ("exploreUrl", source.exploreUrl),
            ("header", source.header),
            ("loginUrl", source.loginUrl),
            ("jsLib", source.jsLib),
        ]
        let ruleGroups: [(String, [String: String]?)] = [
            ("ruleSearch", source.ruleSearch),
            ("ruleBookInfo", source.ruleBookInfo),
            ("ruleToc", source.ruleToc),
            ("ruleContent", source.ruleContent),
            ("ruleExplore", source.ruleExplore),
        ]

        func scan(field: String, text: String) {
            // java.* 逐个 API 核对：已支持的不报，缺哪个写明哪个
            if let regex = try? NSRegularExpression(pattern: "java\\.([A-Za-z_]\\w*)") {
                let ns = text as NSString
                var seen = Set<String>()
                for match in regex.matches(in: text,
                                           range: NSRange(location: 0, length: ns.length)) {
                    let api = ns.substring(with: match.range(at: 1))
                    guard seen.insert(api).inserted,
                          !JavaBridge.supported.contains(api) else { continue }
                    issues.append(.init(
                        field: field,
                        reason: "不支持的 java.\(api) API，该源部分兼容"))
                }
            }
            if text.contains("webView") || text.contains("startBrowser") {
                issues.append(.init(field: field, reason: "强依赖 WebView 渲染，暂不支持"))
            }
            if text.lowercased().contains("captcha") || text.contains("验证码") {
                issues.append(.init(field: field, reason: "需要验证码，暂不支持自动处理"))
            }
            if text.contains("CryptoJS") || text.contains("aes") && text.contains("@js") {
                issues.append(.init(field: field, reason: "包含加密逻辑，需逐源验证"))
            }
        }

        for (name, value) in fields {
            if let value { scan(field: name, text: value) }
        }
        for (group, rules) in ruleGroups {
            for (key, value) in (rules ?? [:]).sorted(by: { $0.key < $1.key }) {
                scan(field: "\(group).\(key)", text: value)
            }
        }
        if source.searchUrl == nil && source.exploreUrl == nil {
            issues.append(.init(field: "searchUrl", reason: "缺少搜索与发现入口"))
        }
        return issues
    }
}

// MARK: - URL 处理

enum URLResolver {
    /// 相对路径按 bookSourceUrl 补全；{{key}} / {{page}} 替换。
    static func resolve(_ template: String, base: String,
                        keyword: String = "", page: Int = 1) -> URL? {
        var text = template
            .replacingOccurrences(of: "{{key}}", with: keyword)
            .replacingOccurrences(of: "{{page}}", with: String(page))
        // Legado 的 searchUrl 可能带 ,{...} 请求选项，第一版只取 URL 部分。
        if let comma = text.firstIndex(of: ",") {
            text = String(text[..<comma])
        }
        text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        // 地址里带空格/中文时先百分号编码，否则 URL 解析直接失败
        if URL(string: text) == nil {
            let allowed = CharacterSet(charactersIn:
                "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~:/?#[]@!$&'()*+,;=%")
            text = text.addingPercentEncoding(withAllowedCharacters: allowed) ?? text
        }
        if let url = URL(string: text), url.scheme != nil { return url }
        guard let baseURL = URL(string: base) else { return nil }
        return URL(string: text, relativeTo: baseURL)?.absoluteURL
    }
}
