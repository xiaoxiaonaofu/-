import SwiftUI

/// 搜索结果详情：同书全部来源列表，点来源加载目录，点章节读正文。
struct SearchDetailView: View {
    let result: SearchResult
    /// sourceId -> 书源原始 JSON（发现页传入，用于按来源取目录/正文）
    let rawSources: [String: String]

    @State private var chapters: [ChapterInfo] = []
    @State private var loadingSource: String?
    @State private var errorMessage: String?
    @State private var readingChapter: ChapterInfo?
    @State private var chapterText = ""
    @State private var activeSource: LegadoSource?

    var body: some View {
        List {
            Section {
                VStack(alignment: .leading, spacing: 6) {
                    Text(result.title).font(.title3.weight(.semibold))
                    Text(result.author).font(.subheadline).foregroundStyle(.secondary)
                    if !result.intro.isEmpty {
                        Text(result.intro).font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    Text("\(result.sources.count) 个来源")
                        .font(.caption).foregroundStyle(.secondary)
                }
                .padding(.vertical, 4)
            }
            Section("来源（点一个加载目录）") {
                ForEach(result.sources) { ref in
                    Button {
                        Task { await loadTOC(ref) }
                    } label: {
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(ref.sourceName).foregroundStyle(.primary)
                                Text(ref.bookURL).font(.caption2)
                                    .foregroundStyle(.secondary).lineLimit(1)
                            }
                            Spacer()
                            if loadingSource == ref.id {
                                ProgressView()
                            } else {
                                Image(systemName: "chevron.right")
                                    .font(.caption).foregroundStyle(.tertiary)
                            }
                        }
                    }
                }
            }
            if let errorMessage {
                Section {
                    Label(errorMessage, systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.orange)
                }
            }
            if !chapters.isEmpty {
                Section("目录（\(chapters.count) 章）") {
                    ForEach(chapters) { chapter in
                        Button(chapter.title) {
                            Task { await loadContent(chapter) }
                        }
                        .foregroundStyle(.primary)
                    }
                }
            }
        }
        .navigationTitle("书籍详情")
        .navigationBarTitleDisplayMode(.inline)
        .sheet(item: $readingChapter) { chapter in
            NavigationStack {
                ScrollView {
                    Text(chapterText.isEmpty ? "加载中…" : chapterText)
                        .font(.system(.body, design: .serif))
                        .lineSpacing(8)
                        .padding(20)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .navigationTitle(chapter.title)
                .navigationBarTitleDisplayMode(.inline)
            }
        }
    }

    private func legadoSource(for ref: SourceRef) -> LegadoSource? {
        guard let raw = rawSources[ref.sourceId] else { return nil }
        return try? JSONDecoder().decode(LegadoSource.self, from: Data(raw.utf8))
    }

    private func loadTOC(_ ref: SourceRef) async {
        guard let source = legadoSource(for: ref) else {
            errorMessage = "找不到这个书源的原始数据"
            return
        }
        loadingSource = ref.id
        errorMessage = nil
        defer { loadingSource = nil }
        let engine = LegadoEngine()
        // 三级回退：详情页的 tocUrl → bookURL 本身 → 详情页响应直接当目录解析。
        // 很多源 bookURL 就是目录页，或 tocUrl 解析不准，只试一个地址会全军覆没。
        var candidates: [String] = []
        var detailRaw: String?
        if let fetched = try? await engine.fetch(template: ref.bookURL, source: source) {
            detailRaw = fetched.raw
            let info = engine.parseBookInfo(
                raw: fetched.raw, source: source,
                fallback: result, collector: IssueCollector())
            if !info.tocURL.isEmpty { candidates.append(info.tocURL) }
        }
        if !candidates.contains(ref.bookURL) { candidates.append(ref.bookURL) }

        var lastError: String?
        for url in candidates {
            do {
                let collector = IssueCollector()
                let fetched = try await engine.fetch(template: url, source: source)
                let parsed = engine.parseTOC(raw: fetched.raw, source: source,
                                             collector: collector)
                if !parsed.isEmpty {
                    chapters = parsed
                    activeSource = source
                    return
                }
                lastError = collector.issues.first.map {
                    "没解析出目录（\($0.field)：\($0.reason)）"
                } ?? "没解析出目录"
            } catch {
                lastError = "目录加载失败：\(error.localizedDescription)"
            }
        }
        if let detailRaw {
            let parsed = engine.parseTOC(raw: detailRaw, source: source,
                                         collector: IssueCollector())
            if !parsed.isEmpty {
                chapters = parsed
                activeSource = source
                return
            }
        }
        chapters = []
        errorMessage = (lastError ?? "没解析出目录") + "，换一个来源试试"
    }

    private func loadContent(_ chapter: ChapterInfo) async {
        guard let source = activeSource else { return }
        chapterText = ""
        readingChapter = chapter
        do {
            chapterText = try await LegadoEngine()
                .chapterContent(source: source, chapter: chapter)
            if chapterText.isEmpty { chapterText = "正文解析为空，这个来源可能需要 JS 或登录。" }
        } catch {
            chapterText = "正文加载失败：\(error.localizedDescription)"
        }
    }
}
