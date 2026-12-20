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

    var body: some View {
        NavigationStack {
            List {
                if searching {
                    HStack(spacing: 12) {
                        ProgressView()
                        Text("正在已启用书源里搜索《\(book.title)》…")
                    }
                }
                if let errorMessage {
                    Label(errorMessage, systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.orange)
                }
                ForEach(candidates) { candidate in
                    Button {
                        Task { await applySwitch(candidate) }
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
        let failures = await LegadoEngine().searchStreaming(
            sources: sources, keyword: title, concurrency: 8,
            timeout: 20) { batch in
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
                let grades = Dictionary(
                    uniqueKeysWithValues: ((try? context.fetch(
                        FetchDescriptor<BookSource>())) ?? [])
                        .map { ($0.id, $0.grade) })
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
            let oldRatio = book.totalChapters > 0
                ? Double(book.chapterIndex) / Double(book.totalChapters) : 0
            book.sourceId = candidate.sourceId
            book.bookURL = candidate.bookURL
            book.totalChapters = toc.count
            book.chapterIndex = min(
                max(0, Int(oldRatio * Double(toc.count))), toc.count - 1)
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
