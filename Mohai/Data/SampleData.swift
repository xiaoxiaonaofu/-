import Foundation
import SwiftData

/// 第一版假数据：只为把 UI 壳填满，不内置任何真实书源或书库。
enum SampleData {
    static func seedIfNeeded(_ context: ModelContext) {
        let bookCount = (try? context.fetchCount(FetchDescriptor<Book>())) ?? 0
        guard bookCount == 0 else { return }

        let sources: [BookSource] = [
            BookSource(id: "https://example.com/source-a", name: "示例书源 A",
                       group: "示例", sortOrder: 0, compatibility: "full"),
            BookSource(id: "https://example.com/source-b", name: "示例书源 B",
                       group: "示例", sortOrder: 1, compatibility: "partial",
                       compatibilityReport: "ruleContent.content：使用了 java.* 调用，iOS 无对应运行时"),
            BookSource(id: "https://example.com/source-c", name: "示例书源 C",
                       group: "备用", enabled: false, sortOrder: 2, compatibility: "unknown"),
        ]
        sources.forEach { context.insert($0) }

        let now = Date.now
        let books: [Book] = [
            Book(id: "sample-1", title: "山海拾遗录", author: "沈砚秋",
                 intro: "少年行走山海之间，拾起被遗忘的旧事与名字。",
                 sourceId: sources[0].id, group: "在读", pinned: true,
                 lastReadAt: now, chapterIndex: 128, chapterOffset: 0.42,
                 totalChapters: 412, accentHex: 0x2E5C6B),
            Book(id: "sample-2", title: "长夜有光", author: "顾临渊",
                 intro: "一座不熄灯的城，一段跨越十年的守望。",
                 sourceId: sources[0].id, group: "在读",
                 lastReadAt: now.addingTimeInterval(-3600 * 5),
                 chapterIndex: 36, chapterOffset: 0.8, totalChapters: 260,
                 accentHex: 0x8C5A2B),
            Book(id: "sample-3", title: "雾桥镇", author: "白鹭洲",
                 intro: "雾起时桥的那头，总有人在等一个答案。",
                 sourceId: sources[1].id, group: "悬疑",
                 lastReadAt: now.addingTimeInterval(-86400 * 2),
                 chapterIndex: 12, chapterOffset: 0.15, totalChapters: 188,
                 accentHex: 0x4A5D75),
            Book(id: "sample-4", title: "人间烟火集", author: "苏小满",
                 intro: "市井里的饭菜香，和普通人热气腾腾的一生。",
                 sourceId: sources[1].id, group: "随笔",
                 lastReadAt: now.addingTimeInterval(-86400 * 6),
                 chapterIndex: 54, chapterOffset: 0.6, totalChapters: 96,
                 accentHex: 0xA65A3A),
            Book(id: "sample-5", title: "星尘远征队", author: "陆星河",
                 intro: "最后一艘远征舰，载着人类最后的坐标。",
                 sourceId: sources[0].id, group: "科幻",
                 lastReadAt: now.addingTimeInterval(-86400 * 11),
                 chapterIndex: 201, chapterOffset: 0.3, totalChapters: 530,
                 accentHex: 0x3B3F6B),
            Book(id: "sample-6", title: "青梅煮酒", author: "温如玉",
                 intro: "江湖夜雨十年灯，故人重逢在酒香里。",
                 sourceId: sources[2].id, group: "武侠",
                 lastReadAt: now.addingTimeInterval(-86400 * 20),
                 chapterIndex: 8, chapterOffset: 0.05, totalChapters: 320,
                 accentHex: 0x5C7351),
        ]
        books.forEach { context.insert($0) }

        // 给第一本书造目录与正文，阅读页直接能读。
        let titles = ["楔子 · 山门夜话", "第一章 拾遗人", "第二章 无名碑",
                      "第三章 雾起青冥", "第四章 旧名字", "第五章 归途"]
        for (i, title) in titles.enumerated() {
            context.insert(Chapter(
                bookId: "sample-1", index: i, title: title,
                volumeTitle: i == 0 ? "卷一 · 入山" : "",
                isCached: i < 3,
                content: i < 3 ? SampleText.chapter(i) : ""
            ))
        }
        try? context.save()
    }
}

enum SampleText {
    static func chapter(_ index: Int) -> String {
        let paragraphs = [
            "夜色漫过山门的时候，沈砚秋正坐在石阶上擦他的旧匣子。匣子里没有金银，只有一叠写满名字的纸，每一张都薄得像要化在风里。",
            "师父说过，山海之间散落着许多被遗忘的名字。拾遗人要做的，就是把它们一个个捡回来，擦干净，再送回该去的地方。",
            "山风穿过松林，带着潮湿的松脂气。远处有灯火明灭，像是谁在雾里提着灯，慢慢地走，又慢慢地停。",
            "他把匣子合上，站起身。石阶下的小路被月光照得发白，一直延伸到看不见的雾里去。",
            "“走吧。”他对自己说，“今晚还有一个名字等着回家。”",
            "雾气在脚边翻涌，山门在身后渐渐隐去。前方的路还长，而他手里的灯，刚刚亮起来。",
        ]
        let rotated = Array(paragraphs.dropFirst(index % paragraphs.count))
            + Array(paragraphs.prefix(index % paragraphs.count))
        return rotated.joined(separator: "\n")
    }
}
