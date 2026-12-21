import SwiftUI
import SwiftData

struct DiscoverView: View {
    @Query(sort: \BookSource.sortOrder) private var sources: [BookSource]
    @AppStorage("themeId") private var themeId = "xuanzhi"
    @AppStorage("includeLowCompatibilitySources") private var includeLowCompatibility = false
    @AppStorage("includeSlowUntestedSources") private var includeSlowUntested = false
    @Environment(\.colorScheme) private var colorScheme
    @State private var keyword = ""
    @State private var results: [SearchResult] = []
    @State private var isSearching = false
    @State private var errorMessage: String?
    @State private var searchTask: Task<Void, Never>?
    @AppStorage("searchConcurrency") private var concurrency = 8
    @AppStorage("sortBySourceCount") private var sortBySourceCount = false

    @State private var sortedResults: [SearchResult] = []
    @State private var weakResults: [SearchResult] = []
    @State private var filteredCount = 0
    @State private var suspicious: [(name: String, count: Int, raw: String)] = []
    @State private var diagnosisSource: BookSource?
    @Environment(\.modelContext) private var context
    @State private var directBook: Book?
    @State private var showDirectReader = false
    @State private var openingResultId: String?
    @State private var searchTab = "exact"   // exact 精确 / all 全部
    @State private var searchDone = 0
    @State private var searchTotal = 0
    private var allResults: [SearchResult] { sortedResults + weakResults }
    private var exactResults: [SearchResult] {
        let kw = keyword.trimmingCharacters(in: .whitespaces).lowercased()
        return allResults.filter {
            $0.title.trimmingCharacters(in: .whitespaces).lowercased() == kw
            || $0.author.trimmingCharacters(in: .whitespaces).lowercased() == kw
        }
    }
    private var tabResults: [SearchResult] { searchTab == "exact" ? exactResults : allResults }
    private var displayedResults: [SearchResult] { sortedResults }
    private func refreshSorted() {
        let kw = keyword
        let snapshot = results
        let byCount = sortBySourceCount
        Task.detached(priority: .userInitiated) {
            let sorted = byCount
                ? snapshot.sorted { $0.sources.count > $1.sources.count }
                : snapshot.sorted {
                    let l = LegadoEngine.relevance($0, keyword: kw)
                    let r = LegadoEngine.relevance($1, keyword: kw)
                    if l != r { return l > r }
                    if $0.sources.count != $1.sources.count {
                        return $0.sources.count > $1.sources.count
                    }
                    return $0.title.count < $1.title.count
                }
            let weak = sorted.filter {
                LegadoEngine.relevance($0, keyword: kw) < 600
            }
            let strong = sorted.filter {
                LegadoEngine.relevance($0, keyword: kw) >= 600
            }
            await MainActor.run {
                sortedResults = byCount ? sorted : strong
                weakResults = byCount ? [] : weak
            }
        }
    }
    private var rawSourceMap: [String: String] {
        Dictionary(enabledSources.map { ($0.id, $0.rawJSON) },
                   uniquingKeysWith: { first, _ in first })
    }

    private var theme: ReadingTheme { ReadingTheme.resolved(themeId, dark: colorScheme == .dark) }
    private var enabledSources: [BookSource] {
        // v2.4 书源已导入但发现页为空：未测速(untested/空/旧数据未知 grade)
        // 必须默认可用，只排除已测出的 slow/dead（开关可包含）。
        sources.filter { source in
            guard source.enabled else { return false }
            if includeSlowUntested { return true }
            return !["slow", "dead"].contains(source.grade)
        }
    }

    var body: some View {
        NavigationStack {
            ZStack(alignment: .bottom) {
                theme.background.ignoresSafeArea()
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 20) {
                        searchBar
                        if isSearching {
                            VStack(alignment: .leading, spacing: 6) {
                                HStack(spacing: 10) {
                                    ProgressView()
                                    Text(searchTotal > 0
                                         ? "正在搜索 \(searchDone)/\(searchTotal) 个书源…"
                                         : "正在并发搜索 \(enabledSources.count) 个书源（并发 \(concurrency)）…")
                                        .font(.subheadline).foregroundStyle(.secondary)
                                    Spacer()
                                    Button("取消") { searchTask?.cancel() }
                                        .font(.subheadline)
                                }
                                if searchTotal > 0 {
                                    ProgressView(value: Double(searchDone),
                                                 total: Double(max(searchTotal, 1)))
                                }
                            }
                        }
                        if filteredCount > 0 {
                            Button {
                                if let first = suspicious.first {
                                    diagnosisSource = BookSource(
                                        id: first.name, name: first.name,
                                        rawJSON: first.raw)
                                }
                            } label: {
                                Text(suspicious.isEmpty
                                     ? "已过滤 \(filteredCount) 条无关结果"
                                     : "已过滤 \(filteredCount) 条无关结果（\(suspicious.count) 个书源的搜索地址可能有问题，点此诊断）")
                                    .font(.caption).foregroundStyle(.secondary)
                                    .multilineTextAlignment(.leading)
                            }
                            .buttonStyle(PressableButtonStyle())
                        }
                        if !results.isEmpty {
                            Picker("结果", selection: $searchTab) {
                                Text("精确（\(exactResults.count)）").tag("exact")
                                Text("全部（\(allResults.count)）").tag("all")
                            }
                            .pickerStyle(.segmented)
                            if tabResults.isEmpty {
                                Text(searchTab == "exact" ? "暂无精确匹配，看全部结果" : "暂无结果")
                                    .font(.subheadline).foregroundStyle(.secondary)
                            }
                            ForEach(tabResults) { result in
                                Button { Task { await openDirect(result) } } label: {
                                    resultRow(result)
                                        .overlay(alignment: .trailing) {
                                            if openingResultId == result.id { ProgressView().padding(.trailing, 16) }
                                        }
                                }
                                .buttonStyle(PressableButtonStyle())
                                .contextMenu {
                                    NavigationLink("书籍详情") {
                                        SearchDetailView(result: result, rawSources: rawSourceMap)
                                    }
                                }
                            }
                        } else if !isSearching {
                            Text("按书源浏览").font(.headline)
                            ForEach(Array(enabledSources.prefix(100))) { source in
                                HStack(spacing: 12) {
                                    Image(systemName: "globe")
                                        .foregroundStyle(Color(hex: 0x2E5C6B))
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(source.name).font(.body.weight(.medium))
                                        Text(source.group.isEmpty ? "未分组" : source.group)
                                            .font(.caption).foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                    if source.compatibility == "partial" {
                                        Text("部分兼容")
                                            .font(.caption2.weight(.medium))
                                            .padding(.horizontal, 8).padding(.vertical, 3)
                                            .background(.orange.opacity(0.15), in: Capsule())
                                            .foregroundStyle(.orange)
                                    }
                                    Image(systemName: "chevron.right")
                                        .font(.caption).foregroundStyle(.tertiary)
                                }
                                .padding(16)
                                .glassSurface(cornerRadius: 20)
                            }
                            if enabledSources.count > 100 {
                                Text("共 \(enabledSources.count) 个书源，这里只显示前 100 个，搜索时全部参与")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                            if enabledSources.isEmpty {
                                GlassEmptyState(icon: "safari", title: "还没有可用书源",
                                                message: sources.isEmpty
                                                    ? "去「我的 → 书源管理」导入一个书源，\n这里就能搜书了。"
                                                    : "已导入 \(sources.count) 个书源，但都被禁用或测速为慢/失效。\n去书源管理启用，或打开右上角「包含慢速/未测书源」。")
                                    .frame(maxWidth: .infinity)
                            }
                        }
                    }
                    .padding(20)
                    .transaction { $0.animation = nil }
                }
                if let errorMessage {
                    GlassToast(message: errorMessage) {
                        Task { await search() }
                    }
                    .padding(.bottom, 16)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                }
            }
            .sheet(item: $diagnosisSource) { source in
                NavigationStack {
                    SourceDebugView(source: source, prefillKeyword: keyword)
                }
            }
            .background(NavigationPopFix())
            .navigationTitle("发现")
            .navigationDestination(isPresented: $showDirectReader) {
                if let directBook { ReaderView(book: directBook) }
            }
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    NavigationLink {
                        SourceBrowserView()
                    } label: {
                        Image(systemName: "globe")
                    }
                    .accessibilityLabel("书源浏览器")
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Menu {
                        Picker("搜索并发", selection: $concurrency) {
                            Text("并发 4").tag(4)
                            Text("并发 8").tag(8)
                            Text("并发 16").tag(16)
                            Text("并发 32").tag(32)
                        }
                        Toggle("按来源数量排序", isOn: $sortBySourceCount)
                        Toggle("包含兼容性较低的书源", isOn: $includeLowCompatibility)
                        Toggle("包含慢速/未测书源", isOn: $includeSlowUntested)
                        .onChange(of: sortBySourceCount) { _, _ in refreshSorted() }
                    } label: {
                        Image(systemName: "slider.horizontal.3")
                    }
                }
            }
            .animation(Motion.standard, value: errorMessage)
        }
    }

    private var searchBar: some View {
        HStack(spacing: 10) {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
            TextField("搜书名、作者", text: $keyword)
                .submitLabel(.search)
                .onSubmit { Task { await search() } }
            if !keyword.isEmpty {
                Button {
                    keyword = ""
                    results = []
                    sortedResults = []
                    weakResults = []
                    filteredCount = 0
                    suspicious = []
                } label: {
                    Image(systemName: "xmark.circle.fill").foregroundStyle(.tertiary)
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .glassSurface(cornerRadius: 24, interactive: true)
    }

    /// v2.8 搜索直达阅读：逐源试目录，建临时书（inShelf=false）直接进阅读页，
    /// 不经详情、不自动加书架；已在书架的书直接打开。长按可进详情。
    private func openDirect(_ result: SearchResult) async {
        guard openingResultId == nil else { return }
        openingResultId = result.id
        defer { openingResultId = nil }
        let refs = result.sources.isEmpty
            ? [SourceRef(sourceId: result.sourceId, sourceName: result.sourceName, bookURL: result.bookURL)]
            : result.sources
        // 已有书（书架或临时）直接读
        for ref in refs {
            let sid = ref.sourceId, url = ref.bookURL
            let d = FetchDescriptor<Book>(predicate: #Predicate { $0.sourceId == sid && $0.bookURL == url })
            if let existing = try? context.fetch(d).first {
                directBook = existing; showDirectReader = true; return
            }
        }
        for ref in refs {
            guard let raw = rawSourceMap[ref.sourceId],
                  let source = try? JSONDecoder().decode(LegadoSource.self, from: Data(raw.utf8))
            else { continue }
            let engine = LegadoEngine()
            var candidates: [String] = []
            var detailRaw: String?
            if let fetched = try? await engine.fetch(template: ref.bookURL, source: source) {
                detailRaw = fetched.raw
                let info = engine.parseBookInfo(raw: fetched.raw, source: source,
                                                fallback: result, collector: IssueCollector())
                if !info.tocURL.isEmpty { candidates.append(info.tocURL) }
            }
            if !candidates.contains(ref.bookURL) { candidates.append(ref.bookURL) }
            var toc: [ChapterInfo] = []
            for url in candidates {
                if let fetched = try? await engine.fetch(template: url, source: source) {
                    toc = engine.parseTOC(raw: fetched.raw, source: source, collector: IssueCollector())
                    if !toc.isEmpty { break }
                }
            }
            if toc.isEmpty, let detailRaw {
                toc = engine.parseTOC(raw: detailRaw, source: source, collector: IssueCollector())
            }
            guard !toc.isEmpty else { continue }
            let book = Book(id: ref.sourceId + "|" + ref.bookURL,
                            title: result.title, author: result.author,
                            coverURL: result.coverURL, intro: result.intro,
                            sourceId: ref.sourceId, bookURL: ref.bookURL, chapterIndex: 0)
            book.inShelf = false
            book.totalChapters = toc.count
            context.insert(book)
            for (i, info) in toc.enumerated() {
                context.insert(Chapter(bookId: book.id, index: i, title: info.title,
                                       url: info.url, volumeTitle: info.volumeTitle))
            }
            try? context.save()
            directBook = book; showDirectReader = true; return
        }
        errorMessage = "所有来源都没解析出目录，长按进详情换源试试"
    }

    private func resultRow(_ result: SearchResult) -> some View {
        HStack(alignment: .top, spacing: 14) {
            Group {
                if let url = URL(string: result.coverURL), !result.coverURL.isEmpty {
                    AsyncImage(url: url) { image in
                        image.resizable().scaledToFill()
                    } placeholder: {
                        RoundedRectangle(cornerRadius: 8).fill(Color(hex: 0x2E5C6B).opacity(0.6))
                    }
                } else {
                    RoundedRectangle(cornerRadius: 8)
                        .fill(LinearGradient(colors: [Color(hex: 0x2E5C6B), Color(hex: 0x2E5C6B).opacity(0.6)],
                                             startPoint: .topLeading, endPoint: .bottomTrailing))
                        .overlay {
                            Text(String(result.title.prefix(2)))
                                .font(.system(size: 15, weight: .semibold, design: .serif))
                                .foregroundStyle(.white)
                        }
                }
            }
            .frame(width: 52, height: 73)
            .clipShape(RoundedRectangle(cornerRadius: 8))
            VStack(alignment: .leading, spacing: 4) {
                Text(result.title).font(.body.weight(.medium))
                Text(result.author).font(.caption).foregroundStyle(.secondary)
                if !result.lastChapter.isEmpty {
                    Text("最新：\(result.lastChapter)").font(.caption)
                        .foregroundStyle(.secondary).lineLimit(1)
                }
                Text(result.intro).font(.caption)
                    .foregroundStyle(.secondary).lineLimit(2)
                HStack(spacing: 6) {
                    Text(result.sourceName)
                        .font(.caption2)
                        .padding(.horizontal, 7).padding(.vertical, 2)
                        .background(.secondary.opacity(0.12), in: Capsule())

                }
            }
            Spacer()
        }
        .padding(14)
        .glassSurface(cornerRadius: 20)
    }

    /// 多源并发搜索：TaskGroup 滑动窗口（并发可配，默认 8），
    /// 单源 15 秒超时自动取消，结果流式合并到 UI。
    private func search() async {
        let key = keyword.trimmingCharacters(in: .whitespaces)
        guard !key.isEmpty else { return }
        searchTask?.cancel()
        isSearching = true
        errorMessage = nil
        results = []
        sortedResults = []
        weakResults = []
        filteredCount = 0
        suspicious = []
        searchDone = 0; searchTotal = 0; searchTab = "exact"

        let rawSources = enabledSources.map(\.rawJSON)
        guard !rawSources.isEmpty else {
            errorMessage = "还没有可用书源，先去导入一个"
            refreshSorted()
            isSearching = false
            return
        }
        let limit = concurrency
        let task = Task { @MainActor in
            // 书源 JSON 解码放后台，2000 个源不卡主线程
            let includeLow = includeLowCompatibility
            let legadoSources: [LegadoSource] = await Task.detached(priority: .userInitiated) {
                let decoded = rawSources.compactMap {
                    try? JSONDecoder().decode(LegadoSource.self, from: Data($0.utf8))
                }
                let standard = decoded.filter {
                    includeLow || $0.compatibilityLevel == .standard
                }
                // 兼容过滤把可用源全滤掉时回退全部已解码源，不报无书源
                return standard.isEmpty ? decoded : standard
            }.value
            let engine = LegadoEngine()
            // O(1) 合并索引 + 150ms 节流刷新，2000 源不全量重排
            var mergeIndex: [String: Int] = [:]
            var pending: [SearchResult] = []
            var lastFlush = Date.distantPast
            let failures = await engine.searchStreaming(
                sources: legadoSources, keyword: key,
                concurrency: limit, timeout: 20,
                onProgress: { done, total in
                    await MainActor.run { searchDone = done; searchTotal = total }
                }
            ) { batch in
                await MainActor.run {
                    let relevant = batch.filter {
                        LegadoEngine.isRelevant($0, keyword: key)
                    }
                    let dropped = batch.count - relevant.count
                    if dropped > 0 {
                        filteredCount += dropped
                        if batch.count >= 5 && relevant.isEmpty,
                           let first = batch.first {
                            suspicious.append((
                                name: first.sourceName, count: batch.count,
                                raw: rawSourceMap[first.sourceId] ?? "{}"))
                        }
                    }
                    pending.append(contentsOf: relevant)
                    guard Date().timeIntervalSince(lastFlush) >= 0.15
                    else { return }
                    lastFlush = Date()
                    // v2.8 不合并同书多源：每个来源单独一条（仅同源同址去重）
                    for item in pending where !results.contains(where: { $0.id == item.id }) {
                        results.append(item)
                    }
                    pending = []
                    refreshSorted()
                }
            }
            for item in pending where !results.contains(where: { $0.id == item.id }) {
                results.append(item)
            }
            isSearching = false
            if results.isEmpty && !Task.isCancelled {
                errorMessage = failures == legadoSources.count
                    ? "所有书源都没搜到，检查书源或换个关键词"
                    : "没搜到相关书籍"
            }
        }
        searchTask = task
        await task.value
    }
}
