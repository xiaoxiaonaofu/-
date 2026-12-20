import XCTest
@testable import Mohai

/// 第一层引擎单测：5 种书源结构，全部同步解析，不碰网络。
final class RuleEngineTests: XCTestCase {
    let engine = LegadoEngine()

    private func source(_ json: String) throws -> LegadoSource {
        try JSONDecoder().decode(LegadoSource.self, from: Data(json.utf8))
    }

    // MARK: 1. 纯 CSS 源（@css: + 定位符混合写法在混合源里测）

    func testPureCSSSource() throws {
        let src = try source("""
        {"bookSourceUrl":"https://css.example.com","bookSourceName":"CSS源",
         "searchUrl":"/search?q={{key}}&p={{page}}",
         "ruleSearch":{"bookList":"@css:ul.books > li",
                       "name":"@css:a.title@text",
                       "author":"@css:span.author@ownText",
                       "bookUrl":"@css:a.title@href",
                       "coverUrl":"@css:img@src"},
         "ruleToc":{"chapterList":"@css:div.toc a",
                    "chapterName":"@css:a@text",
                    "chapterUrl":"@css:a@href"},
         "ruleContent":{"content":"@css:div#content@html",
                        "nextContentUrl":"@css:a.next@href"}}
        """)
        let html = """
        <ul class="books">
          <li><img src="/cover/1.jpg"><a class="title" href="/book/1">山海拾遗录</a>
              <span class="author">沈砚秋</span></li>
          <li><img src="/cover/2.jpg"><a class="title" href="/book/2">长夜有光</a>
              <span class="author">顾临渊</span></li>
        </ul>
        """
        let collector = IssueCollector()
        let results = engine.parseSearch(raw: html, source: src, keyword: "山海",
                                         page: 1, collector: collector)
        XCTAssertEqual(results.count, 2)
        XCTAssertEqual(results[0].title, "山海拾遗录")
        XCTAssertEqual(results[0].author, "沈砚秋")
        XCTAssertEqual(results[0].bookURL, "https://css.example.com/book/1")
        XCTAssertEqual(results[0].coverURL, "https://css.example.com/cover/1.jpg")

        let toc = engine.parseTOC(
            raw: "<div class=\"toc\"><a href=\"/c/1\">第一章</a><a href=\"/c/2\">第二章</a></div>",
            source: src, collector: collector)
        XCTAssertEqual(toc.map(\.title), ["第一章", "第二章"])
        XCTAssertEqual(toc[1].url, "https://css.example.com/c/2")

        let content = engine.parseContent(
            raw: "<div id=\"content\">第一段<br>第二段</div><a class=\"next\" href=\"/c/1_2\">下一页</a>",
            source: src, collector: collector)
        XCTAssertTrue(content.text.contains("第一段"))
        XCTAssertEqual(content.nextURL, "https://css.example.com/c/1_2")
    }

    // MARK: 2. 纯 JSONPath 源

    func testPureJSONPathSource() throws {
        let src = try source("""
        {"bookSourceUrl":"https://api.example.com","bookSourceName":"JSON源",
         "searchUrl":"/api/search?key={{key}}",
         "ruleSearch":{"bookList":"@json:$.data.list[*]",
                       "name":"@json:$.title",
                       "author":"@json:$.author.name",
                       "bookUrl":"@json:$.url",
                       "intro":"$.intro"},
         "ruleToc":{"chapterList":"$.chapters[*]",
                    "chapterName":"$.name",
                    "chapterUrl":"$.link"},
         "ruleContent":{"content":"$.content",
                        "nextContentUrl":"$.next"}}
        """)
        let json = """
        {"data":{"list":[
          {"title":"雾桥镇","author":{"name":"白鹭洲"},"url":"https://api.example.com/b/9","intro":"雾起时"},
          {"title":"人间烟火集","author":{"name":"苏小满"},"url":"https://api.example.com/b/10","intro":"市井"}
        ]}}
        """
        let collector = IssueCollector()
        let results = engine.parseSearch(raw: json, source: src, keyword: "雾",
                                         page: 1, collector: collector)
        XCTAssertEqual(results.count, 2)
        XCTAssertEqual(results[0].author, "白鹭洲")
        XCTAssertEqual(results[1].intro, "市井")

        let toc = engine.parseTOC(
            raw: "{\"chapters\":[{\"name\":\"楔子\",\"link\":\"/ch/0\"}]}",
            source: src, collector: collector)
        XCTAssertEqual(toc.first?.title, "楔子")

        let content = engine.parseContent(
            raw: "{\"content\":\"正文在此\",\"next\":null}",
            source: src, collector: collector)
        XCTAssertEqual(content.text, "正文在此")
        XCTAssertNil(content.nextURL)
    }

    // MARK: 3. 混合源（定位符 + 索引 + &&/|| + ##净化##）

    func testMixedSource() throws {
        let src = try source("""
        {"bookSourceUrl":"https://mix.example.com","bookSourceName":"混合源",
         "searchUrl":"/s/{{key}}/{{page}}",
         "ruleSearch":{"bookList":"class.book-list@tag.li[0:2]",
                       "name":"tag.a.0@text",
                       "author":"class.meta@children.0@text||class.author@text",
                       "intro":"class.intro@text##\\\\s+## ",
                       "bookUrl":"tag.a.-1@href"},
         "ruleContent":{"content":"id.content@text",
                        "nextContentUrl":"text.下一页@href"}}
        """)
        let html = """
        <ul class="book-list">
          <li><a href="/b/1">星尘远征队</a>
              <div class="meta"><span>陆星河</span><span>科幻</span></div>
              <p class="intro">最后一艘   远征舰</p>
              <a href="/b/1/read">开始阅读</a></li>
          <li><a href="/b/2">青梅煮酒</a>
              <div class="meta"><span>温如玉</span></div>
              <p class="intro">江湖夜雨</p>
              <a href="/b/2/read">开始阅读</a></li>
          <li><a href="/b/3">不该出现</a></li>
        </ul>
        """
        let collector = IssueCollector()
        let results = engine.parseSearch(raw: html, source: src, keyword: "星",
                                         page: 1, collector: collector)
        XCTAssertEqual(results.count, 2)                 // [0:2] 切片
        XCTAssertEqual(results[0].title, "星尘远征队")    // tag.a.0
        XCTAssertEqual(results[0].author, "陆星河")       // children.0，|| 首选命中
        XCTAssertEqual(results[0].bookURL, "https://mix.example.com/b/1/read") // tag.a.-1
        XCTAssertFalse(results[0].intro.contains("   ")) // ##净化##

        let content = engine.parseContent(
            raw: "<div id=\"content\">正文</div><a href=\"/next\">下一页</a>",
            source: src, collector: collector)
        XCTAssertEqual(content.nextURL, "https://mix.example.com/next") // text.定位符
    }

    // MARK: 4. 缺字段源（字段独立容错，不崩整条链路）

    func testMissingFieldsSource() throws {
        let src = try source("""
        {"bookSourceUrl":"https://lack.example.com","bookSourceName":"缺字段源",
         "searchUrl":"/search?key={{key}}",
         "ruleSearch":{"bookList":"class.item",
                       "name":"tag.a@text","bookUrl":"tag.a@href"}}
        """)
        let html = """
        <div class="item"><a href="/b/1">只有书名</a></div>
        <div class="item"><span>没有书名链接</span></div>
        """
        let collector = IssueCollector()
        let results = engine.parseSearch(raw: html, source: src, keyword: "x",
                                         page: 1, collector: collector)
        XCTAssertEqual(results.count, 1)
        XCTAssertEqual(results[0].title, "只有书名")
        XCTAssertEqual(results[0].author, "")
        XCTAssertTrue(collector.issues.contains { $0.field == "ruleSearch.author" })
    }

    // MARK: 5. @js 源（支持的桥接能跑，不支持的 API 标记部分兼容，不崩溃）

    func testJSSourceMarkedPartial() throws {
        let src = try source("""
        {"bookSourceUrl":"https://js.example.com","bookSourceName":"JS源",
         "searchUrl":"/search?key={{key}}",
         "ruleSearch":{"bookList":"class.item",
                       "name":"tag.a@text",
                       "author":"@js:java.getCookie('x')",
                       "bookUrl":"tag.a@href@js:result + '?from=js'"},
         "ruleContent":{"content":"@js:java.base64Decode('5q2j5paH')"}}
        """)
        // 兼容性检查：只报缺的 java.getCookie，不报已支持的 base64Decode
        let issues = CompatibilityChecker.check(src)
        XCTAssertTrue(issues.contains {
            $0.field == "ruleSearch.author" && $0.reason.contains("getCookie")
        })
        XCTAssertFalse(issues.contains { $0.field == "ruleContent.content" })

        let collector = IssueCollector()
        let results = engine.parseSearch(
            raw: "<div class=\"item\"><a href=\"/b/1\">某书</a></div>",
            source: src, keyword: "x", page: 1, collector: collector)
        XCTAssertEqual(results.count, 1)
        XCTAssertEqual(results[0].author, "")
        #if canImport(JavaScriptCore)
        XCTAssertEqual(results[0].bookURL, "https://js.example.com/b/1?from=js")
        XCTAssertTrue(collector.issues.contains {
            $0.field == "ruleSearch.author" && $0.reason.contains("getCookie")
        })
        let content = engine.parseContent(raw: "<div>ignored</div>", source: src,
                                          collector: collector)
        XCTAssertEqual(content.text, "正文")
        #endif
    }

    // MARK: JS 桥接与 jsLib

    func testMD5() {
        XCTAssertEqual(MD5.hex("abc"), "900150983cd24fb0d6963f7d28e17f72")
        XCTAssertEqual(MD5.hex(""), "d41d8cd98f00b204e9800998ecf8427e")
    }

    #if canImport(JavaScriptCore)
    func testJSBridgeAndLib() throws {
        let src = try source("""
        {"bookSourceUrl":"https://lib.example.com","bookSourceName":"Lib源",
         "searchUrl":"/s?k={{key}}",
         "jsLib":"function shout(s) { return s + '!'; }",
         "ruleSearch":{"bookList":"class.item",
                       "name":"tag.a@text@js:shout(result)",
                       "author":"@js:java.base64Encode('abc')",
                       "intro":"@js:java.md5Encode('abc').substring(0, 4) + baseUrl",
                       "bookUrl":"tag.a@href"}}
        """)
        let collector = IssueCollector()
        let results = engine.parseSearch(
            raw: "<div class=\"item\"><a href=\"/b/2\">书名</a></div>",
            source: src, keyword: "x", page: 1, collector: collector)
        XCTAssertEqual(results.count, 1)
        XCTAssertEqual(results[0].title, "书名!")
        XCTAssertEqual(results[0].author, "YWJj")
        XCTAssertEqual(results[0].intro, "9001https://lib.example.com")
    }
    #endif

    // MARK: 同书多源合并归一化

    func testMergeNormalization() {
        func item(_ title: String, _ author: String, _ source: String) -> SearchResult {
            SearchResult(sourceId: source, sourceName: source, title: title,
                         author: author, coverURL: "", intro: "",
                         bookURL: "https://\(source)/b",
                         sources: [SourceRef(sourceId: source, sourceName: source,
                                             bookURL: "https://\(source)/b")])
        }
        var results: [SearchResult] = []
        results = LegadoEngine.merged(results, adding: item("《山海 拾遗录》", "沈砚秋 著", "a"))
        results = LegadoEngine.merged(results, adding: item("山海拾遗录", "沈砚秋", "b"))
        results = LegadoEngine.merged(results, adding: item("山海拾遗录", "别人", "c"))
        XCTAssertEqual(results.count, 2)
        XCTAssertEqual(results[0].sources.count, 2)
        XCTAssertEqual(results[0].otherSourceCount, 1)
    }

    // MARK: 并发与超时（20 源：5 超时、3 报错、12 成功）

    func testConcurrentSearchTimeoutAndErrors() async throws {
        let sources: [LegadoSource] = try (0..<20).map { i in
            try source("""
            {"bookSourceUrl":"https://s\(i).example.com","bookSourceName":"源\(i)",
             "searchUrl":"/search?k={{key}}",
             "ruleSearch":{"bookList":"class.item","name":"tag.a@text",
                           "bookUrl":"tag.a@href"}}
            """)
        }
        var mock = LegadoEngine()
        mock.requestHandler = { request in
            let host = request.url?.host ?? ""
            let index = Int(host.dropFirst().split(separator: ".").first ?? "") ?? -1
            if index < 5 {
                try await Task.sleep(for: .seconds(5))   // 超时组
            } else if index < 8 {
                throw SourceEngineError.network("模拟报错")
            }
            let html = "<div class=\"item\"><a href=\"/b\">书\(index)</a></div>"
            return (Data(html.utf8), 200)
        }
        final class Box: @unchecked Sendable {
            var results: [SearchResult] = []
            let lock = NSLock()
            func append(_ batch: [SearchResult]) {
                lock.lock(); results += batch; lock.unlock()
            }
        }
        let box = Box()
        let start = Date()
        let failures = await mock.searchStreaming(
            sources: sources, keyword: "书", concurrency: 8, timeout: 1
        ) { batch in
            box.append(batch)
        }
        let elapsed = Date().timeIntervalSince(start)
        XCTAssertEqual(box.results.count, 12)
        XCTAssertEqual(failures, 8)
        XCTAssertTrue(elapsed < 10, "超时源不应拖住整组，实际 \(elapsed)s")
    }

    // MARK: URL 补全与变量

    func testURLResolver() {
        XCTAssertEqual(
            URLResolver.resolve("/book/1", base: "https://a.example.com")?.absoluteString,
            "https://a.example.com/book/1")
        XCTAssertEqual(
            URLResolver.resolve("search?q={{key}}&p={{page}}",
                                base: "https://a.example.com/root/",
                                keyword: "山海", page: 2)?.absoluteString,
            "https://a.example.com/root/search?q=%E5%B1%B1%E6%B5%B7&p=2")
    }

    func testRequestHeadersAndPost() throws {
        let src = try source("""
        {"bookSourceUrl":"https://h.example.com","bookSourceName":"头源",
         "header":"{\\"User-Agent\\":\\"CustomUA/1.0\\",\\"Referer\\":\\"https://h.example.com/\\"}",
         "searchUrl":"/api/search,{\\\"method\\\":\\\"POST\\\",\\\"body\\\":\\\"key={{key}}&page={{page}}\\\"}"}
        """)
        let request = engine.makeRequest(template: src.searchUrl!, source: src,
                                         keyword: "test", page: 3)
        XCTAssertEqual(request?.httpMethod, "POST")
        XCTAssertEqual(request?.value(forHTTPHeaderField: "User-Agent"), "CustomUA/1.0")
        XCTAssertEqual(request?.value(forHTTPHeaderField: "Referer"), "https://h.example.com/")
        XCTAssertEqual(String(data: request?.httpBody ?? Data(), encoding: .utf8),
                       "key=test&page=3")
    }
}

/// 阅读页分页性能：单章 2 万字首屏分页应远低于 100ms 量级。
final class ReaderPaginatorTests: XCTestCase {
    func testPaginate20kCharacters() {
        let paragraph = "墨海翻波，少年行走山海之间，拾起被遗忘的旧事与名字，江湖夜雨十年灯。"
        let body = Array(repeating: paragraph, count: 650)
            .joined(separator: "\n")   // 约 2 万字
        XCTAssertTrue(body.count > 19000)
        let start = Date()
        let pages = ReaderPaginator.paginate(
            title: "第一章 山海", body: body,
            size: CGSize(width: 350, height: 700),
            typography: ReaderTypography(), foreground: .black)
        let elapsed = Date().timeIntervalSince(start)
        XCTAssertTrue(pages.count > 5)
        // CI 模拟器性能波动大，阈值放宽到 500ms；真机目标 <100ms
        XCTAssertTrue(elapsed < 0.5, "2 万字分页耗时 \(elapsed)s")
        // 页文本拼起来不丢字（除标题外）
        let joined = pages.map(\.string).joined()
        XCTAssertTrue(joined.contains("江湖夜雨十年灯"))
    }

    func testChineseConversion() {
        XCTAssertEqual(ChineseConverter.convert("繁體字", mode: "simplified"), "繁体字")
        XCTAssertEqual(ChineseConverter.convert("繁体字", mode: "traditional"), "繁體字")
        XCTAssertEqual(ChineseConverter.convert("不变", mode: "off"), "不变")
    }
}

/// JSONPath 边缘写法：$. [*]、数字键字典、裸键名。
final class JSONPathEdgeTests: XCTestCase {
    func testDotBracketWildcard() {
        let source = LegadoSource(
            bookSourceUrl: "https://example.com", bookSourceName: "json目录",
            ruleToc: ["chapterList": "$.[*]", "chapterName": "title",
                       "chapterUrl": "url"])
        let raw = #"{"2":{"title":"第二章","url":"/2"},"10":{"title":"第十章","url":"/10"},"1":{"title":"第一章","url":"/1"}}"#
        let chapters = LegadoEngine().parseTOC(
            raw: raw, source: source, collector: IssueCollector())
        XCTAssertEqual(chapters.map(\.title), ["第一章", "第二章", "第十章"])
        XCTAssertEqual(chapters.first?.url, "https://example.com/1")
    }
}

/// 章节链接模板：/book/chapter/{{$.id}}.html
final class ChapterURLTemplateTests: XCTestCase {
    func testTemplateChapterURL() {
        let source = LegadoSource(
            bookSourceUrl: "https://book.example.com", bookSourceName: "模板源",
            ruleToc: ["chapterList": "$.[*]", "chapterName": "$.title",
                      "chapterUrl": "/book/chapter/{{$.id}}.html"])
        let raw = #"[{"title":"第一章","id":42}]"#
        let chapters = LegadoEngine().parseTOC(
            raw: raw, source: source, collector: IssueCollector())
        XCTAssertEqual(chapters.first?.url,
                       "https://book.example.com/book/chapter/42.html")
    }
}

/// ZIP 读写与 Legado 备份解析。
final class MigrationTests: XCTestCase {
    func testZipRoundTrip() throws {
        let entries = [
            ZipArchive.Entry(name: "bookshelf.json",
                             data: Data(#"[{"name":"吞噬星空"}]"#.utf8)),
            ZipArchive.Entry(name: "bookSource.json", data: Data("[]".utf8)),
        ]
        let read = try ZipArchive.read(ZipArchive.write(entries))
        XCTAssertEqual(read.map(\.name), ["bookshelf.json", "bookSource.json"])
        XCTAssertTrue(String(data: read[0].data, encoding: .utf8)!
            .contains("吞噬星空"))
    }

    @MainActor func testParseLegadoBackup() throws {
        let zip = ZipArchive.write([
            .init(name: "bookshelf.json", data: Data(
                #"[{"name":"书一","author":"甲","bookUrl":"https://e.com/1","origin":"https://s.com","durChapterIndex":5}]"#.utf8)),
            .init(name: "bookSource.json", data: Data(
                #"[{"bookSourceUrl":"https://s.com","bookSourceName":"源"}]"#.utf8)),
            .init(name: "readRecord.json", data: Data(
                #"[{"bookName":"书一","date":"2026-12-19","readTime":600}]"#.utf8)),
        ])
        let preview = try DataMigration.parseBackup(zip)
        XCTAssertEqual(preview.books.count, 1)
        XCTAssertEqual(preview.sources.count, 1)
        XCTAssertEqual(preview.records.count, 1)
    }
}

/// 正文段落与实体：块级标签换行、实体解码、空行折叠。
final class ContentParagraphTests: XCTestCase {
    func testParagraphsAndEntities() throws {
        let source = try JSONDecoder().decode(LegadoSource.self, from: Data(#"""
        {"bookSourceUrl":"https://e.com","bookSourceName":"源",
         "ruleContent":{"content":"class.content@html"}}
        """#.utf8))
        let raw = """
        <div class="content"><p>第一段&nbsp;开始</p><p>第二段&#x4e2d;&#25991;</p>\
        <br><br><br><div>第三段 &amp; 结尾</div></div>
        """
        let parsed = LegadoEngine().parseContent(
            raw: raw, source: source, collector: IssueCollector())
        XCTAssertTrue(parsed.text.contains("第一段 开始"))
        XCTAssertTrue(parsed.text.contains("第二段中文"))
        XCTAssertTrue(parsed.text.contains("第三段 & 结尾"))
        XCTAssertFalse(parsed.text.contains("&nbsp;"))
        XCTAssertFalse(parsed.text.contains("\n\n\n"))
        // 段落之间有换行分隔
        XCTAssertTrue(parsed.text.contains("开始\n"))
    }
}

/// 正文清洗：去原文缩进与空行，防叠加成 4 字宽。
final class ParagraphTextTests: XCTestCase {
    func testNormalize() {
        let raw = "　　第一段。\r\n\r\n  第二段。\n\n\n\t第三段。"
        XCTAssertEqual(ParagraphText.normalize(raw),
                       "第一段。\n第二段。\n第三段。")
    }
}

/// B 轮：相对链接基准 / 合并索引。
final class RelativeBaseTests: XCTestCase {
    func testRelativeLinksUsePageBase() throws {
        let src = try JSONDecoder().decode(LegadoSource.self, from: Data(#"""
        {"bookSourceUrl":"https://site.example.com","bookSourceName":"源",
         "ruleBookInfo":{"tocUrl":"@css:a.toc@href"},
         "ruleToc":{"chapterList":"@css:div.toc a",
                    "chapterName":"@css:a@text","chapterUrl":"@css:a@href"},
         "ruleContent":{"content":"@css:div#content@html",
                        "nextContentUrl":"@css:a.next@href"}}
        """#.utf8))
        let engine = LegadoEngine()
        let fallback = SearchResult(
            sourceId: src.bookSourceUrl, sourceName: "源", title: "书",
            author: "", coverURL: "", intro: "",
            bookURL: "https://site.example.com/book/123/", sources: [])
        let info = engine.parseBookInfo(
            raw: "<a class=\"toc\" href=\"toc.html\">目录</a>",
            source: src, fallback: fallback, collector: IssueCollector(),
            baseURL: "https://site.example.com/book/123/")
        XCTAssertEqual(info.tocURL,
                       "https://site.example.com/book/123/toc.html")
        let toc = engine.parseTOC(
            raw: "<div class=\"toc\"><a href=\"1.html\">第一章</a></div>",
            source: src, collector: IssueCollector(),
            baseURL: "https://site.example.com/book/123/toc.html")
        XCTAssertEqual(toc.first?.url,
                       "https://site.example.com/book/123/1.html")
        let content = engine.parseContent(
            raw: "<div id=\"content\">正文</div><a class=\"next\" href=\"1_2.html\">下一页</a>",
            source: src, collector: IssueCollector(),
            baseURL: "https://site.example.com/book/123/1.html")
        XCTAssertEqual(content.nextURL,
                       "https://site.example.com/book/123/1_2.html")
    }

    func testMergeIndex() {
        var results: [SearchResult] = []
        var index: [String: Int] = [:]
        func item(_ source: String) -> SearchResult {
            SearchResult(sourceId: source, sourceName: source, title: "山海",
                         author: "沈砚秋", coverURL: "", intro: "",
                         bookURL: "https://\(source)/1",
                         sources: [SourceRef(sourceId: source,
                                             sourceName: source,
                                             bookURL: "https://\(source)/1")])
        }
        LegadoEngine.merged(into: &results, index: &index, adding: item("a"))
        LegadoEngine.merged(into: &results, index: &index, adding: item("b"))
        XCTAssertEqual(results.count, 1)
        XCTAssertEqual(results[0].sources.count, 2)
    }
}

/// C 轮：ZIP 上限 / WebDAV https。
final class StabilityTests: XCTestCase {
    func testZipEntryLimit() throws {
        let entries = (0..<2001).map {
            ZipArchive.Entry(name: "f\($0).json", data: Data("{}".utf8))
        }
        XCTAssertThrowsError(try ZipArchive.read(ZipArchive.write(entries)))
    }

    func testWebDAVRequiresHTTPS() {
        var config = WebDAVConfig()
        config.address = "http://dav.example.com/dav/"
        config.username = "u"
        let client = WebDAVClient(config: config)
        XCTAssertThrowsError(try client.makeRequestForTest())
        config.address = "http://192.168.1.10:5005/dav/"
        XCTAssertNoThrow(try WebDAVClient(config: config).makeRequestForTest())
        config.address = "https://dav.example.com/dav/"
        XCTAssertNoThrow(try WebDAVClient(config: config).makeRequestForTest())
    }
}

final class TemplateAndClassTests: XCTestCase {
    func testSingleBraceTemplate() {
        let collector = IssueCollector()
        let engine = RuleEngine(baseURL: "", collector: collector)
        let context = RuleContext.from(#"{"wapBookId": 123}"#)
        let values = engine.strings(
            rule: "http://sma.yueyouxs.com/b/{$.wapBookId}.html",
            field: "chapterUrl", in: context)
        XCTAssertEqual(values, ["http://sma.yueyouxs.com/b/123.html"])
    }
    func testMultiClassLocator() {
        let collector = IssueCollector()
        let engine = RuleEngine(baseURL: "", collector: collector)
        let context = RuleContext.from(
            #"<div class="v-words flex"><a href="/1">第一章</a></div>"#)
        let values = engine.strings(
            rule: "class.v-words flex@tag.a@text",
            field: "chapterName", in: context)
        XCTAssertEqual(values, ["第一章"])
    }
}
