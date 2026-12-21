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
    var lastChapter: String = ""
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
    /// 站点返回验证码/人机挑战页（参数为类型与命中标记）。
    case captchaRequired(String)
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
        case .captchaRequired(let detail):
            return "站点需要验证码（\(detail)），暂不支持自动处理，请通过该源登录页完成验证后重试"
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

// MARK: - 验证码 / 人机挑战检测
// 只认强标记：挑战组件（reCAPTCHA/hCaptcha/Turnstile/Cloudflare）、
// 滑块验证、带输入框的图形验证码、安全验证拦截语。
// 裸词「验证码」不触发——正文里出现这个词是正常内容，不能误报。
// definitive=true 的组件型挑战无论页面长短都算命中（B28 无条件抛）；
// 短语型标记只在短页（<4000 字符）或标记出现在前 2000 字符 /
// <title> / <form> 内时才算拦截页，长正文页里出现相关词不误报。
// 判定收在 CaptchaDetector.shouldThrow，调用方只管抛 typed error。

enum CaptchaDetector {
    enum Kind: String, Sendable {
        case image, slider, recaptcha, hcaptcha, turnstile, cloudflare, generic

        var label: String {
            switch self {
            case .image: return "图形验证码"
            case .slider: return "滑块验证"
            case .recaptcha: return "reCAPTCHA"
            case .hcaptcha: return "hCaptcha"
            case .turnstile: return "Turnstile"
            case .cloudflare: return "Cloudflare 挑战"
            case .generic: return "安全验证"
            }
        }
    }

    struct Detection: Sendable {
        let kind: Kind
        let marker: String
        /// 组件型挑战（页面本身就是拦截页），可无条件抛错。
        let definitive: Bool
    }

    static func detect(in raw: String, status: Int? = nil) -> Detection? {
        let lower = raw.lowercased()

        // Cloudflare 挑战页
        if lower.contains("/cdn-cgi/challenge")
            || (lower.contains("just a moment") && lower.contains("cloudflare"))
            || (lower.contains("attention required") && lower.contains("cloudflare"))
            || lower.contains("checking your browser before accessing") {
            return Detection(kind: .cloudflare, marker: "Cloudflare challenge",
                             definitive: true)
        }
        // Turnstile / hCaptcha / reCAPTCHA 组件（脚本引用 alone 不算，
        // 很多站全站挂隐形脚本但内容可读；要看到组件容器/sitekey）
        if lower.contains("cf-turnstile")
            || lower.contains("challenges.cloudflare.com/turnstile") {
            return Detection(kind: .turnstile, marker: "cf-turnstile",
                             definitive: true)
        }
        if lower.contains("h-captcha") && lower.contains("data-sitekey") {
            return Detection(kind: .hcaptcha, marker: "h-captcha",
                             definitive: true)
        }
        if lower.contains("g-recaptcha") && lower.contains("data-sitekey")
            && !lower.contains("data-size=\"invisible\"")
            && !lower.contains("data-size='invisible'") {
            return Detection(kind: .recaptcha, marker: "g-recaptcha",
                             definitive: true)
        }
        // 滑块验证
        for marker in ["滑动验证", "拖动滑块", "滑块验证", "请完成滑块",
                       "slide to verify", "drag the slider"] {
            if lower.contains(marker) {
                return Detection(kind: .slider, marker: marker,
                                 definitive: false)
            }
        }
        // 图形验证码：明确的输入提示，或 captcha 字段 + 输入框/验证码图
        for marker in ["请输入验证码", "输入验证码", "验证码不能为空",
                       "验证码错误", "enter the captcha", "captcha code"] {
            if lower.contains(marker) {
                return Detection(kind: .image, marker: marker,
                                 definitive: false)
            }
        }
        if lower.range(of: #"(name|id|class)\s*=\s*["'][^"']*captcha"#,
                       options: .regularExpression) != nil,
           lower.contains("<input") || lower.contains("captcha") {
            return Detection(kind: .image, marker: "captcha 字段",
                             definitive: false)
        }
        // 通用安全验证拦截语
        for marker in ["请完成安全验证", "人机验证", "访问验证",
                       "verify you are human", "are you a robot",
                       "异常访问", "请求过于频繁"] {
            if lower.contains(marker) {
                // 「异常访问/请求过于频繁」单独出现可能只是限流提示，
                // 需同时带验证语境才算验证码
                if (marker == "异常访问" || marker == "请求过于频繁")
                    && !lower.contains("验证") && !lower.contains("captcha") {
                    continue
                }
                return Detection(kind: .generic, marker: marker,
                                 definitive: false)
            }
        }
        _ = status
        return nil
    }

    /// B28：是否把检测结果当拦截页抛错。
    /// 组件型（definitive）无条件；短语型需页面 <4000 字符，
    /// 或标记落在前 2000 字符 / <title>…</title> / <form>…</form> 内。
    static func shouldThrow(_ detection: Detection, in raw: String) -> Bool {
        if detection.definitive { return true }
        if raw.count < 4000 { return true }
        let lower = raw.lowercased()
        let marker = detection.marker.lowercased()
        if lower.prefix(2000).contains(marker) { return true }
        if segment(in: lower, open: "<title", close: "</title>")
            .contains(marker) { return true }
        // 任一 form 段内出现标记（验证码输入框通常在 form 里）
        var rest = lower[...]
        while let open = rest.range(of: "<form") {
            let tail = rest[open.lowerBound...]
            let end = tail.range(of: "</form>")?.upperBound ?? tail.endIndex
            if tail[..<end].contains(marker) { return true }
            if end == tail.endIndex { break }
            rest = tail[end...]
        }
        return false
    }

    private static func segment(in lower: String, open: String,
                                close: String) -> String {
        guard let start = lower.range(of: open),
              let end = lower.range(of: close,
                                    range: start.upperBound..<lower.endIndex)
        else { return "" }
        return String(lower[start.lowerBound..<end.upperBound])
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
