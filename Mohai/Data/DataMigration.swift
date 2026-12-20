import Foundation
import SwiftData

/// 数据搬运：Legado ZIP 备份导入 / 导出，字段映射对齐安卓「阅读」。
/// 映射失败的项进 failures 清单，用户可跳过继续导入。
/// B33：不再 @MainActor——线程归调用方管：导入用主 context 在主线程
/// 分批 yield；每日自动备份导出用后台 context 在 detached 任务跑。
enum DataMigration {
    enum Strategy: String, CaseIterable {
        case merge = "合并"
        case overwrite = "覆盖"
    }

    struct Preview {
        var sources: [[String: Any]] = []
        var books: [[String: Any]] = []
        var records: [[String: Any]] = []
        var rules: [[String: Any]] = []
        var failures: [String] = []
        var fileNames: [String] = []
    }

    struct Report {
        var sourcesImported = 0
        var booksImported = 0
        var chaptersImported = 0
        var recordsImported = 0
        var rulesImported = 0
        var skipped = 0
        var failures: [String] = []
    }

    // MARK: 解析备份 ZIP（只解析不落库，先给用户看清单）

    static func parseBackup(_ data: Data) throws -> Preview {
        let entries = try ZipArchive.read(data)
        var preview = Preview()
        preview.fileNames = entries.map(\.name)
        for entry in entries {
            let lower = entry.name.lowercased()
            let base = (lower as NSString).lastPathComponent
            guard base.hasSuffix(".json") else { continue }
            let parsed = try? JSONSerialization.jsonObject(with: entry.data)
            let list = (parsed as? [[String: Any]])
                ?? (parsed as? [String: Any]).map { [$0] }
            guard let list else {
                if ["bookshelf", "booksource", "readrecord", "replacerule"]
                    .contains(where: base.contains) {
                    preview.failures.append("\(entry.name)：JSON 解析失败，整文件跳过")
                }
                continue
            }
            if base.contains("booksource") {
                preview.sources += list
            } else if base.contains("bookshelf") || base == "books.json" {
                preview.books += list
            } else if base.contains("readrecord") {
                preview.records += list
            } else if base.contains("replacerule") {
                preview.rules += list
            }
        }
        if preview.sources.isEmpty && preview.books.isEmpty
            && preview.records.isEmpty && preview.rules.isEmpty {
            preview.failures.append(
                "ZIP 里没找到 bookshelf/bookSource/readRecord 等文件（共 \(entries.count) 个文件）")
        }
        return preview
    }

    // MARK: 导入落库

    /// B33：async 分批落库，每 200 项 save + yield 让出主线程，
    /// 大备份导入不冻 UI。@MainActor 保证主 context 只在主线程碰
    /// （nonisolated async 会跑到全局执行器，不能用）。
    @MainActor
    static func apply(_ preview: Preview, strategy: Strategy,
                      context: ModelContext) async -> Report {
        var report = Report(failures: preview.failures)
        if strategy == .overwrite {
            for book in (try? context.fetch(FetchDescriptor<Book>())) ?? [] {
                context.delete(book)
            }
            for source in (try? context.fetch(FetchDescriptor<BookSource>())) ?? [] {
                context.delete(source)
            }
            for rule in (try? context.fetch(FetchDescriptor<ReplaceRule>())) ?? [] {
                context.delete(rule)
            }
            for chapter in (try? context.fetch(FetchDescriptor<Chapter>())) ?? [] {
                context.delete(chapter)
            }
        }

        // 书源：rawJSON 原样保存，导入导出不丢字段
        let existingSources = Dictionary(
            ((try? context.fetch(FetchDescriptor<BookSource>())) ?? [])
                .map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        for (index, dict) in preview.sources.enumerated() {
            guard let url = dict["bookSourceUrl"] as? String, !url.isEmpty,
                  let name = dict["bookSourceName"] as? String, !name.isEmpty
            else {
                report.skipped += 1
                report.failures.append("书源第 \(index + 1) 项：缺 bookSourceUrl 或 bookSourceName")
                continue
            }
            let raw = (try? JSONSerialization.data(withJSONObject: dict))
                .flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
            let issues = CompatibilityChecker.check(
                (try? JSONDecoder().decode(LegadoSource.self,
                                           from: Data(raw.utf8)))
                    ?? LegadoSource(bookSourceUrl: url, bookSourceName: name))
            let compatStatus = issues.isEmpty ? "full" : "partial"
            let compatReport = issues
                .map { "\($0.field)：\($0.reason)" }
                .joined(separator: "\n")
            if let existing = existingSources[url] {
                existing.name = name
                existing.group = dict["bookSourceGroup"] as? String ?? existing.group
                existing.enabled = dict["enabled"] as? Bool ?? existing.enabled
                existing.rawJSON = raw
                existing.compatibility = compatStatus
                existing.compatibilityReport = compatReport
            } else {
                context.insert(BookSource(
                    id: url, name: name,
                    group: dict["bookSourceGroup"] as? String ?? "",
                    type: intValue(dict["bookSourceType"]) ?? 0,
                    enabled: dict["enabled"] as? Bool ?? true,
                    sortOrder: intValue(dict["customOrder"]) ?? index,
                    rawJSON: raw,
                    compatibility: compatStatus,
                    compatibilityReport: compatReport))
            }
            report.sourcesImported += 1
            if report.sourcesImported % 200 == 0 {
                try? context.save()
                await Task.yield()
            }
        }

        // B31：已有章节按 bookId -> index 建索引，合并导入时
        // 更新已有章节而非重复插入，且保住已缓存正文。
        var chaptersByBook: [String: [Int: Chapter]] = [:]
        for chapter in (try? context.fetch(FetchDescriptor<Chapter>())) ?? [] {
            chaptersByBook[chapter.bookId, default: [:]][chapter.index] = chapter
        }

        // 书架
        let existingBooks = Dictionary(
            ((try? context.fetch(FetchDescriptor<Book>())) ?? [])
                .map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var bookIdByTitle: [String: String] = [:]
        for (index, dict) in preview.books.enumerated() {
            guard let title = (dict["name"] as? String)
                    ?? (dict["title"] as? String), !title.isEmpty else {
                report.skipped += 1
                report.failures.append("书籍第 \(index + 1) 项：缺书名")
                continue
            }
            let origin = (dict["origin"] as? String)
                ?? (dict["sourceId"] as? String) ?? ""
            let bookURL = (dict["bookUrl"] as? String)
                ?? (dict["bookURL"] as? String) ?? ""
            let id = origin + "|" + bookURL
            let lastRead = dateValue(dict["lastCheckTime"])
                ?? dateValue(dict["latestChapterTime"]) ?? .now
            let chapterIndex = intValue(dict["durChapterIndex"])
                ?? intValue(dict["chapterIndex"]) ?? 0
            let chapterOffset = doubleValue(dict["durChapterPos"])
                ?? doubleValue(dict["chapterOffset"]) ?? 0
            if let existing = existingBooks[id] {
                // 合并：进度以最后阅读新的一边为准
                if lastRead >= existing.lastReadAt {
                    existing.chapterIndex = chapterIndex
                    existing.chapterOffset = chapterOffset
                    existing.lastReadAt = lastRead
                }
                existing.title = title
                existing.author = dict["author"] as? String ?? existing.author
                existing.coverURL = dict["coverUrl"] as? String ?? existing.coverURL
                existing.intro = dict["intro"] as? String ?? existing.intro
                existing.totalChapters = intValue(dict["totalChapterNum"])
                    ?? existing.totalChapters
                bookIdByTitle[title] = id
            } else {
                let book = Book(
                    id: id, title: title,
                    author: dict["author"] as? String ?? "",
                    coverURL: dict["coverUrl"] as? String ?? "",
                    intro: dict["intro"] as? String ?? "",
                    sourceId: origin, bookURL: bookURL,
                    group: (dict["groupName"] as? String) ?? "默认",
                    pinned: dict["pinned"] as? Bool ?? false,
                    lastReadAt: lastRead,
                    chapterIndex: chapterIndex,
                    chapterOffset: chapterOffset,
                    totalChapters: intValue(dict["totalChapterNum"]) ?? 0)
                context.insert(book)
                bookIdByTitle[title] = id
            }
            report.booksImported += 1

            // 备份里若带章节列表，一并映射（B31 合并保正文）
            if let chapters = dict["chapters"] as? [[String: Any]] {
                for (chapterIdx, chapterDict) in chapters.enumerated() {
                    guard let chapterTitle = chapterDict["title"] as? String
                    else { continue }
                    let chapterIndex = intValue(chapterDict["index"]) ?? chapterIdx
                    let incomingContent = chapterDict["content"] as? String ?? ""
                    if let existing = chaptersByBook[id]?[chapterIndex] {
                        // 合并：更新元数据；备份正文为空时保住本地已缓存
                        // 正文，备份带正文时以备份为准。绝不重复插入
                        // （旧版盲插同 id 章节，空正文会盖掉缓存）。
                        existing.title = chapterTitle
                        let incomingURL = chapterDict["url"] as? String ?? ""
                        if !incomingURL.isEmpty { existing.url = incomingURL }
                        existing.volumeTitle =
                            chapterDict["volumeTitle"] as? String
                            ?? existing.volumeTitle
                        existing.content = mergedChapterContent(
                            existing: existing.content,
                            incoming: incomingContent)
                        existing.isCached = !existing.content.isEmpty
                    } else {
                        let created = Chapter(
                            bookId: id,
                            index: chapterIndex,
                            title: chapterTitle,
                            url: chapterDict["url"] as? String ?? "",
                            volumeTitle: chapterDict["volumeTitle"] as? String ?? "",
                            isCached: !incomingContent.isEmpty,
                            content: incomingContent)
                        context.insert(created)
                        chaptersByBook[id, default: [:]][chapterIndex] = created
                    }
                    report.chaptersImported += 1
                    if report.chaptersImported % 200 == 0 {
                        try? context.save()
                        await Task.yield()
                    }
                }
            }
            if report.booksImported % 200 == 0 {
                try? context.save()
                await Task.yield()
            }
        }

        // 阅读记录 -> ReadingSession
        for (recordIdx, dict) in preview.records.enumerated() {
            let title = dict["bookName"] as? String ?? ""
            let seconds = intValue(dict["readTime"]) ?? 0
            guard seconds > 0 else { continue }
            let date = (dict["date"] as? String).flatMap(parseDay) ?? .now
            context.insert(ReadingSession(
                bookId: bookIdByTitle[title] ?? title,
                startedAt: date, durationSeconds: seconds))
            report.recordsImported += 1
            if (recordIdx + 1) % 200 == 0 {
                try? context.save()
                await Task.yield()
            }
        }

        // 替换规则
        for (ruleIdx, dict) in preview.rules.enumerated() {
            guard let pattern = dict["pattern"] as? String, !pattern.isEmpty
            else { continue }
            context.insert(ReplaceRule(
                name: dict["name"] as? String ?? "导入规则",
                pattern: pattern,
                replacement: dict["replacement"] as? String ?? "",
                isRegex: dict["isRegex"] as? Bool ?? true,
                enabled: dict["isEnabled"] as? Bool ?? true,
                bookId: ""))
            report.rulesImported += 1
            if (ruleIdx + 1) % 200 == 0 {
                try? context.save()
                await Task.yield()
            }
        }

        try? context.save()
        return report
    }

    /// B31 章节正文合并规则：备份带正文以备份为准，
    /// 备份为空保住本地已缓存正文（合并导入不丢缓存）。
    static func mergedChapterContent(existing: String,
                                     incoming: String) -> String {
        incoming.isEmpty ? existing : incoming
    }

    // MARK: 导出（结构贴近 Legado，可搬回安卓）

    static func exportBackup(context: ModelContext) -> Data {
        let sources = (try? context.fetch(FetchDescriptor<BookSource>())) ?? []
        let books = (try? context.fetch(FetchDescriptor<Book>())) ?? []
        let records = (try? context.fetch(FetchDescriptor<ReadingSession>())) ?? []
        let rules = (try? context.fetch(FetchDescriptor<ReplaceRule>())) ?? []

        let sourceObjects: [[String: Any]] = sources.compactMap {
            (try? JSONSerialization.jsonObject(with: Data($0.rawJSON.utf8)))
                as? [String: Any]
        }
        let bookObjects: [[String: Any]] = books.map { book in
            [
                "name": book.title,
                "author": book.author,
                "coverUrl": book.coverURL,
                "intro": book.intro,
                "origin": book.sourceId,
                "bookUrl": book.bookURL,
                "durChapterIndex": book.chapterIndex,
                "durChapterPos": book.chapterOffset,
                "totalChapterNum": book.totalChapters,
                "lastCheckTime": Int(book.lastReadAt.timeIntervalSince1970 * 1000),
                "type": 0,
            ]
        }
        let dayFormatter = DateFormatter()
        dayFormatter.dateFormat = "yyyy-MM-dd"
        let titleById = Dictionary(books.map { ($0.id, $0.title) },
                                   uniquingKeysWith: { first, _ in first })
        let recordObjects: [[String: Any]] = records.map {
            [
                "bookName": titleById[$0.bookId] ?? $0.bookId,
                "date": dayFormatter.string(from: $0.startedAt),
                "readTime": $0.durationSeconds,
            ]
        }
        let ruleObjects: [[String: Any]] = rules.map {
            [
                "name": $0.name, "pattern": $0.pattern,
                "replacement": $0.replacement, "isRegex": $0.isRegex,
                "isEnabled": $0.enabled,
            ]
        }
        func jsonData(_ object: Any) -> Data {
            (try? JSONSerialization.data(
                withJSONObject: object, options: [.prettyPrinted])) ?? Data("[]".utf8)
        }
        return ZipArchive.write([
            .init(name: "bookSource.json", data: jsonData(sourceObjects)),
            .init(name: "bookshelf.json", data: jsonData(bookObjects)),
            .init(name: "readRecord.json", data: jsonData(recordObjects)),
            .init(name: "replaceRule.json", data: jsonData(ruleObjects)),
            .init(name: "mohai-meta.json", data: jsonData([
                "app": "墨海", "exportedAt": ISO8601DateFormatter().string(from: .now),
                "sources": sources.count, "books": books.count,
            ])),
        ])
    }

    // MARK: 迁移检查统计

    struct Stats {
        var sourceCount = 0
        var bookCount = 0
        var parseableRatio = 0.0      // 可解析源占比（full+partial 中 full 占比另计）
        var fullCount = 0
        var partialCount = 0
        var missingCover = 0
        var missingAuthor = 0
        var missingIntro = 0
        var missingBookURL = 0
        var sourcesMissingSearch = 0
    }

    static func stats(context: ModelContext) -> Stats {
        var stats = Stats()
        let sources = (try? context.fetch(FetchDescriptor<BookSource>())) ?? []
        let books = (try? context.fetch(FetchDescriptor<Book>())) ?? []
        stats.sourceCount = sources.count
        stats.bookCount = books.count
        stats.fullCount = sources.filter { $0.compatibility == "full" }.count
        stats.partialCount = sources.filter { $0.compatibility == "partial" }.count
        if !sources.isEmpty {
            stats.parseableRatio = Double(stats.fullCount) / Double(sources.count)
        }
        stats.missingCover = books.filter { $0.coverURL.isEmpty }.count
        stats.missingAuthor = books.filter { $0.author.isEmpty }.count
        stats.missingIntro = books.filter { $0.intro.isEmpty }.count
        stats.missingBookURL = books.filter { $0.bookURL.isEmpty }.count
        stats.sourcesMissingSearch = sources.filter {
            !$0.rawJSON.contains("searchUrl")
        }.count
        return stats
    }

    // MARK: 宽容取值

    private static func intValue(_ value: Any?) -> Int? {
        if let n = value as? NSNumber { return n.intValue }
        if let s = value as? String { return Int(s) }
        return nil
    }

    private static func doubleValue(_ value: Any?) -> Double? {
        if let n = value as? NSNumber { return n.doubleValue }
        if let s = value as? String { return Double(s) }
        return nil
    }

    private static func dateValue(_ value: Any?) -> Date? {
        guard let millis = doubleValue(value), millis > 0 else { return nil }
        // Legado 存毫秒；小于 1e11 当秒处理
        return Date(timeIntervalSince1970: millis > 1e11 ? millis / 1000 : millis)
    }

    private static func parseDay(_ text: String) -> Date? {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter.date(from: text)
    }
}
