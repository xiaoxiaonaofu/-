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
    var session: URLSession = {
        let config = URLSessionConfiguration.default
        config.httpCookieStorage = .shared
        config.httpShouldSetCookies = true
        config.httpCookieAcceptPolicy = .always
        return URLSession(configuration: config)
    }()
    /// 测试注入点：替换真实网络。返回 (数据, HTTP 状态码)。
    var requestHandler: (@Sendable (URLRequest) async throws -> (Data, Int))?
    /// B28：错误页「忽略验证码检测重试」开关。UI 侧在 captchaRequired
    /// 错误上提供重试按钮时，把本标志置 true 再重跑同一链路；
    /// 默认 false，正常链路照常检测。
    var ignoreCaptchaDetection = false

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
        request.timeoutInterval = 20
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
        var headerText = source.header
        if let raw = headerText, raw.contains("<js>") {
            let script = raw
                .replacingOccurrences(of: "<js>", with: "")
                .replacingOccurrences(of: "</js>", with: "")
            headerText = JSEngine(source: source,
                                  collector: IssueCollector(),
                                  ajaxHandler: { _ in "" })
                .run(script: script, result: "", field: "header",
                     book: [:], chapter: [:])
        }
        if let headerText,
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
        if headers.keys.allSatisfy({ $0.lowercased() != "referer" }) {
            headers["Referer"] = source.bookSourceUrl
        }
        for (k, v) in headers { request.setValue(v, forHTTPHeaderField: k) }
        // 关键词必须真的进了请求，否则会把首页推荐当搜索结果
        // 三种形态任一命中放行：原文 / UTF-8 编码 / GBK(GB18030) 编码（老站）
        let forms = [keyword, encodedKey, Self.percentEncodedGBK(keyword)]
            .filter { !$0.isEmpty }
        let inURL = forms.contains { url.absoluteString.contains($0) }
        let bodyText = request.httpBody.flatMap {
            String(data: $0, encoding: .utf8) } ?? ""
        let inBody = forms.contains { bodyText.contains($0) }
        guard keyword.isEmpty || inURL || inBody else { return nil }
        // 登录页拿到的 Cookie 持久化后自动带上
        if request.value(forHTTPHeaderField: "Cookie") == nil,
           let cookie = CookieStore.cookieHeader(for: source.bookSourceUrl) {
            request.setValue(cookie, forHTTPHeaderField: "Cookie")
        }
        return request
    }

    static func percentEncodedGBK(_ text: String) -> String {
        #if canImport(Darwin)
        let enc = String.Encoding(
            rawValue: CFStringConvertEncodingToNSStringEncoding(
                CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)))
        guard let data = text.data(using: enc) else { return "" }
        return data.map { byte in
            let scalar = UnicodeScalar(byte)
            if CharacterSet.alphanumerics.contains(scalar)
                || "-_.~".unicodeScalars.contains(scalar) {
                return String(scalar)
            }
            return String(format: "%%%02X", byte)
        }.joined()
        #else
        return ""
        #endif
    }

    func fetch(template: String, source: LegadoSource,
               keyword: String = "", page: Int = 1) async throws -> Fetched {
        guard !template.trimmingCharacters(
                in: .whitespacesAndNewlines).isEmpty else {
            throw SourceEngineError.parse(
                field: "url",
                reason: "取数地址为空，这个书源的地址规则没解析出来")
        }
        guard let request = makeRequest(template: template, source: source,
                                        keyword: keyword, page: page),
              let url = request.url else {
            if !keyword.isEmpty {
                throw SourceEngineError.parse(
                    field: "searchUrl",
                    reason: "搜索地址没有关键词占位符，该源会返回首页推荐列表")
            }
            throw SourceEngineError.parse(field: "url", reason: "地址无法解析：\(template.isEmpty ? "（空地址）" : template)")
        }
        let data: Data
        let status: Int
        do {
            if let requestHandler {
                (data, status) = try await requestHandler(request)
            } else {
                // I组：网络错误退避重试（0.5s→1.5s，共 3 次尝试），
                // 超时不重试（已等满），取消不重试。
                var attempt = 0
                while true {
                    do {
                        let (d, response) = try await session.data(for: request)
                        data = d
                        status = (response as? HTTPURLResponse)?.statusCode ?? 200
                        break
                    } catch let error as URLError
                        where error.code != .timedOut && error.code != .cancelled
                        && attempt < 2 {
                        attempt += 1
                        try await Task.sleep(
                            for: .milliseconds(attempt == 1 ? 500 : 1500))
                    }
                }
            }
        } catch let error as URLError where error.code == .timedOut {
            throw SourceEngineError.timeout
        }
        let raw = Self.decode(data)
        // B28 验证码/人机挑战：组件型无条件抛；短语型只在短页
        // （<4000）或标记位于前 2000 字符/title/form 内时抛，
        // 长正文页里出现「请输入验证码」等词不误报。
        // ignoreCaptchaDetection 时整段跳过（错误页忽略重试）。
        if !ignoreCaptchaDetection,
           let detection = CaptchaDetector.detect(in: raw, status: status),
           CaptchaDetector.shouldThrow(detection, in: raw) {
            throw SourceEngineError.captchaRequired(
                "\(detection.kind.label)：\(detection.marker)")
        }
        if status >= 400 {
            throw SourceEngineError.httpStatus(status)
        }
        return Fetched(url: url.absoluteString, raw: raw)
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

    /// B27：java.ajax 同步取数的阻塞等待专用并发队列。
    /// 调用方（JS 队列）同步语义不可避免要等，但等待与 async
    /// handler 的桥接都不占 Swift 协作线程池：桥接 Task 在专用
    /// 队列线程上创建并在该线程上等结果，continuation 回到队列
    /// 线程 resume，协作池只跑 handler 本身的异步段。
    private static let fetchSyncQueue = DispatchQueue(
        label: "mohai.fetchSync", qos: .userInitiated,
        attributes: .concurrent)

    /// 同步取数（java.ajax 的同步语义），8 秒超时，失败返回空串。
    func fetchSync(template: String, source: LegadoSource) -> String {
        guard let request = makeRequest(template: template, source: source) else {
            return ""
        }
        final class Box: @unchecked Sendable { var value = "" }
        let box = Box()
        let done = DispatchSemaphore(value: 0)
        Self.fetchSyncQueue.async { [session, requestHandler] in
            if let requestHandler {
                // async handler 桥接：等待发生在专用队列线程，
                // 不阻塞协作池线程（旧版 Task{} + 调用方 wait）。
                let inner = DispatchSemaphore(value: 0)
                Task.detached(priority: .userInitiated) {
                    if let (data, _) = try? await requestHandler(request) {
                        box.value = Self.decode(data)
                    }
                    inner.signal()
                }
                _ = inner.wait(timeout: .now() + 8)
            } else {
                let inner = DispatchSemaphore(value: 0)
                session.dataTask(with: request) { data, _, _ in
                    if let data { box.value = Self.decode(data) }
                    inner.signal()
                }.resume()
                _ = inner.wait(timeout: .now() + 8)
            }
            done.signal()
        }
        _ = done.wait(timeout: .now() + 9)
        return box.value
    }

    /// 按书源构造规则引擎：含 @js/java./jsLib 时才建 JS 上下文，
    /// 2000 个源搜索时不为纯规则源付 JS 开销。
    func makeRuleEngine(source: LegadoSource, collector: IssueCollector,
                        variables: [String: String] = [:],
                        book: [String: Any] = [:],
                        chapter: [String: Any] = [:],
                        currentURL: String? = nil) -> RuleEngine {
        let base = currentURL ?? source.bookSourceUrl
        var engine = RuleEngine(baseURL: base,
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
                       book: book, chapter: chapter, currentURL: base)
            }
        }
        return engine
    }

    // MARK: 同步解析（可单测，不碰网络）

    func parseSearch(raw: String, source: LegadoSource,
                     keyword: String, page: Int,
                     collector: IssueCollector,
                     baseURL: String? = nil) -> [SearchResult] {
        let rules = source.ruleSearch ?? [:]
        let engine = makeRuleEngine(
            source: source, collector: collector,
            variables: ["key": keyword, "page": String(page)],
            currentURL: baseURL)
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
                source: source, baseURL: baseURL)
            guard !bookURL.isEmpty else {
                collector.add(field: "ruleSearch.bookUrl",
                              reason: "书籍地址为空，该源搜索规则可能已失效")
                return nil
            }
            return SearchResult(
                sourceId: source.bookSourceUrl,
                sourceName: source.bookSourceName,
                title: title,
                author: engine.firstString(rule: rules["author"],
                                           field: "ruleSearch.author", in: item) ?? "",
                coverURL: Self.absoluteURL(
                    engine.firstString(rule: rules["coverUrl"],
                                       field: "ruleSearch.coverUrl", in: item) ?? "",
                    source: source, baseURL: baseURL),
                intro: engine.firstString(rule: rules["intro"],
                                          field: "ruleSearch.intro", in: item) ?? "",
                bookURL: bookURL,
                lastChapter: engine.firstString(rule: rules["lastChapterTitle"],
                                                field: "ruleSearch.lastChapterTitle", in: item) ?? "",
                sources: [SourceRef(sourceId: source.bookSourceUrl,
                                    sourceName: source.bookSourceName,
                                    bookURL: bookURL)]
            )
        }
    }

    func parseBookInfo(raw: String, source: LegadoSource,
                       fallback: SearchResult,
                       collector: IssueCollector,
                       baseURL: String? = nil) -> (result: SearchResult, tocURL: String) {
        let rules = source.ruleBookInfo ?? [:]
        let engine = makeRuleEngine(
            source: source, collector: collector,
            book: ["name": fallback.title, "author": fallback.author,
                   "bookUrl": fallback.bookURL],
            currentURL: baseURL ?? fallback.bookURL)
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
            source: source, baseURL: baseURL ?? fallback.bookURL)
        return (result, tocURL)
    }

    func parseTOC(raw: String, source: LegadoSource,
                  collector: IssueCollector,
                  baseURL: String? = nil) -> [ChapterInfo] {
        let rules = source.ruleToc ?? [:]
        let engine = makeRuleEngine(source: source, collector: collector,
                                    currentURL: baseURL)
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
                url: Self.absoluteURL(chapterURL(engine: engine, rules: rules, item: item), source: source, baseURL: baseURL),
                volumeTitle: (isVolume == "true" || isVolume == "1") ? title : ""
            )
        }
    }

    /// 相对链接按 bookSourceUrl 补全（JSON 源的链接不走 HTML getter 的补全）。
    static func absoluteURL(_ raw: String, source: LegadoSource,
                            baseURL: String? = nil) -> String {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.isEmpty || text.hasPrefix("http://") || text.hasPrefix("https://") {
            return text
        }
        return URLResolver.resolve(text, base: baseURL ?? source.bookSourceUrl)?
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
                      collector: IssueCollector,
                      baseURL: String? = nil) -> (text: String, nextURL: String?) {
        let rules = source.ruleContent ?? [:]
        let engine = makeRuleEngine(source: source, collector: collector,
                                    currentURL: baseURL)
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
        let nextURL = (next?.isEmpty == false)
            ? Self.absoluteURL(next!, source: source, baseURL: baseURL) : nil
        return (text, nextURL)
    }

    // MARK: 链路（协议实现）

    func search(source: LegadoSource, keyword: String, page: Int) async throws -> [SearchResult] {
        guard let searchUrl = source.searchUrl else {
            throw SourceEngineError.parse(field: "searchUrl", reason: "书源没有搜索地址")
        }
        let fetched: Fetched
        do {
            fetched = try await fetch(template: searchUrl, source: source,
                                      keyword: keyword, page: page)
        } catch {
            fetched = try await fetch(template: searchUrl, source: source,
                                      keyword: keyword, page: page)
        }
        return await parseOffCooperative(source: source) {
            parseSearch(raw: fetched.raw, source: source, keyword: keyword,
                        page: page, collector: IssueCollector(),
                        baseURL: fetched.url)
        }
    }

    func explore(source: LegadoSource, url: String, page: Int) async throws -> [SearchResult] {
        let fetched = try await fetch(template: url, source: source, page: page)
        let rules = source.ruleExplore ?? source.ruleSearch ?? [:]
        var mutableCopy = source
        mutableCopy.ruleSearch = rules
        let copy = mutableCopy
        return await parseOffCooperative(source: copy) {
            parseSearch(raw: fetched.raw, source: copy, keyword: "",
                        page: page, collector: IssueCollector(),
                        baseURL: fetched.url)
        }
    }

    func bookInfo(source: LegadoSource, result: SearchResult) async throws -> SearchResult {
        let fetched = try await fetch(template: result.bookURL, source: source)
        return await parseOffCooperative(source: source) {
            parseBookInfo(raw: fetched.raw, source: source, fallback: result,
                          collector: IssueCollector(),
                          baseURL: fetched.url).result
        }
    }

    func tableOfContents(source: LegadoSource, bookURL: String) async throws -> [ChapterInfo] {
        let fetched = try await fetch(template: bookURL, source: source)
        // 详情页先解析 tocUrl（相对链接以详情页为 base），
        // tocUrl 指向别处时再取目录页，章节链接以目录页为 base。
        let fallback = SearchResult(sourceId: source.bookSourceUrl,
                                    sourceName: source.bookSourceName,
                                    title: "", author: "", coverURL: "",
                                    intro: "", bookURL: fetched.url,
                                    sources: [])
        let tocURL = await parseOffCooperative(source: source) {
            parseBookInfo(raw: fetched.raw, source: source, fallback: fallback,
                          collector: IssueCollector(),
                          baseURL: fetched.url).tocURL
        }
        if !tocURL.isEmpty, tocURL != fetched.url {
            let tocFetch = try await fetch(template: tocURL, source: source)
            let chapters = await parseOffCooperative(source: source) {
                parseTOC(raw: tocFetch.raw, source: source,
                         collector: IssueCollector(), baseURL: tocFetch.url)
            }
            if !chapters.isEmpty { return chapters }
        }
        return await parseOffCooperative(source: source) {
            parseTOC(raw: fetched.raw, source: source,
                     collector: IssueCollector(), baseURL: fetched.url)
        }
    }

    /// B6：含 @js 的解析（JS + 同步 ajax）整体放每源串行队列，
    /// 不占 Swift 并发协作线程；纯规则源直接同步解析。
    func parseOffCooperative<T: Sendable>(source: LegadoSource,
                                          _ work: @escaping @Sendable () -> T) async -> T {
        let needsJS = (source.jsLib?.isEmpty == false)
            || source.allRuleText.contains("@js")
            || source.allRuleText.contains("<js>")
            || source.allRuleText.contains("java.")
        guard needsJS else { return work() }
        let queue = DispatchQueue(label: "mohai.js.\(source.bookSourceUrl)")
        return await withCheckedContinuation { continuation in
            queue.async { continuation.resume(returning: work()) }
        }
    }

    /// 正文 + nextContentUrl 最多翻 3 页合并。
    func chapterContent(source: LegadoSource, chapter: ChapterInfo) async throws -> String {
        var url: String? = chapter.url
        var pages: [String] = []
        var followed = 0
        while let current = url, followed <= 3 {
            let fetched = try await fetch(template: current, source: source)
            let parsed = await parseOffCooperative(source: source) {
                parseContent(raw: fetched.raw, source: source,
                             collector: IssueCollector(),
                             baseURL: fetched.url)
            }
            if !parsed.text.isEmpty { pages.append(parsed.text) }
            url = parsed.nextURL
            followed += 1
            if url == current { break }
        }
        let text = pages.joined(separator: "\n")
        if text.count < 80 {
            throw SourceEngineError.parse(
                field: "ruleContent.content",
                reason: "正文过短（\(text.count) 字），可能被反爬拦截")
        }
        return text
    }


    // MARK: 并发搜索（流式回调）

    /// TaskGroup 滑动窗口并发：最多 concurrency 个源同时跑，
    /// 单源超过 timeout 秒自动取消，不阻塞其他源；
    /// 每完成一个源就通过 onBatch 流式回调到 UI。
    /// 返回失败/超时/无结果的源数量。
    @discardableResult
    func searchStreaming(sources: [LegadoSource], keyword: String, page: Int = 1,
                         concurrency: Int = 8, timeout: TimeInterval = 15,
                         onProgress: (@Sendable (Int, Int) async -> Void)? = nil,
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
            var done = 0
            for await batch in group {
                done += 1
                await onProgress?(done, sources.count)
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
    static func isRelevant(_ r: SearchResult, keyword: String) -> Bool {
        let k = keyword.trimmingCharacters(in: .whitespaces)
        guard !k.isEmpty else { return true }
        if r.title.contains(k) || r.author.contains(k) { return true }
        let common = Set(r.title).intersection(Set(k)).count
        return Double(common) / Double(max(k.count, 1)) >= 0.5
    }

    static func relevance(_ r: SearchResult, keyword: String) -> Int {
        let k = keyword.trimmingCharacters(in: .whitespaces).lowercased()
        let t = r.title.lowercased()
        let a = r.author.lowercased()
        var score = 0
        if t == k { score += 1000 }
        else if t.hasPrefix(k) { score += 800 }
        else if t.contains(k) { score += 600 }
        else { score += Int(Double(k.count) / Double(max(t.count, 1)) * 100) }
        if a == k { score += 400 } else if a.contains(k) { score += 200 }
        return score
    }

    static func merged(_ results: [SearchResult],
                       adding item: SearchResult) -> [SearchResult] {
        var copy = results
        var index: [String: Int] = [:]
        for (i, r) in copy.enumerated() {
            index[mergeKey(title: r.title, author: r.author)] = i
        }
        merged(into: &copy, index: &index, adding: item)
        return copy
    }

    /// O(1) 合并：mergeKey→下标索引由调用方维护。
    static func merged(into results: inout [SearchResult],
                       index: inout [String: Int],
                       adding item: SearchResult) {
        let key = mergeKey(title: item.title, author: item.author)
        if let index = index[key] {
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
            index[key] = results.count
            results.append(item)
        }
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
                                      keyword: keyword, page: 1, collector: collector,
                                      baseURL: searchFetch.url)
            steps.append(step("1 · 搜索列表", searchFetch, fields: [
                ("结果数", "\(results.count)"),
                ("第一条", results.first.map { "\($0.title) / \($0.author)" } ?? "无"),
                ("bookUrl", results.first?.bookURL ?? "无"),
            ]))
            guard let first = results.first, !first.bookURL.isEmpty else { return steps }

            let infoFetch = try await fetch(template: first.bookURL, source: source)
            let info = parseBookInfo(raw: infoFetch.raw, source: source,
                                     fallback: first, collector: collector,
                                     baseURL: infoFetch.url)
            steps.append(step("2 · 书籍详情", infoFetch, fields: [
                ("书名", info.result.title),
                ("tocUrl", info.tocURL),
            ]))

            let tocFetch = try await fetch(template: info.tocURL, source: source)
            let chapters = parseTOC(raw: tocFetch.raw, source: source,
                                    collector: collector, baseURL: tocFetch.url)
            steps.append(step("3 · 目录", tocFetch, fields: [
                ("章节数", "\(chapters.count)"),
                ("第一章", chapters.first?.title ?? "无"),
                ("chapterUrl", chapters.first?.url ?? "无"),
            ]))
            guard let chapter = chapters.first, !chapter.url.isEmpty else { return steps }

            let contentFetch = try await fetch(template: chapter.url, source: source)
            let content = parseContent(raw: contentFetch.raw, source: source,
                                       collector: collector,
                                       baseURL: contentFetch.url)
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
