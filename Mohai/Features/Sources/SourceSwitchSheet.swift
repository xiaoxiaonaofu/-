import SwiftUI
import SwiftData

/// 换源：书架与阅读页共用。
struct SourceSwitchSheet: View {
    let book: Book
    var onSwitched: (() -> Void)? = nil

    @Environment(\.modelContext) private var context
    @Environment(\.dismiss) private var dismiss
    @State private var candidates: [SearchResult] = []
    @State private var searching = false
    @State private var errorMessage: String?
    @State private var searchDone = 0
    @State private var searchTotal = 0

    var body: some View {
        NavigationStack {
            List {
                if searching {
                    VStack(alignment: .leading, spacing: 6) {
                        HStack(spacing: 12) {
                            ProgressView()
                            Text(searchTotal > 0
                                 ? "搜索《\(book.title)》\(searchDone)/\(searchTotal) · 已找到 \(candidates.count) 个"
                                 : "正在已启用书源里搜索《\(book.title)》…")
                                .font(.subheadline)
                        }
                        if searchTotal > 0 {
                            ProgressView(value: Double(searchDone),
                                         total: Double(max(searchTotal, 1)))
                        }
                    }
                }
                if let errorMessage {
                    Label(errorMessage, systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.orange)
                }
                ForEach(candidates) { candidate in
                    NavigationLink {
                        SourceSwitchPreview(book: book, candidate: candidate,
                                            sources: enabledLegadoSources()) {
                            Task { await applySwitch(candidate) }
                        }
                    } label: {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(candidate.sourceName)
                                .foregroundStyle(.primary)
                            Text(candidate.intro.isEmpty
                                 ? candidate.bookURL : candidate.intro)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(2)
                        }
                    }
                }
                if !searching, candidates.isEmpty, errorMessage == nil {
                    Text("没搜到同名书，换个时间再试或先启用更多书源")
                        .foregroundStyle(.secondary)
                }
            }
            .navigationTitle("换源")
            .navigationBarTitleDisplayMode(.inline)
        }
        .presentationDetents([.medium, .large])
        .task { await searchCandidates() }
    }

    static func normalizedTitle(_ t: String) -> String {
        t.filter { !$0.isWhitespace && !$0.isPunctuation }
    }
    /// B8/B9 换源进度映射：标题精确匹配优先，未命中比例。
    static func mappedChapterIndex(currentTitle: String,
                                   tocTitles: [String],
                                   oldRatio: Double) -> Int {
        if !currentTitle.isEmpty,
           let hit = tocTitles.firstIndex(where: {
               normalizedTitle($0) == normalizedTitle(currentTitle)
           }) { return hit }
        return min(max(0, Int(oldRatio * Double(tocTitles.count))),
                   max(0, tocTitles.count - 1))
    }

    private func enabledLegadoSources() -> [LegadoSource] {
        let descriptor = FetchDescriptor<BookSource>(
            predicate: #Predicate { $0.enabled })
        let stored = (try? context.fetch(descriptor)) ?? []
        return stored.compactMap {
            try? JSONDecoder().decode(LegadoSource.self,
                                      from: Data($0.rawJSON.utf8))
        }
    }

    private func searchCandidates() async {
        searching = true
        errorMessage = nil
        defer { searching = false }
        let sources = enabledLegadoSources()
        guard !sources.isEmpty else {
            errorMessage = "没有已启用的书源，先去书源管理启用几个"
            return
        }
        let title = book.title
        let author = book.author
        candidates = []
        // B11 grade 字典搜索前 fetch 一次
        let grades = Dictionary(
            uniqueKeysWithValues: ((try? context.fetch(
                FetchDescriptor<BookSource>())) ?? [])
                .map { ($0.id, $0.grade) })
        searchDone = 0; searchTotal = sources.count
        // v2.8 换源流式+进度：单源超时 20→10s、并发 12，结果边到边显示，
        // 不再等全部源搜完才停转圈
        let failures = await LegadoEngine().searchStreaming(
            sources: sources, keyword: title, concurrency: 12,
            timeout: 10,
            onProgress: { done, total in
                await MainActor.run { searchDone = done; searchTotal = total }
            }) { batch in
            await MainActor.run {
                for item in batch where item.title == title
                    && (author.isEmpty || item.author.isEmpty
                        || item.author.contains(author)
                        || author.contains(item.author))
                    && !candidates.contains(where: {
                        $0.sourceId == item.sourceId
                            && $0.bookURL == item.bookURL
                    }) {
                    candidates.append(item)
                }
                // 优先级：测速档位好的源排前面
                let gradeOrder = ["swift": 0, "good": 1, "fair": 2,
                                  "slow": 3, "untested": 4, "dead": 5]
                candidates.sort {
                    (gradeOrder[grades[$0.sourceId] ?? "untested"] ?? 4)
                        < (gradeOrder[grades[$1.sourceId] ?? "untested"] ?? 4)
                }
            }
        }
        if candidates.isEmpty {
            errorMessage = failures > 0
                ? "没搜到同名书（\(failures) 个源搜索失败），稍后再试"
                : "没搜到同名书"
        }
    }

    private func applySwitch(_ candidate: SearchResult) async {
        let sources = enabledLegadoSources()
        guard let source = sources.first(where: {
            $0.bookSourceUrl == candidate.sourceId
        }) else {
            errorMessage = "找不到这个来源的原始数据"
            return
        }
        do {
            let toc = try await LegadoEngine()
                .tableOfContents(source: source, bookURL: candidate.bookURL)
            guard !toc.isEmpty else {
                errorMessage = "这个来源没解析出目录，换一个试试"
                return
            }
            // B9 先按当前章标题精确匹配（去空白标点），未命中再比例
            let bookIdForTitle = book.id
            let curIdx = book.chapterIndex
            let curTitle = ((try? context.fetch(FetchDescriptor<Chapter>(
                predicate: #Predicate {
                    $0.bookId == bookIdForTitle && $0.index == curIdx
                }))) ?? []).first?.title ?? ""
            let oldRatio = book.totalChapters > 0
                ? Double(book.chapterIndex) / Double(book.totalChapters) : 0
            book.sourceId = candidate.sourceId
            book.bookURL = candidate.bookURL
            book.totalChapters = toc.count
            book.chapterIndex = Self.mappedChapterIndex(
                currentTitle: curTitle, tocTitles: toc.map(\.title),
                oldRatio: oldRatio)
            book.chapterOffset = 0
            let bookId = book.id
            let oldDescriptor = FetchDescriptor<Chapter>(
                predicate: #Predicate { $0.bookId == bookId })
            for old in (try? context.fetch(oldDescriptor)) ?? [] {
                context.delete(old)
            }
            for (index, info) in toc.enumerated() {
                context.insert(Chapter(bookId: bookId, index: index,
                                       title: info.title, url: info.url,
                                       volumeTitle: info.volumeTitle))
            }
            try context.save()
            dismiss()
            onSwitched?()
        } catch {
            errorMessage = "换源失败：\(error.localizedDescription)"
        }
    }
}

/// B10 换源目录预览：总章数/当前章匹配高亮/前30章+搜索，确认才 apply。
struct SourceSwitchPreview: View {
    let book: Book
    let candidate: SearchResult
    let sources: [LegadoSource]
    var onConfirm: () -> Void
    @Environment(\.modelContext) private var context
    @State private var toc: [ChapterInfo] = []
    @State private var errorMessage: String?
    @State private var searchText = ""
    @State private var currentTitle = ""

    private func norm(_ t: String) -> String {
        t.filter { !$0.isWhitespace && !$0.isPunctuation }
    }
    private var shown: [ChapterInfo] {
        let base = searchText.isEmpty ? Array(toc.prefix(30))
            : toc.filter { $0.title.contains(searchText) }
        return Array(base.prefix(30))
    }
    var body: some View {
        List {
            if let errorMessage {
                Label(errorMessage, systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.orange)
            } else if toc.isEmpty {
                HStack { ProgressView(); Text("正在加载目录…") }
            } else {
                Text("共 \(toc.count) 章 · 当前章：\(currentTitle)")
                    .font(.caption).foregroundStyle(.secondary)
                ForEach(shown) { chapter in
                    Text(chapter.title)
                        .foregroundStyle(
                            norm(chapter.title) == norm(currentTitle)
                                && !currentTitle.isEmpty
                                ? Color.accentColor : .primary)
                        .fontWeight(norm(chapter.title) == norm(currentTitle)
                                    && !currentTitle.isEmpty
                                    ? .bold : .regular)
                }
            }
        }
        .searchable(text: $searchText, prompt: "搜索章节")
        .navigationTitle(candidate.sourceName)
        .navigationBarTitleDisplayMode(.inline)
        .safeAreaInset(edge: .bottom) {
            Button("换到这个源") { onConfirm() }
                .buttonStyle(PressableProminentButtonStyle())
                .disabled(toc.isEmpty)
                .padding()
        }
        .task {
            let bookId = book.id, idx = book.chapterIndex
            currentTitle = ((try? context.fetch(FetchDescriptor<Chapter>(
                predicate: #Predicate {
                    $0.bookId == bookId && $0.index == idx
                }))) ?? []).first?.title ?? ""
            guard let source = sources.first(where: {
                $0.bookSourceUrl == candidate.sourceId
            }) else { errorMessage = "找不到这个来源的原始数据"; return }
            do {
                toc = try await LegadoEngine()
                    .tableOfContents(source: source, bookURL: candidate.bookURL)
                if toc.isEmpty { errorMessage = "这个来源没解析出目录" }
            } catch {
                errorMessage = "目录加载失败：\(error.localizedDescription)"
            }
        }
    }
}
