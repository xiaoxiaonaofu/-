import Foundation
import CoreSpotlight
import AppIntents

/// I7 系统集成：Spotlight 索引书架 + 继续阅读 AppIntent。
/// TTS 锁屏 Live Activity 需 Widget Extension target（当前工程无此 target、
/// 无签名侧载也无法验证），本轮明示不做，见交付报告。
enum SpotlightIndexer {
    static func index(_ books: [Book]) {
        let items = books.prefix(200).map { book in
            let attr = CSSearchableItemAttributeSet(contentType: .text)
            attr.title = book.title
            attr.contentDescription = "\(book.author) · 读到第 \(book.chapterIndex + 1) 章"
            attr.keywords = [book.title, book.author]
            return CSSearchableItem(uniqueIdentifier: "book-\(book.id)",
                                    domainIdentifier: "mohai.books",
                                    attributeSet: attr)
        }
        CSSearchableIndex.default().indexSearchableItems(items) { _ in }
    }
}

struct ContinueReadingIntent: AppIntent {
    static let title: LocalizedStringResource = "继续阅读"
    static let description = IntentDescription("打开墨海阅读，回到书架继续阅读")
    static let openAppWhenRun = true
    func perform() async throws -> some IntentResult {
        .result()
    }
}

struct MohaiShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(intent: ContinueReadingIntent(),
                    phrases: ["用 \(.applicationName) 继续阅读"],
                    shortTitle: "继续阅读",
                    systemImageName: "book.pages")
    }
}
