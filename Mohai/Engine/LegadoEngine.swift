import Foundation

/// 调试步骤：URL、原始响应、每个字段的解析结果。
struct DebugStep: Identifiable {
    var id: String { title }
    let title: String
    let url: String
    let rawPreview: String          // 原始响应前 2000 字符
    let fields: [(name: String, value: String)]
    let issues: [CompatibilityIssue]
}

/// 第一层引擎：同步解析（RuleEngine）+ URLSession 取数。
/// 每个字段独立容错，失败记 CompatibilityIssue，不抛断链路。
struct LegadoEngine: SourceEngineProtocol {
    var session: URLSession = .shared
    /// 测试注入点：替换真实网络。返回 (数据, HTTP 状态码)。
    var requestHandler: (@Sendable (URLRequest) async throws -> (Data, Int))?

    // MARK: 取数

    struct Fetched: Sendable {
        let url: String
        let raw: String
    }

    /// 解析 searchUrl 形式的地址：`url,{"method":"POST","body":"...","headers":{...}}`
    func makeRequest(template: String, source: LegadoSource,
                     keyword: String = "", page: Int = 1) -> URLRequest? {
        var urlPart = template
        var options: [String: Any] = [:]
        if let comma = template.firstIndex(of: ",") {
            let tail = String(template[template.index(after: comma)...])
                .trimmingCharacters(in: .whitespaces)
            if tail.hasPrefix("{"),
               let data = tail.data(using: .utf8),
               let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                urlPart = String(template[..<comma])
                options = obj
            }
        }
        let encodedKey = keyword.addingPercentEncoding(
            withAllowedCharacters: .urlQueryAllowed) ?? keyword
        guard let url = URLResolver.resolve(urlPart, base: source.bookSourceUrl,
                                            keyword: encodedKey, page: page)
        else { return nil }
        var request = URLRequest(url: url)
        request.timeoutInterval = 15
        request.httpMethod = (options["method"] as? String)?.uppercased() ?? "GET"
        if let body = options["body"] as? String {
            request.httpBody = body
                .replacingOccurrences(of: "{{key}}", with: encodedKey)
                .replacingOccurrences(of: "{{page}}", with: String(page))
                .data(using: .utf8)
            if request.value(forHTTPHeaderField: "Content-Type") == nil {
                request.setValue("application/x-www-form-urlencoded",
                                 forHTTPHeaderField: "Content-Type")
            }
        }
        // 书源 header（JSON 字符串）+ 请求选项 header + 默认 UA
        var headers: [String: String] = [:]
        if let headerText = source.header,
           let data = headerText.data(using: .utf8),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: String] {
            headers.merge(obj) { _, new in new }
        }
        if let optHeaders = options["headers"] as? [String: String] {
            headers.merge(optHeaders) { _, new in new }
        }
        if headers.keys.allSatisfy({ $0.lowercased() != "user-agent" }) {
            headers["User-Agent"] =
                "Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) "
                + "AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Mobile/15E148 Safari/604.1"
        }
        for (k, v) in headers { request.setValue(v, forHTTPHeaderField: k) }
        // 登录页拿到的 Cookie 持久化后自动带上
        if request.value(forHTTPHeaderField: "Cookie") == nil,
           let cookie = CookieStore.cookieHeader(for: source.bookSourceUrl) {
            request.setValue(cookie, forHTTPHeaderField: "Cookie")
        }
        return request
    }

    func fetch(template: String, source: LegadoSource,
               keyword: String = "", page: Int = 1) async throws -> Fetched {
        guard let request = makeRequest(template: template, source: source,
                                        keyword: keyword, page: page),
              let url = request.url else {
            throw SourceEngineError.parse(field: "url", reason: "地址无法解析：\(template)")
        }
        let data: Data
        let status: Int
        if let requestHandler {
            (data, status) = try await requestHandler(request)
        } else {
            let (d, response) = try await session.data(for: request)
            data = d
            status = (response as? HTTPURLResponse)?.statusCode ?? 200
        }
        if status >= 400 {
            throw SourceEngineError.network("HTTP \(status)：\(url.absoluteString)")
        }
        return Fetched(url: url.absoluteString, raw: Self.decode(data))
    }

    static func decode(_ data: Data) -> String {
        if let text = String(data: data, encoding: .utf8) { return text }
        #if canImport(Darwin)
        return String(data: data, encoding: .init(
            rawValue: CFStringConvertEncodingToNSStringEncoding(
                CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)))) ?? ""
        #else
        return ""
        #endif
    }

    /// 同步取数（java.ajax 的同步语义），15 秒超时，失败返回空串。
    func fetchSync(template: String, source: LegadoSource) -> String {
        guard let request = makeRequest(template: template, source: source) else {
            return ""
        }
        final class Box: @unchecked Sendable { var value = "" }
        let box = Box()
        let semaphore = DispatchSemaphore(value: 0)
        if let requestHandler {
            // 测试注入时同步桥接 async handler
            Task {
                if let (data, _) = try? await requestHandler(request) {
                    box.value = Self.decode(data)
                }
                semaphore.signal()
            }
        } else {
            session.dataTask(with: request) { data, _, _ in
                if let data { box.value = Self.decode(data) }
                semaphore.signal()
            }.resume()
        }
        _ = semaphore.wait(timeout: .now() + 15)
        return box.value
    }

    /// 按书源构造规则引擎：含 @js/java./jsLib 时才建 JS 上下文，
    /// 2000 个源搜索时不为纯规则源付 JS 开销。
    func makeRuleEngine(source: LegadoSource, collector: IssueCollector,
                        variables: [String: String] = [:],
                        book: [String: Any] = [:],
                        chapter: [String: Any] = [:]) -> RuleEngine {
        var engine = RuleEngine(baseURL: source.bookSourceUrl,
                                variables: variables, collector: collector)
        let needsJS = (source.jsLib?.isEmpty == false)
            || source.allRuleText.contains("@js")
            || source.allRuleText.contains("<js>")
            || source.allRuleText.contains("java.")
        if needsJS {
            let js = JSEngine(source: source, collector: collector) { [self] url in
                fetchSync(template: url, source: source)
            }
            engine.jsRunner = { script, result, field in
                js.run(script: script, result: result, field: field,
                       book: book, chapter: chapter)
            }
        }
        return engine
    }

    // MARK: 同步解析（可单测，不碰网络）

    func parseSearch(raw: String, source: LegadoSource,
                     keyword: String, page: Int,
                     collector: IssueCollector) -> [SearchResult] {
        let rules = source.ruleSearch ?? [:]
        let engine = makeRuleEngine(
            source: source, collector: collector,
            variables: ["key": keyword, "page": String(page)])
        let context = RuleContext.from(raw)
        let items = engine.elements(rule: rules["bookList"],
                                    field: "ruleSearch.bookList", in: context)
        return items.compactMap { item in
            let title = engine.firstString(rule: rules["name"],
                                           field: "ruleSearch.name", in: item)
            guard let title, !title.isEmpty else { return nil }
            let bookURL = Self.absoluteURL(
                engine.firstString(rule: rules["bookUrl"],
                                   field: "ruleSearch.bookUrl", in: item) ?? "",
                source: source)
            return SearchResult(
                sourceId: source.bookSourceUrl,
                sourceName: source.bookSourceName,
                title: title,
                author: engine.firstString(rule: rules["author"],
                                           field: "ruleSearch.author", in: item) ?? "",
                coverURL: Self.absoluteURL(
                    engine.firstString(rule: rules["coverUrl"],
                                       field: "ruleSearch.coverUrl", in: item) ?? "",
                    source: source),
                intro: engine.firstString(rule: rules["intro"],
                                          field: "ruleSearch.intro", in: item) ?? "",
                bookURL: bookURL,
                sources: [SourceRef(sourceId: source.bookSourceUrl,
                                    sourceName: source.bookSourceName,
                                    bookURL: bookURL)]
            )
        }
    }

    func parseBookInfo(raw: String, source: LegadoSource,
                       fallback: SearchResult,
                       collector: IssueCollector) -> (result: SearchResult, tocURL: String) {
        let rules = source.ruleBookInfo ?? [:]
        let engine = makeRuleEngine(
            source: source, collector: collector,
            book: ["name": fallback.title, "author": fallback.author,
                   "bookUrl": fallback.bookURL])
        let context = RuleContext.from(raw)
        var result = fallback
        // 每个字段独立 try：取不到就保留搜索结果里的值
        if let name = engine.firstString(rule: rules["name"],
                                         field: "ruleBookInfo.name", in: context),
           !name.isEmpty {
            result = SearchResult(sourceId: result.sourceId, sourceName: result.sourceName,
                                  title: name, author: result.author,
                                  coverURL: result.coverURL, intro: result.intro,
                                  bookURL: result.bookURL,
                                  sources: result.sources)
        }
        let tocURL = Self.absoluteURL(
            engine.firstString(rule: rules["tocUrl"],
                               field: "ruleBookInfo.tocUrl", in: context)
                ?? fallback.bookURL,
            source: source)
        return (result, tocURL)
    }

    func parseTOC(raw: String, source: LegadoSource,
                  collector: IssueCollector) -> [ChapterInfo] {
        let rules = source.ruleToc ?? [:]
        let engine = makeRuleEngine(source: source, collector: collector)
        let context = RuleContext.from(raw)
        let items = engine.elements(rule: rules["chapterList"],
                                    field: "ruleToc.chapterList", in: context)
        return items.enumerated().compactMap { index, item in
            // chapterName 规则缺失时默认取元素文本（Legado 常见写法）
            let nameRule = rules["chapterName"] ?? "text"
            var title = engine.firstString(rule: nameRule,
                                           field: "ruleToc.chapterName", in: item)
            if (title ?? "").isEmpty, case .json(let value) = item {
                // JSON 条目兜底：字符串本身，或常见标题键
                if let text = value as? String { title = text }
                if let dict = value as? [String: Any] {
                    for key in ["title", "name", "chapterName", "chapter_name"] {
                        if let text = dict[key] as? String, !text.isEmpty {
                            title = text; break
                        }
                    }
                }
            }
            guard let title, !title.isEmpty else { return nil }
            let isVolume = engine.firstString(rule: rules["isVolume"],
                                              field: "ruleToc.isVolume", in: item)
            return ChapterInfo(
                index: index,
                title: title,
                url: Self.absoluteURL(chapterURL(engine: engine, rules: rules, item: item), source: source),
                volumeTitle: (isVolume == "true" || isVolume == "1") ? title : ""
            )
        }
    }

    /// 相对链接按 bookSourceUrl 补全（JSON 源的链接不走 HTML getter 的补全）。
    static func absoluteURL(_ raw: String, source: LegadoSource) -> String {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.isEmpty || text.hasPrefix("http://") || text.hasPrefix("https://") {
            return text
        }
        return URLResolver.resolve(text, base: source.bookSourceUrl)?
            .absoluteString ?? text
    }

    private func chapterURL(engine: RuleEngine, rules: [String: String],
                            item: RuleContext) -> String {
        if let url = engine.firstString(rule: rules["chapterUrl"] ?? "href",
                                        field: "ruleToc.chapterUrl", in: item),
           !url.isEmpty { return url }
        if case .json(let value) = item, let dict = value as? [String: Any] {
            for key in ["url", "href", "link", "chapterUrl", "chapter_url"] {
                if let text = dict[key] as? String, !text.isEmpty { return text }
            }
        }
        return ""
    }

    func parseContent(raw: String, source: LegadoSource,
                      collector: IssueCollector) -> (text: String, nextURL: String?) {
        let rules = source.ruleContent ?? [:]
        let engine = makeRuleEngine(source: source, collector: collector)
        let context = RuleContext.from(raw)
        let parts = engine.strings(rule: rules["content"],
                                   field: "ruleContent.content", in: context)
        // 顺序不能错：先块级标签换行，再剥剩余标签，再解实体，最后折叠空行。
        var text = parts.joined(separator: "\n")
            .replacingOccurrences(
                of: "<br\\s*/?>|</p\\s*>|</div\\s*>|</h[1-6]\\s*>|</li\\s*>|<hr\\s*/?>",
                with: "\n",
                options: [.regularExpression, .caseInsensitive])
            .replacingOccurrences(of: "<[^>]+>", with: "",
                                  options: .regularExpression)
        text = HTMLParser.decodeEntities(text)
            .replacingOccurrences(of: "\n{3,}", with: "\n\n",
                                  options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let next = engine.firstString(rule: rules["nextContentUrl"],
                                      field: "ruleContent.nextContentUrl", in: context)
        return (text, (next?.isEmpty == false) ? next : nil)
    }

    // MARK: 链路（协议实现）

    func search(source: LegadoSource, keyword: String, page: Int) async throws -> [SearchResult] {
        guard let searchUrl = source.searchUrl else {
            throw SourceEngineError.parse(field: "searchUrl", reason: "书源没有搜索地址")
        }
        let fetched = try await fetch(template: searchUrl, source: source,
                                      keyword: keyword, page: page)
        return parseSearch(raw: fetched.raw, source: source, keyword: keyword,
                           page: page, collector: IssueCollector())
    }

    func explore(source: LegadoSource, url: String, page: Int) async throws -> [SearchResult] {
        let fetched = try await fetch(template: url, source: source, page: page)
        let rules = source.ruleExplore ?? source.ruleSearch ?? [:]
        var copy = source
        copy.ruleSearch = rules
        return parseSearch(raw: fetched.raw, source: copy, keyword: "",
                           page: page, collector: IssueCollector())
    }

    func bookInfo(source: LegadoSource, result: SearchResult) async throws -> SearchResult {
        let fetched = try await fetch(template: result.bookURL, source: source)
        return parseBookInfo(raw: fetched.raw, source: source, fallback: result,
                             collector: IssueCollector()).result
    }

    func tableOfContents(source: LegadoSource, bookURL: String) async throws -> [ChapterInfo] {
        let fetched = try await fetch(template: bookURL, source: source)
        return parseTOC(raw: fetched.raw, source: source, collector: IssueCollector())
    }

    /// 正文 + nextContentUrl 最多翻 3 页合并。
    func chapterContent(source: LegadoSource, chapter: ChapterInfo) async throws -> String {
        var url: String? = chapter.url
        var pages: [String] = []
        var followed = 0
        while let current = url, followed <= 3 {
            let fetched = try await fetch(template: current, source: source)
            let parsed = parseContent(raw: fetched.raw, source: source,
                                      collector: IssueCollector())
            if !parsed.text.isEmpty { pages.append(parsed.text) }
            url = parsed.nextURL
            followed += 1
            if url == current { break }
        }
        return pages.joined(separator: "\n")
    }


    // MARK: 并发搜索（流式回调）

    /// TaskGroup 滑动窗口并发：最多 concurrency 个源同时跑，
    /// 单源超过 timeout 秒自动取消，不阻塞其他源；
    /// 每完成一个源就通过 onBatch 流式回调到 UI。
    /// 返回失败/超时/无结果的源数量。
    @discardableResult
    func searchStreaming(sources: [LegadoSource], keyword: String, page: Int = 1,
                         concurrency: Int = 8, timeout: TimeInterval = 15,
                         onBatch: @Sendable ([SearchResult]) async -> Void) async -> Int {
        let limit = max(1, concurrency)
        var failures = 0
        var iterator = sources.makeIterator()
        await withTaskGroup(of: [SearchResult].self) { group in
            func enqueueNext() {
                guard let source = iterator.next() else { return }
                group.addTask { [self] in
                    await searchWithTimeout(source: source, keyword: keyword,
                                            page: page, timeout: timeout)
                }
            }
            for _ in 0..<limit { enqueueNext() }
            for await batch in group {
                if batch.isEmpty { failures += 1 }
                if !batch.isEmpty { await onBatch(batch) }
                if Task.isCancelled { group.cancelAll(); break }
                enqueueNext()
            }
        }
        return failures
    }

    /// 单源搜索 + 超时竞速：超时返回空（计失败），不拖住整组。
    func searchWithTimeout(source: LegadoSource, keyword: String,
                           page: Int, timeout: TimeInterval) async -> [SearchResult] {
        await withTaskGroup(of: [SearchResult]?.self) { group in
            group.addTask { [self] in
                try? await search(source: source, keyword: keyword, page: page)
            }
            group.addTask {
                try? await Task.sleep(for: .seconds(timeout))
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first ?? []
        }
    }

    // MARK: 同书多源合并

    /// 书名/作者归一化：去空白标点、统一小写、去「著」等后缀。
    static func normalize(_ text: String) -> String {
        var value = text.lowercased()
        for suffix in ["著", "作者：", "作者:"] where value.hasSuffix(suffix) {
            value = String(value.dropLast(suffix.count))
        }
        return value.unicodeScalars
            .filter { CharacterSet.alphanumerics.contains($0) }
            .map(String.init).joined()
    }

    static func mergeKey(title: String, author: String) -> String {
        normalize(title) + "|" + normalize(author)
    }

    /// 把一条结果合并进列表：同书（归一化书名+作者）合并来源，
    /// 详情页可展示全部来源；新书追加。返回更新后的列表。
    static func merged(_ results: [SearchResult],
                       adding item: SearchResult) -> [SearchResult] {
        var results = results
        let key = mergeKey(title: item.title, author: item.author)
        if let index = results.firstIndex(where: {
            mergeKey(title: $0.title, author: $0.author) == key
        }) {
            var existing = results[index]
            for ref in item.sources where !existing.sources.contains(ref) {
                existing.sources.append(ref)
            }
            if existing.intro.isEmpty { 
                existing = SearchResult(
                    sourceId: existing.sourceId, sourceName: existing.sourceName,
                    title: existing.title, author: existing.author,
                    coverURL: existing.coverURL, intro: item.intro,
                    bookURL: existing.bookURL, sources: existing.sources)
            }
            results[index] = existing
        } else {
            results.append(item)
        }
        return results
    }

    func debug(source: LegadoSource, keyword: String) async -> [(step: String, raw: String)] {
        let steps = await debugSteps(source: source, keyword: keyword)
        return steps.map { ($0.title, $0.rawPreview) }
    }

    /// SourceDebugView 用：逐步 URL / 原始响应 / 字段结果 / issues。
    func debugSteps(source: LegadoSource, keyword: String) async -> [DebugStep] {
        var steps: [DebugStep] = []
        let collector = IssueCollector()

        func step(_ title: String, _ fetched: Fetched,
                  fields: [(String, String)]) -> DebugStep {
            DebugStep(title: title, url: fetched.url,
                      rawPreview: String(fetched.raw.prefix(2000)),
                      fields: fields, issues: collector.issues)
        }

        do {
            guard let searchUrl = source.searchUrl else {
                return [DebugStep(title: "搜索", url: "", rawPreview: "",
                                  fields: [("searchUrl", "缺失")],
                                  issues: [.init(field: "searchUrl", reason: "书源没有搜索地址")])]
            }
            let searchFetch = try await fetch(template: searchUrl, source: source,
                                              keyword: keyword, page: 1)
            let results = parseSearch(raw: searchFetch.raw, source: source,
                                      keyword: keyword, page: 1, collector: collector)
            steps.append(step("1 · 搜索列表", searchFetch, fields: [
                ("结果数", "\(results.count)"),
                ("第一条", results.first.map { "\($0.title) / \($0.author)" } ?? "无"),
                ("bookUrl", results.first?.bookURL ?? "无"),
            ]))
            guard let first = results.first, !first.bookURL.isEmpty else { return steps }

            let infoFetch = try await fetch(template: first.bookURL, source: source)
            let info = parseBookInfo(raw: infoFetch.raw, source: source,
                                     fallback: first, collector: collector)
            steps.append(step("2 · 书籍详情", infoFetch, fields: [
                ("书名", info.result.title),
                ("tocUrl", info.tocURL),
            ]))

            let tocFetch = try await fetch(template: info.tocURL, source: source)
            let chapters = parseTOC(raw: tocFetch.raw, source: source,
                                    collector: collector)
            steps.append(step("3 · 目录", tocFetch, fields: [
                ("章节数", "\(chapters.count)"),
                ("第一章", chapters.first?.title ?? "无"),
                ("chapterUrl", chapters.first?.url ?? "无"),
            ]))
            guard let chapter = chapters.first, !chapter.url.isEmpty else { return steps }

            let contentFetch = try await fetch(template: chapter.url, source: source)
            let content = parseContent(raw: contentFetch.raw, source: source,
                                       collector: collector)
            steps.append(step("4 · 正文", contentFetch, fields: [
                ("正文长度", "\(content.text.count) 字"),
                ("正文预览", String(content.text.prefix(200))),
                ("nextContentUrl", content.nextURL ?? "无"),
            ]))
        } catch {
            steps.append(DebugStep(title: "出错", url: "", rawPreview: "",
                                   fields: [("错误", error.localizedDescription)],
                                   issues: collector.issues))
        }
        return steps
    }
}
