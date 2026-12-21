import SwiftUI
import SwiftData
import UniformTypeIdentifiers

struct BookshelfView: View {
    @Environment(\.modelContext) private var context
    @Query(sort: \Book.lastReadAt, order: .reverse)
    private var queriedBooks: [Book]
    /// 置顶优先，其次最近阅读。
    private var books: [Book] {
        queriedBooks.filter(\.inShelf).sorted {
            if $0.pinned != $1.pinned { return $0.pinned }
            switch sortMode {
            case "title": return $0.title < $1.title
            case "progress": return $0.progress > $1.progress
            case "chapters": return $0.totalChapters > $1.totalChapters
            default: return $0.lastReadAt > $1.lastReadAt
            }
        }
    }
    @AppStorage("themeId") private var themeId = "xuanzhi"
    @Environment(\.colorScheme) private var colorScheme
    @State private var isGrid = true
    @State private var searchText = ""
    @State private var showImporter = false
    @State private var showLocalImporter = false
    @AppStorage("bookshelfSort") private var sortMode = "recent"
    @State private var switchBook: Book?
    @State private var coverBook: Book?   // v2.6 书架长按换封面
    @State private var cacheTask: Task<Void, Never>?
    @State private var cacheProgress: String?
    @State private var toast: String?
    @Namespace private var zoomNamespace
    @Namespace private var coverNamespace   // G1 网格↔列表飞渡
    @State private var gridAppeared = false
    @State private var popProgress: Double = 1  // v1.0-6 侧滑返回模糊预览进度
    @State private var popBlur = PopBlurController()  // v3.1 毛玻璃直驱，不走 SwiftUI state
    static var localBookTypes: [UTType] {
        var types: [UTType] = [.plainText, .text, .pdf, .rtf, .html]
        for ext in ["epub", "md", "markdown", "docx", "fb2", "mobi",
                    "azw3", "azw", "umd", "doc", "htm"] {
            if let t = UTType(filenameExtension: ext) { types.append(t) }
        }
        return types
    }

    private var theme: ReadingTheme { ReadingTheme.resolved(themeId, dark: colorScheme == .dark) }
    private var filtered: [Book] {
        searchText.isEmpty ? books
            : books.filter { $0.title.contains(searchText) || $0.author.contains(searchText) }
    }

    private struct FullTextHit: Identifiable {
        let id: String; let title: String; let snippet: String
        let bookId: String; let chapterIndex: Int
    }
    @State private var fullTextHits: [FullTextHit] = []
    // B21 防抖 300ms + 后台 fetch，body 不再主线程 fetch
    private func refreshFullTextHits() async {
        let keyword = searchText
        guard keyword.count >= 2 else { fullTextHits = []; return }
        try? await Task.sleep(for: .milliseconds(300))
        guard !Task.isCancelled, keyword == searchText else { return }
        let container = context.container
        let bookTitles = Dictionary(
            uniqueKeysWithValues: books.map { ($0.id, $0.title) })
        let hits: [FullTextHit] = await Task.detached {
            let bg = ModelContext(container)
            var descriptor = FetchDescriptor<Chapter>(
                predicate: #Predicate { $0.content.contains(keyword) })
            descriptor.fetchLimit = 50
            let chapters = (try? bg.fetch(descriptor)) ?? []
            return chapters.map { chapter in
                let ns = chapter.content as NSString
                let r = ns.range(of: keyword)
                let start = max(0, r.location - 20)
                let len = min(ns.length - start, keyword.count + 40)
                return FullTextHit(
                    id: chapter.id,
                    title: "\(bookTitles[chapter.bookId] ?? "") · \(chapter.title)",
                    snippet: r.location == NSNotFound ? ""
                        : ns.substring(with: NSRange(location: start, length: len)),
                    bookId: chapter.bookId, chapterIndex: chapter.index)
            }
        }.value
        if keyword == searchText { fullTextHits = hits }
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
                } else if !searchText.isEmpty, !fullTextHits.isEmpty {
                    List(fullTextHits, id: \.id) { hit in
                        if let book = books.first(where: { $0.id == hit.bookId }) {
                            NavigationLink {
                                ReaderView(book: book,
                                           startChapter: hit.chapterIndex)
                            } label: {
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(hit.title).font(.subheadline.weight(.medium))
                                    Text(hit.snippet).font(.caption)
                                        .foregroundStyle(.secondary).lineLimit(2)
                                }
                            }
                        }
                    }
                    .listStyle(.plain)
                } else if isGrid {
                    grid
                } else {
                    list
                }
            }
            // v3.1 根治模糊延迟：旧版每帧 SwiftUI .blur 重糊整网格 +
            // popProgress @State 每帧重绘整页 body，必然掉帧残留。
            // 改 UIVisualEffectView + animator scrub 由探针直驱（GPU），
            // SwiftUI state 只在 0/1 终态写一次。overlay 可见时自挡触摸。
            .overlay(PopBlurOverlay(controller: popBlur).ignoresSafeArea())
            .background(NavigationPopFix())
            .background(PopProgressProbe(progress: $popProgress, blur: popBlur))
            .onAppear { SpotlightIndexer.index(books) }
            .navigationTitle("书架")
            .searchable(text: $searchText, prompt: "搜书名、作者或已缓存正文")
            .task(id: searchText) { await refreshFullTextHits() }
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Menu {
                        Button { showLocalImporter = true } label: {
                            Label("导入本地书（TXT/EPUB/MD/PDF 等）", systemImage: "doc.badge.plus")
                        }
                        Menu("排序") {
                            Picker("排序", selection: $sortMode) {
                                Text("最近阅读").tag("recent")
                                Text("书名").tag("title")
                                Text("阅读进度").tag("progress")
                                Text("章节数").tag("chapters")
                            }
                        }
                    } label: {
                        Image(systemName: "ellipsis.circle")
                    }
                    .accessibilityLabel("书架菜单：导入本地书与排序")
                }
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
            .fileImporter(isPresented: $showLocalImporter,
                          allowedContentTypes: Self.localBookTypes,
                          allowsMultipleSelection: true) { result in
                switch result {
                case .success(let urls):
                    var ok = 0; var fail = ""
                    for url in urls {
                        do {
                            _ = try LocalBook.importFile(url: url, context: context)
                            ok += 1
                        } catch { fail = error.localizedDescription }
                    }
                    toast = ok > 0 ? "已导入 \(ok) 本本地书"
                        : "导入失败：\(fail)"
                case .failure(let error):
                    toast = "导入失败：\(error.localizedDescription)"
                }
            }
            .sheet(item: $switchBook) { book in SourceSwitchSheet(book: book) }
            .sheet(item: $coverBook) { book in CoverSearchView(book: book) }
            .overlay(alignment: .bottom) {
                VStack(spacing: 10) {
                    if let cacheProgress {
                        HStack(spacing: 12) {
                            ProgressView()
                            Text(cacheProgress).font(.subheadline)
                            Button("取消") { cacheTask?.cancel() }
                                .font(.subheadline.weight(.semibold))
                        }
                        .padding(.horizontal, 16).padding(.vertical, 6)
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
                ForEach(Array(filtered.enumerated()), id: \.element.id) { index, book in
                    NavigationLink {
                        BookDetailView(book: book)
                            .navigationTransition(.zoom(sourceID: book.id, in: zoomNamespace))
                    } label: {
                        VStack(alignment: .leading, spacing: 8) {
                            BookCover(book: book, width: 104)
                                .matchedGeometryEffect(id: book.id, in: coverNamespace)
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
                        .frame(width: 104, alignment: .leading)
                        .opacity(gridAppeared ? 1 : 0)          // G8 入场 stagger
                        .offset(y: gridAppeared ? 0 : 14)
                        .animation(Motion.standard.delay(
                            Motion.reduceMotion ? 0 : Double(min(index, 12)) * 0.03),
                                   value: gridAppeared)
                    }
                    .buttonStyle(PressableButtonStyle())
                    .contextMenu { bookMenu(book) }
                }
            }
            .padding(20)
        }
        .refreshable { try? await Task.sleep(for: .milliseconds(400)) }
        .onAppear { gridAppeared = true }
        .animation(Motion.standard, value: isGrid)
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
                            .matchedGeometryEffect(id: book.id, in: coverNamespace)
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
            switchBook = book
        }
        Button("换封面", systemImage: "photo.on.rectangle.angled") {
            coverBook = book
        }
        Button("缓存全本", systemImage: "arrow.down.circle") {
            cacheWholeBook(book)
        }
        Button("移除", systemImage: "trash", role: .destructive) {
            // B30：先写删除标记（30 天过期），其他设备同步时删掉，
            // 避免云端旧记录把书复活
            CloudSync.shared.markDeleted(bookId: book.id)
            context.delete(book)
            try? context.save()
        }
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
    @Environment(\.modelContext) private var context
    @AppStorage("themeId") private var themeId = "xuanzhi"
    @Environment(\.colorScheme) private var colorScheme
    @Namespace private var zoomNamespace
    @State private var showReader = false
    @State private var reloadingTOC = false
    @State private var tocMessage: String?
    @State private var showCoverSearch = false
    @State private var introExpanded = false
    @State private var exportURL: URL?
    @State private var exportError: String?
    // v1.1 读书页→详情 侧滑返回门控：转场中详情整体模糊+不可点，返回钮禁用。
    @State private var popProgress: Double = 1
    @State private var popBlur = PopBlurController()
    @Environment(\.dismiss) private var dismiss
    private var theme: ReadingTheme { ReadingTheme.resolved(themeId, dark: colorScheme == .dark) }

    var body: some View {
        ScrollView {
            VStack(spacing: 20) {
                ZStack {
                    // 内容层：封面主色模糊背景
                    AmbientGlow(hex: book.accentHex)   // G3 主色环境光呼吸
                        .frame(height: 340)
                        .blur(radius: 24)
                        .mask(LinearGradient(colors: [.black, .clear],
                                             startPoint: .top, endPoint: .bottom))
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
                    // v2.6 简介默认显示 6 行，长简介可展开看全
                    Text(book.intro)
                        .font(.body).foregroundStyle(theme.foreground.opacity(0.85))
                        .multilineTextAlignment(.center)
                        .lineLimit(introExpanded ? nil : 6)
                        .padding(.horizontal, 8)
                    if book.intro.count > 120 {
                        Button(introExpanded ? "收起简介" : "展开简介") {
                            withAnimation { introExpanded.toggle() }
                        }
                        .font(.caption)
                    }
                    HStack(spacing: 8) {
                        ZStack {   // G9 进度环 trim 动效
                            Circle().stroke(.gray.opacity(0.25), lineWidth: 3)
                            Circle().trim(from: 0, to: book.progress)
                                .stroke(Color(hex: book.accentHex),
                                        style: StrokeStyle(lineWidth: 3, lineCap: .round))
                                .rotationEffect(.degrees(-90))
                                .animation(Motion.standard, value: book.progress)
                        }
                        .frame(width: 22, height: 22)
                        Text("已读 \(Int(book.progress * 100))% · 共 \(book.totalChapters) 章")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                .padding(22)
                .glassSurface(cornerRadius: 28)
                .padding(.horizontal, 20)

                Button {
                    showReader = true
                } label: {
                    Label("继续阅读", systemImage: "book.pages")
                        .font(.subheadline.weight(.semibold))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 8)
                }
                .buttonStyle(PressableProminentButtonStyle())
                .tint(Color(hex: book.accentHex))
                .padding(.horizontal, 20)

                Button {
                    showCoverSearch = true
                } label: {
                    Label("换封面（聚合搜图）", systemImage: "photo.on.rectangle.angled")
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 6)
                }
                .buttonStyle(PressableBorderedButtonStyle())
                .padding(.horizontal, 20)

                if let exportURL {
                    ShareLink(item: exportURL) {
                        Label("分享导出的 TXT", systemImage: "square.and.arrow.up")
                            .frame(maxWidth: .infinity).padding(.vertical, 6)
                    }
                    .buttonStyle(PressableBorderedButtonStyle())
                    .padding(.horizontal, 20)
                } else {
                    Button {
                        do { exportURL = try LocalBook.exportTXT(book: book, context: context) }
                        catch { exportError = error.localizedDescription }
                    } label: {
                        Label("导出 TXT（已缓存正文）", systemImage: "doc.text")
                            .frame(maxWidth: .infinity).padding(.vertical, 6)
                    }
                    .buttonStyle(PressableBorderedButtonStyle())
                    .padding(.horizontal, 20)
                }
                if let exportError {
                    Text(exportError).font(.caption).foregroundStyle(.secondary)
                }

                // B34：重新加载目录（目录为空/源站更新时不用删书重加）
                Button {
                    Task { await reloadTOC() }
                } label: {
                    if reloadingTOC {
                        HStack(spacing: 8) {
                            ProgressView()
                            Text("正在加载目录…")
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 6)
                    } else {
                        Label("重新加载目录", systemImage: "arrow.clockwise")
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 6)
                    }
                }
                .buttonStyle(PressableBorderedButtonStyle())
                .disabled(reloadingTOC)
                .padding(.horizontal, 20)

                if let tocMessage {
                    Text(tocMessage)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 20)
                }
            }
            .padding(.bottom, 32)
            .frame(maxWidth: 720)  // I8 iPad/横屏限宽居中
            .frame(maxWidth: .infinity)
        }
        .background(theme.background)
        .overlay(PopBlurOverlay(controller: popBlur).ignoresSafeArea())
        .background(PopProgressProbe(progress: $popProgress, blur: popBlur))
        .navigationBarBackButtonHidden(true)
        .toolbar {
            ToolbarItem(placement: .topBarLeading) {
                Button { dismiss() } label: {
                    Image(systemName: "chevron.left")
                }
                .disabled(popProgress < 1)
                .accessibilityLabel("返回书架")
            }
        }
        .navigationBarTitleDisplayMode(.inline)
        .sheet(isPresented: $showCoverSearch) { CoverSearchView(book: book) }
        .navigationDestination(isPresented: $showReader) {
            // A-1 恢复 zoom：全屏 pan 由 ZoomEdgeOnlyLimiter 禁用，
            // 只认左边缘 24pt interactivePop，zoom 跟手缩回封面。
            ReaderView(book: book)
                .navigationTransition(.zoom(sourceID: book.id,
                                            in: zoomNamespace))
        }
    }

    /// B34：按当前书源重新拉目录合并落库。
    /// 已缓存正文按章节 URL（优先）/序号保住，不因重载目录丢失；
    /// 新目录变短时多出的旧章节删除，阅读进度夹回有效范围。
    @MainActor
    private func reloadTOC() async {
        guard !reloadingTOC else { return }
        reloadingTOC = true
        defer { reloadingTOC = false }
        tocMessage = nil
        let sourceId = book.sourceId
        let descriptor = FetchDescriptor<BookSource>(
            predicate: #Predicate { $0.id == sourceId })
        guard let stored = try? context.fetch(descriptor).first,
              let source = try? JSONDecoder().decode(
                LegadoSource.self, from: Data(stored.rawJSON.utf8)) else {
            tocMessage = "找不到这本书的书源，可能已被删除，无法重载目录"
            return
        }
        guard !book.bookURL.isEmpty else {
            tocMessage = "这本书没有书籍地址，无法重载目录"
            return
        }
        do {
            let chapters = try await LegadoEngine().tableOfContents(
                source: source, bookURL: book.bookURL)
            guard !chapters.isEmpty else {
                tocMessage = "目录为空：该源目录规则可能已失效，可换源后重试"
                return
            }
            let bookId = book.id
            let chapterDescriptor = FetchDescriptor<Chapter>(
                predicate: #Predicate { $0.bookId == bookId },
                sortBy: [SortDescriptor(\Chapter.index)])
            let existing = (try? context.fetch(chapterDescriptor)) ?? []
            var byURL: [String: Chapter] = [:]
            var byIndex: [Int: Chapter] = [:]
            for chapter in existing {
                if !chapter.url.isEmpty { byURL[chapter.url] = chapter }
                byIndex[chapter.index] = chapter
            }
            var kept: Set<ObjectIdentifier> = []
            for info in chapters {
                if let chapter = byURL[info.url] ?? byIndex[info.index],
                   !kept.contains(ObjectIdentifier(chapter)) {
                    chapter.index = info.index
                    chapter.id = "\(bookId)#\(info.index)"
                    chapter.title = info.title
                    chapter.url = info.url
                    chapter.volumeTitle = info.volumeTitle
                    // content / isCached 不动：保住已缓存正文
                    kept.insert(ObjectIdentifier(chapter))
                } else {
                    let created = Chapter(
                        bookId: bookId, index: info.index, title: info.title,
                        url: info.url, volumeTitle: info.volumeTitle)
                    context.insert(created)
                    kept.insert(ObjectIdentifier(created))
                }
            }
            for chapter in existing
            where !kept.contains(ObjectIdentifier(chapter)) {
                context.delete(chapter)
            }
            book.totalChapters = chapters.count
            if book.chapterIndex >= chapters.count {
                book.chapterIndex = max(0, chapters.count - 1)
                book.chapterOffset = 0
            }
            try? context.save()
            tocMessage = "目录已更新：共 \(chapters.count) 章，已缓存正文保留"
        } catch {
            tocMessage = "目录加载失败：\(error.localizedDescription)"
        }
    }
}

/// v1.0-6 侧滑/zoom 返回时轮询 transitionCoordinator.percentComplete，
/// 驱动下层书架渐进模糊预览；落定 progress=1 恢复交互。无返回钮。
/// v3.1 毛玻璃控制器：探针逐帧直写 animator.fractionComplete，
/// 不经 SwiftUI @State，避免整页 body 每帧重绘（模糊延迟根源）。
final class PopBlurController {
    weak var effectView: UIVisualEffectView?
    private var animator: UIViewPropertyAnimator?
    func attach(_ view: UIVisualEffectView) {
        effectView = view
        view.isHidden = true
        view.effect = nil
    }
    func set(_ progress: Double) {
        guard let view = effectView else { return }
        let p = min(1, max(0, progress))
        if p >= 0.999 {
            animator?.stopAnimation(true); animator = nil
            view.effect = nil; view.isHidden = true
            return
        }
        view.isHidden = false
        if animator == nil {
            view.effect = nil
            let a = UIViewPropertyAnimator(duration: 1, curve: .linear) { [weak view] in
                view?.effect = UIBlurEffect(style: .systemMaterial)
            }
            a.pausesOnCompletion = true
            animator = a
        }
        animator?.fractionComplete = CGFloat(1 - p)
    }
    func detach() {
        animator?.stopAnimation(true); animator = nil
        effectView = nil
    }
}

struct PopBlurOverlay: UIViewRepresentable {
    let controller: PopBlurController
    func makeUIView(context: Context) -> UIVisualEffectView {
        let v = UIVisualEffectView(effect: nil)
        controller.attach(v)
        return v
    }
    func updateUIView(_ uiView: UIVisualEffectView, context: Context) {
        if controller.effectView !== uiView { controller.attach(uiView) }
    }
    static func dismantleUIView(_ uiView: UIVisualEffectView, coordinator: ()) {}
}

struct PopProgressProbe: UIViewControllerRepresentable {
    @Binding var progress: Double
    let blur: PopBlurController
    func makeUIViewController(context: Context) -> UIViewController { Probe(owner: self) }
    func updateUIViewController(_ vc: UIViewController, context: Context) {
        (vc as? Probe)?.owner = self
    }
    final class Probe: UIViewController {
        var owner: PopProgressProbe
        private var link: CADisplayLink?
        private var lastP: Double = 1
        private var gestureActive = false  // v3.1 手指位移为真源
        init(owner: PopProgressProbe) { self.owner = owner; super.init(nibName: nil, bundle: nil) }
        required init?(coder: NSCoder) { fatalError() }
        /// v2.7 探针 VC 挂在 SwiftUI background 里，自身 transitionCoordinator
        /// 可能为 nil（zoom 转场挂在 nav 上），旧版因此拿不到 percentComplete：
        /// 双向跟手失效、清模糊等 viewDidAppear 迟到残留 1-2s。
        /// 改从 navigationController 取 coordinator，双路兜底。
        private var coordinator: UIViewControllerTransitionCoordinator? {
            transitionCoordinator ?? navigationController?.transitionCoordinator
        }
        override func viewWillAppear(_ animated: Bool) {
            super.viewWillAppear(animated)
            attachPopGesture()
            guard let tc = coordinator else { setProgress(1); return }
            setProgress(geometryProgress(tc))
            link?.invalidate()
            let l = CADisplayLink(target: self, selector: #selector(tick))
            l.preferredFramesPerSecond = 120
            l.add(to: .main, forMode: .common); link = l
            // 权威终态：coordinator completion（完成/取消都回调）
            tc.animate(alongsideTransition: nil) { [weak self] ctx in
                self?.link?.invalidate(); self?.link = nil
                // 完成→清晰(1)；取消→回糊(0)被阅读页盖住，下次侧滑从糊起
                self?.setProgress(ctx.isCancelled ? 0 : 1)
            }
            // v2.9 兜底无条件清零：转场已结束(coordinator nil)却还糊着
            // 就是残留，旧版 lastP>0.5 门槛让低进度永远不清（长时模糊）。
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) { [weak self] in
                guard let self, self.coordinator == nil else { return }
                self.link?.invalidate(); self.link = nil
                self.setProgress(1)
            }
        }
        override func viewDidAppear(_ animated: Bool) {
            super.viewDidAppear(animated)
            link?.invalidate(); link = nil
            gestureActive = false
            setProgress(1)
        }
        /// v3.1 直接听 interactivePop 手指位移：percentComplete 在 zoom
        /// 转场里可能迟滞/跳变，translation 与手指同帧、双向。
        private func attachPopGesture() {
            guard let g = navigationController?.interactivePopGestureRecognizer
            else { return }
            g.removeTarget(self, action: #selector(popGesture(_:)))
            g.addTarget(self, action: #selector(popGesture(_:)))
        }
        @objc private func popGesture(_ g: UIPanGestureRecognizer) {
            guard let nav = navigationController,
                  nav.viewControllers.count > 1 else { return }
            switch g.state {
            case .began, .changed:
                guard coordinator != nil else { return }
                gestureActive = true
                let w = nav.view.bounds.width
                guard w > 0 else { return }
                setProgress(Double(g.translation(in: nav.view).x / w))
            case .ended, .cancelled, .failed:
                gestureActive = false  // 松手后 displayLink/coordinator 收尾
            default: break
            }
        }
        override func viewWillDisappear(_ animated: Bool) {
            super.viewWillDisappear(animated)
            // 被 push 盖住时预置糊态，侧滑预览从糊渐清
            if coordinator != nil { setProgress(0) }
        }
        /// v2.9 进度 = max(percentComplete, presentation frame.minX/屏宽)。
        /// v2.8 只用 model frame.minX：zoom 转场退出页是缩放不是平移，
        /// minX 几乎不动→进度卡低位、无渐变清晰；且 model frame 在
        /// completion 期已是终值会跳变。presentation frame 是屏幕上
        /// 真实位置，与手指同帧；percentComplete 兜底 zoom 情形。
        /// 两者都随手指双向变化，不取历史 max，往回拖模糊加深。
        private func geometryProgress(_ tc: UIViewControllerTransitionCoordinator) -> Double {
            guard let from = tc.view(forKey: .from) else {
                return min(1, max(0, Double(tc.percentComplete)))
            }
            let w = navigationController?.view.bounds.width ?? from.bounds.width
            guard w > 0 else { return lastP }
            let presented = from.layer.presentation()?.frame ?? from.frame
            let geo = Double(presented.minX / w)
            return min(1, max(0, max(geo, Double(tc.percentComplete))))
        }
        /// 直写禁用动画事务（transaction nil 效果），不取 max 不单调。
        private func setProgress(_ p: Double) {
            let p = min(1, max(0, p))
            if abs(p - lastP) < 0.001, p != 0, p != 1 { return }
            lastP = p
            owner.blur.set(p)  // 逐帧只直驱毛玻璃
            // SwiftUI state 只写终态，避免整页每帧重绘
            if p == 0 || p == 1 {
                var tx = Transaction()
                tx.disablesAnimations = true
                withTransaction(tx) { owner.progress = p }
            }
        }
        @objc private func tick() {
            if gestureActive { return }  // 手指位移驱动中，不抢
            if let tc = coordinator {
                let p = geometryProgress(tc)
                setProgress(p)
                if p >= 1 {
                    link?.invalidate(); link = nil
                    setProgress(1)
                }
            } else {
                // 转场结束无条件清晰，绝不留残留模糊
                link?.invalidate(); link = nil
                setProgress(1)
            }
        }
    }
}
