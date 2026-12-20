import SwiftUI
import SwiftData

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
    @State private var selectedRef: SourceRef?
    @State private var addingToShelf = false
    @State private var showReader = false
    @Namespace private var zoomNamespace
    @State private var toast: String?
    @State private var showDiagnosis = false
    @Environment(\.modelContext) private var context
    @Query private var shelfBooks: [Book]

    init(result: SearchResult, rawSources: [String: String]) {
        self.result = result
        self.rawSources = rawSources
        let sourceIds = result.sources.map(\.sourceId)
        let bookURLs = result.sources.map(\.bookURL)
        _shelfBooks = Query(filter: #Predicate<Book> {
            sourceIds.contains($0.sourceId) && bookURLs.contains($0.bookURL)
        })
    }

    /// 可用源（测源通过）排前面。
    private var sortedRefs: [SourceRef] {
        let usable = UserDefaults.standard
            .dictionary(forKey: "sourceUsable") as? [String: Bool] ?? [:]
        return result.sources.sorted {
            (usable[$0.sourceId] ?? false) && !(usable[$1.sourceId] ?? false)
        }
    }
    /// 当前选中的来源（默认第一个）。
    private var currentRef: SourceRef? { selectedRef ?? result.sources.first }
    /// 已在书架的同书（任一来源的 id 命中）。
    private var shelfBook: Book? {
        // book.id 是纯主键（换源后不变），业务唯一性看 sourceId+bookURL
        shelfBooks.first { book in
            result.sources.contains {
                $0.sourceId == book.sourceId && $0.bookURL == book.bookURL
            }
        }
    }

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
                    if let shelfBook {
                        Button {
                            showReader = true
                        } label: {
                            Label("已加入，去阅读", systemImage: "book.pages")
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 10)
                        }
                        .buttonStyle(.borderedProminent)
                        .matchedTransitionSource(id: "reader",
                                                 in: zoomNamespace)
                        .padding(.top, 6)
                    } else {
                        Button {
                            Task { await addToShelf() }
                        } label: {
                            if addingToShelf {
                                ProgressView()
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 10)
                            } else {
                                Label("加入书架", systemImage: "plus.circle")
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 10)
                            }
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(addingToShelf)
                        .padding(.top, 6)
                    }
                }
                .padding(.vertical, 4)
            }
            Section("来源（点一个加载目录）") {
                ForEach(sortedRefs) { ref in
                    Button {
                        selectedRef = ref
                        Task { await loadTOC(ref) }
                    } label: {
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(ref.sourceName).foregroundStyle(.primary)
                                Text(ref.bookURL).font(.caption2)
                                    .foregroundStyle(.secondary).lineLimit(1)
                            }
                            Spacer()
                            if currentRef?.id == ref.id {
                                Image(systemName: "checkmark.circle.fill")
                                    .foregroundStyle(.green)
                            }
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
                    Button("诊断这个来源") { showDiagnosis = true }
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
        .overlay(alignment: .bottom) {
            if let toast {
                GlassToast(message: toast).padding(.bottom, 24)
            }
        }
        .navigationTitle("书籍详情")
        .navigationBarTitleDisplayMode(.inline)
        .navigationDestination(isPresented: $showReader) {
            if let shelfBook {
                ReaderView(book: shelfBook)
                    .navigationTransition(.zoom(sourceID: "reader",
                                                in: zoomNamespace))
            }
        }
        .sheet(isPresented: $showDiagnosis) {
            if let ref = currentRef, let raw = rawSources[ref.sourceId] {
                NavigationStack {
                    SourceDebugView(
                        source: BookSource(id: ref.sourceId,
                                           name: ref.sourceName,
                                           rawJSON: raw),
                        prefillKeyword: result.title,
                        prefillBookURL: ref.bookURL)
                }
            }
        }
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
        loadingSource = ref.id
        errorMessage = nil
        defer { loadingSource = nil }
        let fetched = await fetchTOC(ref)
        if let source = fetched.source, !fetched.chapters.isEmpty {
            chapters = fetched.chapters
            activeSource = source
        } else {
            chapters = []
            errorMessage = (fetched.error ?? "没解析出目录") + "，换一个来源试试"
        }
    }

    /// 取目录：详情 tocUrl → bookURL → 详情页当目录，三级回退；
    /// 失败带具体原因（哪个规则没命中），不静默。
    private func fetchTOC(_ ref: SourceRef) async
        -> (chapters: [ChapterInfo], source: LegadoSource?, error: String?) {
        guard let source = legadoSource(for: ref) else {
            return ([], nil, "找不到这个书源的原始数据")
        }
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
                    return (parsed, source, nil)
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
                return (parsed, source, nil)
            }
        }
        return ([], source, lastError ?? "没解析出目录")
    }

    /// 加入书架：取当前选中来源目录后落库，id 与 DataMigration 一致。
    private func addToShelf() async {
        guard let ref = currentRef else {
            errorMessage = "没有可用来源"
            return
        }
        addingToShelf = true
        errorMessage = nil
        defer { addingToShelf = false }
        let fetched = await fetchTOC(ref)
        guard !fetched.chapters.isEmpty else {
            errorMessage = (fetched.error ?? "没解析出目录") + "，加入书架失败，换一个来源试试"
            return
        }
        let toc = fetched.chapters
        let refSourceId = ref.sourceId
        let refBookURL = ref.bookURL
        let descriptor = FetchDescriptor<Book>(
            predicate: #Predicate {
                $0.sourceId == refSourceId && $0.bookURL == refBookURL
            })
        let book: Book
        if let existing = try? context.fetch(descriptor).first {
            book = existing
            book.title = result.title
            book.author = result.author
            book.coverURL = result.coverURL
            book.intro = result.intro
            book.sourceId = ref.sourceId
            book.bookURL = ref.bookURL
            // chapterIndex 保留原值
        } else {
            book = Book(id: ref.sourceId + "|" + ref.bookURL,
                        title: result.title, author: result.author,
                        coverURL: result.coverURL, intro: result.intro,
                        sourceId: ref.sourceId, bookURL: ref.bookURL,
                        chapterIndex: 0)
            context.insert(book)
        }
        book.totalChapters = toc.count
        book.lastReadAt = .now
        // 旧目录清掉，按新目录顺序重插（bookId 用书的主键）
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
        do {
            try context.save()
        } catch {
            errorMessage = "加入书架失败：\(error.localizedDescription)"
            return
        }
        chapters = toc
        activeSource = fetched.source
        showToast("已加入书架")
    }

    private func showToast(_ message: String) {
        withAnimation(Motion.standard) { toast = message }
        Task {
            try? await Task.sleep(for: .seconds(2.5))
            withAnimation(Motion.standard) { toast = nil }
        }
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
