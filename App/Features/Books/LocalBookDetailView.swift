import SwiftUI

@MainActor
final class LocalBookDetailViewModel: ObservableObject {
    @Published private(set) var chapters: [BookChapter] = []
    @Published private(set) var isLoading = false
    @Published private(set) var errorMessage: String?

    private let service = LocalBookService.live()
    private var loadedBook: Book?
    private var generation = 0

    func refresh(book: Book) async {
        loadedBook = nil
        await load(book: book)
    }

    func load(book: Book) async {
        guard loadedBook != book else { return }
        generation += 1
        let request = generation
        // 已有目录时静默刷新，不切到 loading 占位，避免目录闪烁。
        isLoading = chapters.isEmpty
        errorMessage = nil
        defer { if generation == request { isLoading = false } }
        do {
            let report = try await Task.detached { [service] in try service.loadChapters(book: book) }.value
            guard generation == request, !Task.isCancelled else { return }
            chapters = report.chapters
            loadedBook = book
        } catch {
            guard generation == request, !Task.isCancelled else { return }
            errorMessage = error.localizedDescription
        }
    }
}

struct LocalBookDetailView: View {
    @EnvironmentObject private var library: BookLibraryModel
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme
    @AppStorage(ChineseConverterMode.preferenceKey) private var chineseConverterType = ChineseConverterMode.off
    let book: Book
    @StateObject private var model = LocalBookDetailViewModel()
    @State private var showsTableOfContents = false
    @State private var showsRemoveConfirmation = false
    @State private var showsTocRule = false
    @State private var reloadingTOC = false
    @State private var editingRemark: Book?

    private var currentBook: Book { library.books.first { $0.bookUrl == book.bookUrl } ?? book }

    // A note edit should not trigger a full TXT/EPUB parse.
    // 1.3.15 修复版：阅读进度（章节/位置/时间等易变字段）同样不能
    // 触发目录重解析。旧版只清 remark，从阅读页返回时进度已变化，
    // .task(id:) 重跑且 loadedBook 不等，目录被重新加载并闪一下。
    private var directoryInput: Book {
        var input = currentBook
        input.remark = nil
        input.durChapterTitle = nil
        input.durChapterIndex = 0
        input.durVolumeIndex = 0
        input.chapterInVolumeIndex = 0
        input.durChapterPos = 0
        input.durChapterTime = 0
        input.lastCheckTime = 0
        input.lastCheckCount = 0
        input.latestChapterTime = 0
        input.syncTime = 0
        input.order = 0
        input.originOrder = 0
        return input
    }

    var body: some View {
        let book = currentBook
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                VStack(spacing: 14) {
                    BookCoverArtwork(title: book.name, author: book.author, remoteURL: book.displayCoverURL, width: 108, height: 154)
                    Text(book.name).font(.title2.bold())
                    if !book.author.isEmpty { Text(book.author).font(.subheadline).foregroundStyle(.secondary) }
                    HStack {
                        StatusPill(text: "本地 " + (URL(string: book.bookUrl)?.pathExtension.uppercased() ?? "TXT"), systemImage: "doc.text.fill")
                        if let charset = book.charset { StatusPill(text: charset, color: ReadingTheme.coral, systemImage: "character") }
                    }
                    Text(book.originName).font(.caption).foregroundStyle(.secondary)
                    // v2-m：旧墨海流程——继续阅读+刷新目录落在详情页玻璃卡内。
                    HStack(spacing: 12) {
                        NavigationLink {
                            ReaderView(book: book, chapters: model.chapters,
                                       initialIndex: min(max(book.durChapterIndex, 0), max(model.chapters.count - 1, 0)))
                        } label: {
                            // 1.3.12：与网络搜索详情统一大小（headline+高52黑pill）。
                            Text(book.hasStartedReading ? "继续阅读" : "开始阅读")
                                .font(.headline)
                                .lineLimit(1)
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(DetailPillButtonStyle(primary: true))
                        .disabled(model.chapters.isEmpty)
                        Button {
                            Task {
                                reloadingTOC = true
                                await model.refresh(book: directoryInput)
                                reloadingTOC = false
                            }
                        } label: {
                            if reloadingTOC {
                                HStack(spacing: 6) {
                                    ProgressView().controlSize(.small)
                                    Text("刷新中…").lineLimit(1)
                                }
                                .font(.body.weight(.medium))
                                .lineLimit(1)
                            } else {
                                Label("刷新目录", systemImage: "arrow.clockwise")
                                    .font(.body.weight(.medium))
                                    .lineLimit(1)
                            }
                        }
                        .buttonStyle(DetailPillButtonStyle(primary: false))
                        .disabled(reloadingTOC)
                    }
                }
                .padding(18)
                .mohaiGlass(cornerRadius: 28)
                .padding(.top, 12)

                Divider()
                if let remark = book.displayRemark {
                    BookRemarkCard(remark: remark) { editingRemark = book }
                }
                // 1.3.15：简介/目录与网络搜索书籍详情统一平铺风格，
                // 不再套 ReadingCard 灰卡（与上方玻璃卡不协调）。
                if let intro = book.intro, !intro.isEmpty {
                    VStack(alignment: .leading, spacing: 10) {
                        Text("简介").font(.headline)
                        Text(intro).font(.subheadline).foregroundStyle(.secondary).lineSpacing(5)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    Divider()
                }
                VStack(alignment: .leading, spacing: 0) {
                    HStack {
                        Text("目录").font(.headline)
                        Spacer()
                        Text("\(model.chapters.count) 章").font(.caption).foregroundStyle(.secondary)
                    }
                    .padding(.bottom, 12)
                    if model.isLoading {
                        HStack { Spacer(); ProgressView("正在识别章节…"); Spacer() }.padding(.vertical, 28)
                    } else if let error = model.errorMessage {
                        ReadingUnavailableView("无法读取本地书", systemImage: "doc.badge.ellipsis", description: Text(error))
                    } else {
                        ForEach(Array(model.chapters.lazy.filter { !$0.isVolume }.prefix(8).enumerated()), id: \.element.id) { offset, chapter in
                            if offset > 0 { Divider() }
                            NavigationLink {
                                ReaderView(book: book, chapters: model.chapters, initialIndex: chapter.index)
                            } label: {
                                HStack(spacing: 12) {
                                    Text(String(format: "%02d", offset + 1))
                                        .font(.caption.monospacedDigit()).foregroundStyle(.tertiary).frame(width: 28)
                                    Text(ChineseScriptConverter().convert(chapter.title, mode: chineseConverterType))
                                        .font(.subheadline).foregroundStyle(.primary).lineLimit(2)
                                    Spacer()
                                    Image(systemName: "chevron.right").font(.caption.bold()).foregroundStyle(.tertiary)
                                }
                                .padding(.vertical, 12)
                            }
                            .buttonStyle(.plain)
                        }
                        if model.chapters.count > 8 {
                            Divider()
                            Button {
                                showsTableOfContents = true
                            } label: {
                                Label("查看全部目录", systemImage: "list.bullet")
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 10)
                            }
                        }
                    }
                }
            }
            .padding(.horizontal, 20).padding(.bottom, 30)
        }
        .background(MohaiShelfStyle.paper(colorScheme).ignoresSafeArea())
        // 1.3.15 修复版：与网络书籍详情统一走自定义左缘侧滑退出。
        // 旧版本地详情走系统 interactivePop，从阅读页（自定义转场）
        // 返回后其 view 层级/安全区与系统转场不一致，侧滑时导航栏
        // 返回箭头与居中书名会先往左跳一下再恢复。
        .interactiveZoomPopEligible()
        .navigationTitle(book.name)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    Button("书籍备注", systemImage: "note.text") { editingRemark = book }
                        .accessibilityIdentifier("bookDetail.editRemark")
                    Button("全部目录", systemImage: "list.bullet") { showsTableOfContents = true }
                    if URL(string: book.bookUrl)?.pathExtension.lowercased() == "txt" {
                        Button("重新分章", systemImage: "list.bullet.indent") { showsTocRule = true }
                    }
                    Button("移出书架", systemImage: "trash", role: .destructive) { showsRemoveConfirmation = true }
                } label: { Image(systemName: "ellipsis.circle") }
                .accessibilityLabel("本地书操作")
            }
        }
        .task(id: directoryInput) { await model.load(book: directoryInput) }
        .sheet(item: $editingRemark) { book in BookRemarkEditor(book: book) }
        .sheet(isPresented: $showsTocRule) { LocalBookTocRuleView(book: book) }
        .fullScreenCover(isPresented: $showsTableOfContents) {
            LocalBookTableOfContentsView(book: book, chapters: model.chapters)
        }
        .confirmationDialog("从书架移除《\(book.name)》？", isPresented: $showsRemoveConfirmation) {
            Button("移出书架", role: .destructive) {
                Task { await library.remove(bookURL: book.bookUrl); dismiss() }
            }
            Button("取消", role: .cancel) {}
        }
    }
}

private struct LocalBookTableOfContentsView: View {
    @Environment(\.dismiss) private var dismiss
    let book: Book
    let chapters: [BookChapter]
    @State private var query = ""
    @State private var descending = false

    var body: some View {
        ReadingNavigationStack {
            BookDetailChapterList(chapters: chapters, search: query, descending: descending, progress: nil) { chapter, title, number in
                NavigationLink {
                    ReaderView(book: book, chapters: chapters, initialIndex: chapter.index)
                } label: {
                    HStack {
                        Text("\(number)").font(.caption.monospacedDigit()).foregroundStyle(.secondary).frame(width: 42, alignment: .trailing)
                        Text(title).lineLimit(2)
                        Spacer()
                        if chapter.index == book.durChapterIndex {
                            Image(systemName: "location.fill").foregroundStyle(ReadingTheme.accent)
                        }
                    }
                }
            }
            .searchable(text: $query, prompt: "搜索目录")
            .navigationTitle("目录")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("关闭") { dismiss() } }
                ToolbarItem(placement: .topBarTrailing) {
                    Button(descending ? "正序" : "倒序", systemImage: "arrow.up.arrow.down") { descending.toggle() }
                }
            }
        }
    }
}


private struct LocalBookTocRuleView: View {
    @EnvironmentObject private var library: BookLibraryModel
    @Environment(\.dismiss) private var dismiss
    let book: Book
    @State private var rules: [TxtTocRule] = []
    @State private var selection = "current"
    @State private var splitLongChapter = true
    @State private var isLoading = true
    @State private var isSaving = false
    @State private var errorMessage: String?

    private var selectedRule: TxtTocRule? {
        switch selection {
        case "automatic": return nil
        case "none": return TxtTocRule(name: "不识别章节标题", rule: "")
        case "current":
            guard !book.tocUrl.isEmpty else { return nil }
            let pieces = book.tocUrl.components(separatedBy: TxtTocRuleSelector.separator)
            return TxtTocRule(name: "当前规则", rule: pieces[0],
                              replacement: pieces.dropFirst().joined(separator: TxtTocRuleSelector.separator))
        default: return rules.first { String($0.id) == selection }
        }
    }

    var body: some View {
        ReadingNavigationStack {
            List {
                Section("目录规则") {
                    if !book.tocUrl.isEmpty { choice("保留当前规则", value: "current") }
                    choice("自动识别", value: "automatic")
                    choice("不识别章节标题", value: "none")
                    ForEach(rules) { rule in choice(rule.name, value: String(rule.id)) }
                    if isLoading { ProgressView("正在读取规则…") }
                }
                Section {
                    Toggle("拆分超长章节", isOn: $splitLongChapter)
                } footer: {
                    Text("重新识别当前 TXT 文件的目录，并尽量保留阅读位置。原文件、书籍信息和书签保持不变。")
                }
                if let errorMessage { Section { Text(errorMessage).foregroundStyle(.red) } }
            }
            .disabled(isSaving)
            .navigationTitle("重新分章")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }.disabled(isSaving)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(isSaving ? "正在重建…" : "重建目录") {
                        isSaving = true
                        errorMessage = nil
                        Task {
                            let succeeded = await library.rebuildLocalBook(bookURL: book.bookUrl, rule: selectedRule,
                                                                          splitLongChapter: splitLongChapter)
                            isSaving = false
                            if succeeded { dismiss() }
                            else { errorMessage = library.errorMessage ?? "目录未能重建，请重试。" }
                        }
                    }.disabled(isSaving || isLoading)
                }
            }
            .interactiveDismissDisabled(isSaving)
            .task {
                splitLongChapter = book.readConfig?.splitLongChapter ?? true
                if book.tocUrl.isEmpty { selection = "automatic" }
                do { rules = try await library.localTocRules() }
                catch { errorMessage = error.localizedDescription }
                isLoading = false
            }
        }
    }

    private func choice(_ title: String, value: String) -> some View {
        Button { selection = value } label: {
            HStack {
                Text(title).foregroundStyle(.primary)
                Spacer()
                if selection == value { Image(systemName: "checkmark").foregroundStyle(ReadingTheme.accent) }
            }
        }
        .accessibilityIdentifier("localTocRule." + value)
        .accessibilityAddTraits(selection == value ? .isSelected : [])
    }
}
