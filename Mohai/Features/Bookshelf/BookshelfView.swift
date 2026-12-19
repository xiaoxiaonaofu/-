import SwiftUI
import SwiftData

struct BookshelfView: View {
    @Environment(\.modelContext) private var context
    @Query(sort: \Book.lastReadAt, order: .reverse)
    private var queriedBooks: [Book]
    /// 置顶优先，其次最近阅读。
    private var books: [Book] {
        queriedBooks.sorted {
            if $0.pinned != $1.pinned { return $0.pinned }
            return $0.lastReadAt > $1.lastReadAt
        }
    }
    @AppStorage("themeId") private var themeId = "xuanzhi"
    @State private var isGrid = true
    @State private var searchText = ""
    @State private var showImporter = false
    @State private var switchBook: Book?
    @State private var switchCandidates: [SearchResult] = []
    @State private var switchSearching = false
    @State private var switchError: String?
    @State private var cacheTask: Task<Void, Never>?
    @State private var cacheProgress: String?
    @State private var toast: String?
    @Namespace private var zoomNamespace

    private var theme: ReadingTheme { ReadingTheme.named(themeId) }
    private var filtered: [Book] {
        searchText.isEmpty ? books
            : books.filter { $0.title.contains(searchText) || $0.author.contains(searchText) }
    }

    var body: some View {
        NavigationStack {
            ZStack {
                theme.background.ignoresSafeArea()
                if books.isEmpty {
                    GlassEmptyState(
                        icon: "books.vertical",
                        title: "还没有书",
                        message: "还没有书，先导一个书源",
                        actionTitle: "导入书源",
                        action: { showImporter = true }
                    )
                } else if isGrid {
                    grid
                } else {
                    list
                }
            }
            .navigationTitle("书架")
            .searchable(text: $searchText, prompt: "搜书名或作者")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        withAnimation(Motion.standard) { isGrid.toggle() }
                    } label: {
                        Image(systemName: isGrid ? "list.bullet" : "square.grid.2x2")
                    }
                    .accessibilityLabel(isGrid ? "切换为列表" : "切换为网格")
                }
            }
            .sheet(isPresented: $showImporter) { SourceImportView() }
            .sheet(item: $switchBook) { book in switchSourceSheet(book) }
            .overlay(alignment: .bottom) {
                VStack(spacing: 10) {
                    if let cacheProgress {
                        HStack(spacing: 12) {
                            ProgressView()
                            Text(cacheProgress).font(.subheadline)
                            Button("取消") { cacheTask?.cancel() }
                                .font(.subheadline.weight(.semibold))
                        }
                        .padding(.horizontal, 16).padding(.vertical, 12)
                        .glassSurface(cornerRadius: 20)
                    }
                    if let toast {
                        GlassToast(message: toast)
                    }
                }
                .padding(.bottom, 24)
            }
        }
    }

    private var grid: some View {
        ScrollView {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 104), spacing: 20)],
                      spacing: 24) {
                ForEach(filtered) { book in
                    NavigationLink {
                        BookDetailView(book: book)
                            .navigationTransition(.zoom(sourceID: book.id, in: zoomNamespace))
                    } label: {
                        VStack(alignment: .leading, spacing: 8) {
                            BookCover(book: book, width: 104)
                                .matchedTransitionSource(id: book.id, in: zoomNamespace)
                            Text(book.title)
                                .font(.subheadline.weight(.medium))
                                .foregroundStyle(theme.foreground)
                                .lineLimit(1)
                            Text("读到第 \(book.chapterIndex + 1) 章")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            ProgressView(value: book.progress)
                                .tint(Color(hex: book.accentHex))
                        }
                    }
                    .buttonStyle(.plain)
                    .contextMenu { bookMenu(book) }
                }
            }
            .padding(20)
        }
    }

    private var list: some View {
        List {
            ForEach(filtered) { book in
                NavigationLink {
                    BookDetailView(book: book)
                        .navigationTransition(.zoom(sourceID: book.id, in: zoomNamespace))
                } label: {
                    HStack(spacing: 14) {
                        BookCover(book: book, width: 48)
                            .matchedTransitionSource(id: book.id, in: zoomNamespace)
                        VStack(alignment: .leading, spacing: 4) {
                            HStack(spacing: 6) {
                                Text(book.title).font(.body.weight(.medium))
                                if book.pinned {
                                    Image(systemName: "pin.fill")
                                        .font(.caption2).foregroundStyle(.orange)
                                }
                            }
                            Text("\(book.author) · \(book.group)")
                                .font(.caption).foregroundStyle(.secondary)
                            ProgressView(value: book.progress)
                                .tint(Color(hex: book.accentHex))
                        }
                    }
                    .padding(.vertical, 4)
                }
                .contextMenu { bookMenu(book) }
            }
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
    }

    @ViewBuilder
    private func bookMenu(_ book: Book) -> some View {
        Button(book.pinned ? "取消置顶" : "置顶", systemImage: "pin") {
            book.pinned.toggle()
        }
        Button("换源", systemImage: "arrow.triangle.2.circlepath") {
            switchCandidates = []
            switchError = nil
            switchBook = book
            Task { await searchSwitchCandidates(book) }
        }
        Button("缓存全本", systemImage: "arrow.down.circle") {
            cacheWholeBook(book)
        }
        Button("移除", systemImage: "trash", role: .destructive) {
            context.delete(book)
        }
    }

    // MARK: 换源

    private func switchSourceSheet(_ book: Book) -> some View {
        NavigationStack {
            List {
                if switchSearching {
                    HStack(spacing: 12) {
                        ProgressView()
                        Text("正在已启用书源里搜索《\(book.title)》…")
                    }
                }
                if let switchError {
                    Label(switchError, systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.orange)
                }
                ForEach(switchCandidates) { candidate in
                    Button {
                        Task { await applySwitch(book, candidate) }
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
                if !switchSearching, switchCandidates.isEmpty, switchError == nil {
                    Text("没搜到同名书，换个时间再试或先启用更多书源")
                        .foregroundStyle(.secondary)
                }
            }
            .navigationTitle("换源")
            .navigationBarTitleDisplayMode(.inline)
        }
        .presentationDetents([.medium, .large])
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

    private func searchSwitchCandidates(_ book: Book) async {
        switchSearching = true
        switchError = nil
        defer { switchSearching = false }
        let sources = enabledLegadoSources()
        guard !sources.isEmpty else {
            switchError = "没有已启用的书源，先去书源管理启用几个"
            return
        }
        let title = book.title
        let author = book.author
        switchCandidates = []
        let failures = await LegadoEngine().searchStreaming(
            sources: sources, keyword: title, concurrency: 8,
            timeout: 15) { batch in
            await MainActor.run {
                for item in batch where item.title == title
                    && (author.isEmpty || item.author.isEmpty
                        || item.author.contains(author)
                        || author.contains(item.author))
                    && !switchCandidates.contains(where: {
                        $0.sourceId == item.sourceId && $0.bookURL == item.bookURL
                    }) {
                    switchCandidates.append(item)
                }
            }
        }
        if switchCandidates.isEmpty {
            switchError = failures > 0
                ? "没搜到同名书（\(failures) 个源搜索失败），稍后再试"
                : "没搜到同名书"
        }
    }

    private func applySwitch(_ book: Book, _ candidate: SearchResult) async {
        let sources = enabledLegadoSources()
        guard let source = sources.first(where: {
            $0.bookSourceUrl == candidate.sourceId
        }) else {
            switchError = "找不到这个来源的原始数据"
            return
        }
        do {
            let toc = try await LegadoEngine()
                .tableOfContents(source: source, bookURL: candidate.bookURL)
            guard !toc.isEmpty else {
                switchError = "这个来源没解析出目录，换一个试试"
                return
            }
            let oldRatio = book.totalChapters > 0
                ? Double(book.chapterIndex) / Double(book.totalChapters) : 0
            book.sourceId = candidate.sourceId
            book.bookURL = candidate.bookURL
            book.totalChapters = toc.count
            book.chapterIndex = min(max(0, Int(oldRatio * Double(toc.count))),
                                    toc.count - 1)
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
            switchBook = nil
            showToast("已换源，共 \(toc.count) 章")
        } catch {
            switchError = "换源失败：\(error.localizedDescription)"
        }
    }

    // MARK: 缓存全本

    private func cacheWholeBook(_ book: Book) {
        guard cacheTask == nil else {
            showToast("已有缓存任务在进行")
            return
        }
        let bookId = book.id
        let descriptor = FetchDescriptor<Chapter>(
            predicate: #Predicate { $0.bookId == bookId },
            sortBy: [SortDescriptor(\Chapter.index)])
        let chapters = (try? context.fetch(descriptor)) ?? []
        guard !chapters.isEmpty else {
            showToast("这本书还没有目录，先重新加入书架")
            return
        }
        guard let source = enabledLegadoSources().first(where: {
            $0.bookSourceUrl == book.sourceId
        }) ?? allLegadoSource(id: book.sourceId) else {
            showToast("找不到这本书的书源，可能已被删除")
            return
        }
        let total = chapters.count
        var done = chapters.filter(\.isCached).count
        cacheProgress = "已缓存 \(done)/\(total) 章"
        cacheTask = Task { @MainActor in
            defer {
                cacheTask = nil
                cacheProgress = nil
            }
            for chapter in chapters where !chapter.isCached {
                if Task.isCancelled {
                    try? context.save()
                    showToast("缓存已取消，已缓存 \(done)/\(total) 章")
                    return
                }
                let info = ChapterInfo(index: chapter.index, title: chapter.title,
                                       url: chapter.url,
                                       volumeTitle: chapter.volumeTitle)
                if let text = try? await LegadoEngine()
                    .chapterContent(source: source, chapter: info),
                   !text.isEmpty {
                    chapter.content = text
                    chapter.isCached = true
                    done += 1
                    cacheProgress = "已缓存 \(done)/\(total) 章"
                    if done % 10 == 0 { try? context.save() }
                }
            }
            try? context.save()
            showToast(done >= total
                      ? "全本已缓存"
                      : "缓存完成 \(done)/\(total) 章，失败的章节打开时再拉")
        }
    }

    private func allLegadoSource(id: String) -> LegadoSource? {
        let descriptor = FetchDescriptor<BookSource>(
            predicate: #Predicate { $0.id == id })
        guard let stored = try? context.fetch(descriptor).first else { return nil }
        return try? JSONDecoder().decode(LegadoSource.self,
                                         from: Data(stored.rawJSON.utf8))
    }

    private func showToast(_ message: String) {
        withAnimation(Motion.standard) { toast = message }
        Task {
            try? await Task.sleep(for: .seconds(2.5))
            withAnimation(Motion.standard) { toast = nil }
        }
    }
}

/// 书籍详情：封面模糊大图在下，玻璃信息卡浮在上（玻璃层 ≤ 2）。
struct BookDetailView: View {
    let book: Book
    @AppStorage("themeId") private var themeId = "xuanzhi"
    @Namespace private var zoomNamespace
    @State private var showReader = false
    private var theme: ReadingTheme { ReadingTheme.named(themeId) }

    var body: some View {
        ScrollView {
            VStack(spacing: 20) {
                ZStack {
                    // 内容层：封面主色模糊背景
                    LinearGradient(colors: [Color(hex: book.accentHex).opacity(0.55),
                                            theme.background],
                                   startPoint: .top, endPoint: .bottom)
                        .frame(height: 320)
                        .blur(radius: 30)
                    BookCover(book: book, width: 140)
                        .matchedTransitionSource(id: book.id, in: zoomNamespace)
                        .padding(.top, 30)
                }
                VStack(spacing: 10) {
                    Text(book.title)
                        .font(.system(size: 30, weight: .bold, design: .default))
                        .tracking(-0.5)
                    Text(book.author)
                        .font(.subheadline).foregroundStyle(.secondary)
                    Text(book.intro)
                        .font(.body).foregroundStyle(theme.foreground.opacity(0.85))
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 8)
                    Text("已读 \(Int(book.progress * 100))% · 共 \(book.totalChapters) 章")
                        .font(.caption).foregroundStyle(.secondary)
                }
                .padding(22)
                .glassSurface(cornerRadius: 28)
                .padding(.horizontal, 20)

                Button {
                    showReader = true
                } label: {
                    Label("继续阅读", systemImage: "book.pages")
                        .font(.headline)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 14)
                }
                .buttonStyle(.borderedProminent)
                .tint(Color(hex: book.accentHex))
                .padding(.horizontal, 20)
                .fullScreenCover(isPresented: $showReader) {
                    ReaderView(book: book)
                }
            }
            .padding(.bottom, 32)
        }
        .background(theme.background)
        .navigationBarTitleDisplayMode(.inline)
    }
}
