import SwiftUI
import SwiftData

/// 阅读页：正文在下，底部浮动玻璃胶囊菜单（目录/亮度/字号/翻页）。
struct ReaderView: View {
    let book: Book
    @Environment(\.modelContext) private var context
    @Query private var chapters: [Chapter]
    @AppStorage("themeId") private var themeId = "xuanzhi"
    @AppStorage("fontSize") private var fontSize = 19.0
    @AppStorage("lineSpacing") private var lineSpacing = 1.7
    @State private var chapterIndex: Int
    @State private var showMenu = true
    @State private var showTOC = false
    @State private var showSettings = false
    @Namespace private var glassNamespace

    init(book: Book) {
        self.book = book
        _chapterIndex = State(initialValue: min(book.chapterIndex, 5))
        let bookId = book.id
        _chapters = Query(
            filter: #Predicate<Chapter> { $0.bookId == bookId },
            sort: \Chapter.index
        )
    }

    private var theme: ReadingTheme { ReadingTheme.named(themeId) }
    private var chapter: Chapter? {
        chapters.first { $0.index == chapterIndex } ?? chapters.first
    }
    private var bodyText: String {
        if let chapter, !chapter.content.isEmpty { return chapter.content }
        return SampleText.chapter(chapterIndex)
    }

    var body: some View {
        ZStack(alignment: .bottom) {
            theme.background.ignoresSafeArea()
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    Text(chapter?.title ?? "第 \(chapterIndex + 1) 章")
                        .font(.system(size: 24, weight: .bold, design: .serif))
                        .foregroundStyle(theme.foreground)
                        .padding(.top, 12)
                    ForEach(Array(bodyText.split(separator: "\n").enumerated()),
                            id: \.offset) { _, paragraph in
                        Text("　　" + paragraph)   // 首行缩进 2 字符
                            .font(.system(size: fontSize, design: .serif))
                            .foregroundStyle(theme.foreground)
                            .lineSpacing(fontSize * (lineSpacing - 1))
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    HStack {
                        Button("上一章") { turnPage(-1) }
                            .disabled(chapterIndex <= 0)
                        Spacer()
                        Button("下一章") { turnPage(1) }
                    }
                    .font(.subheadline.weight(.medium))
                    .padding(.vertical, 24)
                }
                .padding(.horizontal, 22)
                .padding(.bottom, 90)
            }
            .onTapGesture {
                withAnimation(Motion.standard) { showMenu.toggle() }
            }

            if showMenu {
                glassMenu
                    .padding(.bottom, 18)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(showMenu ? .visible : .hidden, for: .navigationBar)
        .sheet(isPresented: $showTOC) { tocSheet }
        .sheet(isPresented: $showSettings) { settingsSheet }
        .onDisappear {
            book.chapterIndex = chapterIndex
            book.lastReadAt = .now
            try? context.save()
        }
    }

    /// 底部浮动玻璃胶囊：GlassEffectContainer 让相邻玻璃形状融合（iOS 26+）。
    private var glassMenu: some View {
        GlassCapsule(spacing: 6) {
            menuButton("list.bullet", label: "目录") { showTOC = true }
            menuButton("sun.max", label: "亮度") { showSettings = true }
            menuButton("textformat.size", label: "字号") { showSettings = true }
            menuButton("book.pages", label: "翻页") { turnPage(1) }
        }
        .padding(6)
        .glassSurface(cornerRadius: 32, tint: Color(hex: book.accentHex).opacity(0.25),
                      interactive: true)
        .shadow(color: .black.opacity(0.18), radius: 16, y: 8)
    }

    private func menuButton(_ icon: String, label: String,
                            action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 2) {
                Image(systemName: icon).font(.system(size: 19))
                Text(label).font(.caption2)
            }
            .frame(width: 62, height: 50)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(theme.foreground)
        .accessibilityLabel(label)
    }

    private func turnPage(_ delta: Int) {
        withAnimation(Motion.standard) {
            chapterIndex = max(0, chapterIndex + delta)
        }
    }

    private var tocSheet: some View {
        NavigationStack {
            List {
                ForEach(chapters) { chapter in
                    Button {
                        chapterIndex = chapter.index
                        showTOC = false
                    } label: {
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                if !chapter.volumeTitle.isEmpty {
                                    Text(chapter.volumeTitle)
                                        .font(.caption).foregroundStyle(.secondary)
                                }
                                Text(chapter.title)
                                    .foregroundStyle(chapter.index == chapterIndex
                                                     ? Color(hex: book.accentHex) : .primary)
                            }
                            Spacer()
                            if chapter.isCached {
                                Image(systemName: "arrow.down.circle.fill")
                                    .font(.caption).foregroundStyle(.green)
                            }
                        }
                    }
                }
                if chapters.isEmpty {
                    Text("目录将在引擎接入后从书源加载")
                        .foregroundStyle(.secondary)
                }
            }
            .navigationTitle("目录")
            .navigationBarTitleDisplayMode(.inline)
        }
        .presentationDetents([.medium, .large])
    }

    private var settingsSheet: some View {
        NavigationStack {
            Form {
                Section("字号") {
                    Slider(value: $fontSize, in: 14...28, step: 1) {
                        Text("字号")
                    } minimumValueLabel: {
                        Text("A").font(.caption)
                    } maximumValueLabel: {
                        Text("A").font(.title3)
                    }
                }
                Section("行距") {
                    Slider(value: $lineSpacing, in: 1.4...2.0, step: 0.1)
                }
                Section("主题") {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 84), spacing: 12)],
                              spacing: 12) {
                        ForEach(ReadingTheme.all) { item in
                            Button {
                                withAnimation(Motion.standard) { themeId = item.id }
                            } label: {
                                VStack(spacing: 6) {
                                    RoundedRectangle(cornerRadius: 12)
                                        .fill(item.background)
                                        .frame(height: 52)
                                        .overlay {
                                            Text("墨")
                                                .font(.system(size: 22, design: .serif))
                                                .foregroundStyle(item.foreground)
                                        }
                                        .overlay(
                                            RoundedRectangle(cornerRadius: 12)
                                                .strokeBorder(themeId == item.id
                                                              ? Color.accentColor : .secondary.opacity(0.3),
                                                              lineWidth: themeId == item.id ? 2 : 1)
                                        )
                                    Text(item.name).font(.caption)
                                        .foregroundStyle(.primary)
                                }
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.vertical, 4)
                }
            }
            .navigationTitle("阅读设置")
            .navigationBarTitleDisplayMode(.inline)
        }
        .presentationDetents([.medium])
    }
}
