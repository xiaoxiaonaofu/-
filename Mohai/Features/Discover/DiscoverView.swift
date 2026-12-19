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
                    LazyVStack(alignment: .leading, spacing: 20) {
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
    private func search() async {
        let key = keyword.trimmingCharacters(in: .whitespaces)
        guard !key.isEmpty else { return }
        isSearching = true
        errorMessage = nil
        results = []
        defer { isSearching = false }

        let rawSources = enabledSources.map(\.rawJSON)
        guard !rawSources.isEmpty else {
            errorMessage = "还没有可用书源，先去导入一个"
            return
        }
        let engine = LegadoEngine()
        var failures = 0
        // 并发上限 8：书源成百上千时不把网络和主线程打爆
        for chunkStart in stride(from: 0, to: rawSources.count, by: 8) {
            let chunk = Array(rawSources[chunkStart..<min(chunkStart + 8, rawSources.count)])
            await withTaskGroup(of: [SearchResult].self) { group in
                for raw in chunk {
                    group.addTask {
                        guard let source = try? JSONDecoder().decode(
                            LegadoSource.self, from: Data(raw.utf8)) else { return [] }
                        return (try? await engine.search(
                            source: source, keyword: key, page: 1)) ?? []
                    }
                }
                for await batch in group {
                    if batch.isEmpty { failures += 1 }
                    for item in batch {
                        withAnimation(Motion.standard) { merge(item) }
                    }
                }
            }
        }
        let legadoCount = rawSources.count
        if results.isEmpty {
            errorMessage = failures == legadoCount
                ? "所有书源都没搜到，检查书源或换个关键词"
                : "没搜到相关书籍"
        }
    }

    /// 同书多源合并：书名+作者相同合并成一条，累计来源数。
    private func merge(_ item: SearchResult) {
        if let idx = results.firstIndex(where: {
            $0.title == item.title && $0.author == item.author
        }) {
            results[idx].otherSourceCount += 1
        } else {
            results.append(item)
        }
    }
}
