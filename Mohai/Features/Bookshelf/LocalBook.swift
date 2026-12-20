import Foundation
import SwiftData

/// H组：本地书导入（TXT 分章）与导出 TXT。
enum LocalBook {
    struct ParsedChapter { let title: String; let content: String }

    /// 按「第X章/节/回/卷」标题行分章；无标题则整本一章。
    static func splitChapters(_ text: String) -> [ParsedChapter] {
        let pattern = #"(?m)^[ \t　]*第[0-9一二三四五六七八九十百千零两]+[章节回卷][^\n]{0,40}$"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else {
            return [ParsedChapter(title: "正文", content: text)]
        }
        let ns = text as NSString
        let matches = regex.matches(
            in: text, range: NSRange(location: 0, length: ns.length))
        guard matches.count >= 2 else {
            return [ParsedChapter(title: "正文", content: text)]
        }
        var chapters: [ParsedChapter] = []
        for (i, match) in matches.enumerated() {
            let title = ns.substring(with: match.range)
                .trimmingCharacters(in: .whitespaces)
            let start = match.range.location + match.range.length
            let end = i + 1 < matches.count
                ? matches[i + 1].range.location : ns.length
            let body = ns.substring(
                with: NSRange(location: start, length: max(0, end - start)))
                .trimmingCharacters(in: .whitespacesAndNewlines)
            chapters.append(ParsedChapter(title: title, content: body))
        }
        return chapters
    }

    @MainActor
    static func importTXT(url: URL, context: ModelContext) throws -> Book {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let data = try Data(contentsOf: url)
        let text = LegadoEngine.decode(data)
        guard !text.isEmpty else {
            throw NSError(domain: "LocalBook", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "文件为空或编码无法识别"])
        }
        let title = url.deletingPathExtension().lastPathComponent
        let chapters = splitChapters(text)
        let book = Book(
            id: "local|\(title)|\(data.count)",
            title: title, author: "本地导入",
            intro: "本地 TXT 导入，共 \(chapters.count) 章",
            sourceId: "local", bookURL: url.path,
            totalChapters: chapters.count)
        context.insert(book)
        for (index, parsed) in chapters.enumerated() {
            let chapter = Chapter(
                bookId: book.id, index: index, title: parsed.title,
                url: "", volumeTitle: "")
            chapter.content = parsed.content
            chapter.isCached = true
            context.insert(chapter)
        }
        try context.save()
        return book
    }

    /// 导出已缓存正文为 TXT 文件，返回文件 URL 供分享。
    @MainActor
    static func exportTXT(book: Book, context: ModelContext) throws -> URL {
        let bookId = book.id
        let descriptor = FetchDescriptor<Chapter>(
            predicate: #Predicate { $0.bookId == bookId },
            sortBy: [SortDescriptor(\Chapter.index)])
        let chapters = try context.fetch(descriptor)
        var text = "\(book.title)\n作者：\(book.author)\n\n"
        var exported = 0
        for chapter in chapters where !chapter.content.isEmpty {
            text += "\n\(chapter.title)\n\n\(chapter.content)\n"
            exported += 1
        }
        guard exported > 0 else {
            throw NSError(domain: "LocalBook", code: 2, userInfo: [
                NSLocalizedDescriptionKey: "还没有缓存正文，先缓存全本再导出"])
        }
        let dir = FileManager.default.urls(
            for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("export", isDirectory: true)
        try FileManager.default.createDirectory(
            at: dir, withIntermediateDirectories: true)
        let safe = book.title.replacingOccurrences(of: "/", with: "_")
        let file = dir.appendingPathComponent("\(safe).txt")
        try text.write(to: file, atomically: true, encoding: .utf8)
        return file
    }
}
