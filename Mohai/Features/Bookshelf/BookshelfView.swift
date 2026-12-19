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
        Button("换源", systemImage: "arrow.triangle.2.circlepath") {}
        Button("缓存全本", systemImage: "arrow.down.circle") {}
        Button("移除", systemImage: "trash", role: .destructive) {
            context.delete(book)
        }
    }
}

/// 书籍详情：封面模糊大图在下，玻璃信息卡浮在上（玻璃层 ≤ 2）。
struct BookDetailView: View {
    let book: Book
    @AppStorage("themeId") private var themeId = "xuanzhi"
    @Namespace private var zoomNamespace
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

                NavigationLink {
                    ReaderView(book: book)
                        .navigationTransition(.zoom(sourceID: book.id, in: zoomNamespace))
                } label: {
                    Label("继续阅读", systemImage: "book.pages")
                        .font(.headline)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 14)
                }
                .buttonStyle(.borderedProminent)
                .tint(Color(hex: book.accentHex))
                .padding(.horizontal, 20)
            }
            .padding(.bottom, 32)
        }
        .background(theme.background)
        .navigationBarTitleDisplayMode(.inline)
    }
}
