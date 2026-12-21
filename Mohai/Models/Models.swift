import Foundation
import SwiftData

// MARK: - 书源

@Model
final class BookSource {
    @Attribute(.unique) var id: String            // bookSourceUrl
    var name: String                              // bookSourceName
    var group: String                             // bookSourceGroup
    var type: Int                                 // bookSourceType: 0 文本 / 1 音频 / 2 图片 / 3 文件
    var enabled: Bool
    var sortOrder: Int
    /// 完整 Legado 规则 JSON 原文，引擎解析时再解码，保证导入导出不丢字段。
    var rawJSON: String
    /// 兼容性：full / partial / unknown，导入时由兼容性检查写入。
    var compatibility: String
    var compatibilityReport: String               // 逐条失败字段与原因，换行分隔
    var importedAt: Date
    // 测速评优（带默认值，SwiftData 自动轻量迁移，无 MigrationPlan）
    var lastTestAt: Date? = nil
    var latencyMs: Int = 0
    var grade: String = "untested"   // swift/good/fair/slow/dead/untested
    var failStage: String = ""       // search/detail/toc/content/parse

    init(id: String, name: String, group: String = "", type: Int = 0,
         enabled: Bool = true, sortOrder: Int = 0, rawJSON: String = "{}",
         compatibility: String = "unknown", compatibilityReport: String = "") {
        self.id = id
        self.name = name
        self.group = group
        self.type = type
        self.enabled = enabled
        self.sortOrder = sortOrder
        self.rawJSON = rawJSON
        self.compatibility = compatibility
        self.compatibilityReport = compatibilityReport
        self.importedAt = .now
    }
}

// MARK: - 书籍

@Model
final class Book {
    @Attribute(.unique) var id: String            // sourceId + bookUrl
    var title: String
    var author: String
    var coverURL: String
    var intro: String
    var sourceId: String
    var bookURL: String
    var group: String
    var pinned: Bool
    var lastReadAt: Date
    var chapterIndex: Int                         // 当前章节序号
    var chapterOffset: Double                     // 章内进度 0~1
    var totalChapters: Int
    /// 封面主色（十六进制），强调色跟随书封。
    var accentHex: UInt32
    var inShelf: Bool = true   // v2.8 搜索直达阅读的临时书为 false，HUD 加入书架后 true

    init(id: String, title: String, author: String, coverURL: String = "",
         intro: String = "", sourceId: String, bookURL: String = "",
         group: String = "默认", pinned: Bool = false,
         lastReadAt: Date = .now, chapterIndex: Int = 0,
         chapterOffset: Double = 0, totalChapters: Int = 0,
         accentHex: UInt32 = 0x2E5C6B) {
        self.id = id
        self.title = title
        self.author = author
        self.coverURL = coverURL
        self.intro = intro
        self.sourceId = sourceId
        self.bookURL = bookURL
        self.group = group
        self.pinned = pinned
        self.lastReadAt = lastReadAt
        self.chapterIndex = chapterIndex
        self.chapterOffset = chapterOffset
        self.totalChapters = totalChapters
        self.accentHex = accentHex
    }

    var progress: Double {
        guard totalChapters > 0 else { return 0 }
        return min(1, (Double(chapterIndex) + chapterOffset) / Double(totalChapters))
    }
}

@Model
final class Chapter {
    @Attribute(.unique) var id: String            // bookId#index
    var bookId: String
    var index: Int
    var title: String
    var url: String
    var volumeTitle: String                       // 卷名，可空
    var isCached: Bool
    var content: String                           // 已缓存正文

    init(bookId: String, index: Int, title: String, url: String = "",
         volumeTitle: String = "", isCached: Bool = false, content: String = "") {
        self.id = "\(bookId)#\(index)"
        self.bookId = bookId
        self.index = index
        self.title = title
        self.url = url
        self.volumeTitle = volumeTitle
        self.isCached = isCached
        self.content = content
    }
}

@Model
final class Bookmark {
    var bookId: String
    var chapterIndex: Int
    var offset: Double
    var excerpt: String
    var createdAt: Date

    init(bookId: String, chapterIndex: Int, offset: Double, excerpt: String) {
        self.bookId = bookId
        self.chapterIndex = chapterIndex
        self.offset = offset
        self.excerpt = excerpt
        self.createdAt = .now
    }
}

@Model
final class Note {
    var bookId: String
    var chapterIndex: Int
    var selectedText: String
    var note: String
    var createdAt: Date

    init(bookId: String, chapterIndex: Int, selectedText: String, note: String) {
        self.bookId = bookId
        self.chapterIndex = chapterIndex
        self.selectedText = selectedText
        self.note = note
        self.createdAt = .now
    }
}

@Model
final class ReplaceRule {
    @Attribute(.unique) var id: String
    var name: String
    var pattern: String
    var replacement: String
    var isRegex: Bool
    var enabled: Bool
    var bookId: String                            // 空 = 全局规则
    var sortIndex: Int = 0
    var createdAt: Date = Date.now

    init(id: String = UUID().uuidString, name: String, pattern: String,
         replacement: String, isRegex: Bool = true, enabled: Bool = true,
         bookId: String = "") {
        self.id = id
        self.name = name
        self.pattern = pattern
        self.replacement = replacement
        self.isRegex = isRegex
        self.enabled = enabled
        self.bookId = bookId
    }
}

/// 阅读统计：一次阅读会话一条。
@Model
final class ReadingSession {
    var bookId: String
    var startedAt: Date
    var durationSeconds: Int

    init(bookId: String, startedAt: Date = .now, durationSeconds: Int = 0) {
        self.bookId = bookId
        self.startedAt = startedAt
        self.durationSeconds = durationSeconds
    }
}


@Model
final class ReadingStat {
    var day: Date
    var bookId: String
    var seconds: Int
    var chars: Int
    init(day: Date, bookId: String, seconds: Int = 0, chars: Int = 0) {
        self.day = day; self.bookId = bookId
        self.seconds = seconds; self.chars = chars
    }
}
