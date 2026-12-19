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
        return request
    }

    func fetch(template: String, source: LegadoSource,
               keyword: String = "", page: Int = 1) async throws -> Fetched {
        guard let request = makeRequest(template: template, source: source,
                                        keyword: keyword, page: page),
              let url = request.url else {
            throw SourceEngineError.parse(field: "url", reason: "地址无法解析：\(template)")
        }
        let (data, response) = try await session.data(for: request)
        if let http = response as? HTTPURLResponse, http.statusCode >= 400 {
            throw SourceEngineError.network("HTTP \(http.statusCode)：\(url.absoluteString)")
        }
        let raw = String(data: data, encoding: .utf8)
            ?? String(data: data, encoding: .init(rawValue: CFStringConvertEncodingToNSStringEncoding(
                CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue))))
            ?? ""
        return Fetched(url: url.absoluteString, raw: raw)
    }

    // MARK: 同步解析（可单测，不碰网络）

    func parseSearch(raw: String, source: LegadoSource,
                     keyword: String, page: Int,
                     collector: IssueCollector) -> [SearchResult] {
        let rules = source.ruleSearch ?? [:]
        let engine = RuleEngine(baseURL: source.bookSourceUrl,
                                variables: ["key": keyword, "page": String(page)],
                                collector: collector)
        let context = RuleContext.from(raw)
        let items = engine.elements(rule: rules["bookList"],
                                    field: "ruleSearch.bookList", in: context)
        return items.compactMap { item in
            let title = engine.firstString(rule: rules["name"],
                                           field: "ruleSearch.name", in: item)
            guard let title, !title.isEmpty else { return nil }
            return SearchResult(
                sourceId: source.bookSourceUrl,
                sourceName: source.bookSourceName,
                title: title,
                author: engine.firstString(rule: rules["author"],
                                           field: "ruleSearch.author", in: item) ?? "",
                coverURL: engine.firstString(rule: rules["coverUrl"],
                                             field: "ruleSearch.coverUrl", in: item) ?? "",
                intro: engine.firstString(rule: rules["intro"],
                                          field: "ruleSearch.intro", in: item) ?? "",
                bookURL: engine.firstString(rule: rules["bookUrl"],
                                            field: "ruleSearch.bookUrl", in: item) ?? ""
            )
        }
    }

    func parseBookInfo(raw: String, source: LegadoSource,
                       fallback: SearchResult,
                       collector: IssueCollector) -> (result: SearchResult, tocURL: String) {
        let rules = source.ruleBookInfo ?? [:]
        let engine = RuleEngine(baseURL: source.bookSourceUrl, collector: collector)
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
                                  otherSourceCount: result.otherSourceCount)
        }
        let tocURL = engine.firstString(rule: rules["tocUrl"],
                                        field: "ruleBookInfo.tocUrl", in: context)
            ?? fallback.bookURL
        return (result, tocURL)
    }

    func parseTOC(raw: String, source: LegadoSource,
                  collector: IssueCollector) -> [ChapterInfo] {
        let rules = source.ruleToc ?? [:]
        let engine = RuleEngine(baseURL: source.bookSourceUrl, collector: collector)
        let context = RuleContext.from(raw)
        let items = engine.elements(rule: rules["chapterList"],
                                    field: "ruleToc.chapterList", in: context)
        return items.enumerated().compactMap { index, item in
            guard let title = engine.firstString(rule: rules["chapterName"],
                                                 field: "ruleToc.chapterName", in: item),
                  !title.isEmpty else { return nil }
            let isVolume = engine.firstString(rule: rules["isVolume"],
                                              field: "ruleToc.isVolume", in: item)
            return ChapterInfo(
                index: index,
                title: title,
                url: engine.firstString(rule: rules["chapterUrl"],
                                        field: "ruleToc.chapterUrl", in: item) ?? "",
                volumeTitle: (isVolume == "true" || isVolume == "1") ? title : ""
            )
        }
    }

    func parseContent(raw: String, source: LegadoSource,
                      collector: IssueCollector) -> (text: String, nextURL: String?) {
        let rules = source.ruleContent ?? [:]
        let engine = RuleEngine(baseURL: source.bookSourceUrl, collector: collector)
        let context = RuleContext.from(raw)
        let parts = engine.strings(rule: rules["content"],
                                   field: "ruleContent.content", in: context)
        let text = parts.joined(separator: "\n")
            .replacingOccurrences(of: "<br\\s*/?>", with: "\n",
                                  options: [.regularExpression, .caseInsensitive])
            .replacingOccurrences(of: "<[^>]+>", with: "",
                                  options: .regularExpression)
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
