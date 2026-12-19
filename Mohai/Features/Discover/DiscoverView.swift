import SwiftUI
import SwiftData

struct DiscoverView: View {
    @Query(sort: \BookSource.sortOrder) private var sources: [BookSource]
    @AppStorage("themeId") private var themeId = "xuanzhi"
    @State private var keyword = ""
    @State private var results: [SearchResult] = []
    @State private var isSearching = false
    @State private var errorMessage: String?

    private var theme: ReadingTheme { ReadingTheme.named(themeId) }
    private var enabledSources: [BookSource] { sources.filter(\.enabled) }

    var body: some View {
        NavigationStack {
            ZStack(alignment: .bottom) {
                theme.background.ignoresSafeArea()
                ScrollView {
                    VStack(alignment: .leading, spacing: 20) {
                        searchBar
                        if isSearching {
                            HStack(spacing: 10) {
                                ProgressView()
                                Text("正在并发搜索 \(enabledSources.count) 个书源…")
                                    .font(.subheadline).foregroundStyle(.secondary)
                            }
                        }
                        if !results.isEmpty {
                            Text("搜索结果").font(.headline)
                            ForEach(results) { result in
                                resultRow(result)
                            }
                        } else if !isSearching {
                            Text("按书源浏览").font(.headline)
                            ForEach(enabledSources) { source in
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
                            if enabledSources.isEmpty {
                                GlassEmptyState(icon: "safari", title: "还没有可用书源",
                                                message: "去「我的 → 书源管理」导入一个书源，\n这里就能搜书了。")
                                    .frame(maxWidth: .infinity)
                            }
                        }
                    }
                    .padding(20)
                }
                if let errorMessage {
                    GlassToast(message: errorMessage) {
                        Task { await search() }
                    }
                    .padding(.bottom, 16)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                }
            }
            .navigationTitle("发现")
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
                } label: {
                    Image(systemName: "xmark.circle.fill").foregroundStyle(.tertiary)
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .glassSurface(cornerRadius: 24, interactive: true)
    }

    private func resultRow(_ result: SearchResult) -> some View {
        HStack(alignment: .top, spacing: 14) {
            RoundedRectangle(cornerRadius: 8)
                .fill(LinearGradient(colors: [Color(hex: 0x2E5C6B), Color(hex: 0x2E5C6B).opacity(0.6)],
                                     startPoint: .topLeading, endPoint: .bottomTrailing))
                .frame(width: 52, height: 73)
                .overlay {
                    Text(String(result.title.prefix(2)))
                        .font(.system(size: 15, weight: .semibold, design: .serif))
                        .foregroundStyle(.white)
                }
            VStack(alignment: .leading, spacing: 4) {
                Text(result.title).font(.body.weight(.medium))
                Text(result.author).font(.caption).foregroundStyle(.secondary)
                Text(result.intro).font(.caption)
                    .foregroundStyle(.secondary).lineLimit(2)
                HStack(spacing: 6) {
                    Text(result.sourceName)
                        .font(.caption2)
                        .padding(.horizontal, 7).padding(.vertical, 2)
                        .background(.secondary.opacity(0.12), in: Capsule())
                    if result.otherSourceCount > 0 {
                        Text("\(result.otherSourceCount + 1) 个来源")
                            .font(.caption2).foregroundStyle(.secondary)
                    }
                }
            }
            Spacer()
        }
        .padding(14)
        .glassSurface(cornerRadius: 20)
    }

    /// 多源并发搜索：TaskGroup 并发、结果流式追加、同书多源合并。
    /// 第一版引擎为空实现，这里先把并发与合并的骨架跑通，假数据演示流式追加。
    private func search() async {
        let key = keyword.trimmingCharacters(in: .whitespaces)
        guard !key.isEmpty else { return }
        isSearching = true
        errorMessage = nil
        results = []
        defer { isSearching = false }

        let engine = StubSourceEngine()
        _ = engine // 下一版：for await result in 并发搜索流 { merge(result) }

        // 假数据：模拟流式返回
        let demo: [SearchResult] = [
            SearchResult(sourceId: "a", sourceName: "示例书源 A", title: "\(key)外传",
                         author: "佚名", coverURL: "", intro: "演示结果，引擎接入后替换为真实搜索。",
                         bookURL: "demo://1", otherSourceCount: 2),
            SearchResult(sourceId: "b", sourceName: "示例书源 B", title: "\(key)纪事",
                         author: "佚名", coverURL: "", intro: "同书多源会自动合并成一条，显示来源数。",
                         bookURL: "demo://2"),
        ]
        for item in demo {
            try? await Task.sleep(for: .milliseconds(450))
            withAnimation(Motion.standard) { results.append(item) }
        }
    }
}
