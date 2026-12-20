import SwiftUI
import SwiftData
import UIKit
import UniformTypeIdentifiers

struct SourceManagerView: View {
    @Environment(\.modelContext) private var context
    @Query(sort: \BookSource.sortOrder) private var sources: [BookSource]
    @State private var showImporter = false
    @State private var showQRImport = false
    @State private var toast: String?
    @State private var testResults: [String: String] = [:]
    @State private var testing = false

    var body: some View {
        ZStack(alignment: .bottom) {
            List {
                ForEach(sources) { source in
                    NavigationLink {
                        SourceDetailView(source: source)
                    } label: {
                        HStack(spacing: 12) {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(source.name).font(.body.weight(.medium))
                                Text(source.id)
                                    .font(.caption2).foregroundStyle(.secondary)
                                    .lineLimit(1)
                                if let result = testResults[source.id] {
                                    Text(result).font(.caption2)
                                        .foregroundStyle(result.hasPrefix("可用")
                                            ? .green : .orange)
                                        .lineLimit(1)
                                }
                                HStack(spacing: 6) {
                                    if !source.group.isEmpty {
                                        tag(source.group, color: .secondary)
                                    }
                                    if let legado = try? JSONDecoder().decode(
                                        LegadoSource.self,
                                        from: Data(source.rawJSON.utf8)) {
                                        let level = legado.compatibilityLevel
                                        tag(level.rawValue,
                                            color: level == .standard
                                                ? .green : .secondary)
                                    }
                                    switch source.compatibility {
                                    case "full": tag("完全兼容", color: .green)
                                    case "partial": tag("部分兼容", color: .orange)
                                    default: tag("未检测", color: .secondary)
                                    }
                                }
                            }
                            Spacer()
                            Toggle("", isOn: Binding(
                                get: { source.enabled },
                                set: { source.enabled = $0 }
                            ))
                            .labelsHidden()
                        }
                        .padding(.vertical, 2)
                    }
                }
                .onMove { from, to in
                    var reordered = sources
                    reordered.move(fromOffsets: from, toOffset: to)
                    for (i, s) in reordered.enumerated() { s.sortOrder = i }
                }
                .onDelete { offsets in
                    offsets.map { sources[$0] }.forEach { context.delete($0) }
                }
            }
            .overlay {
                if sources.isEmpty {
                    GlassEmptyState(icon: "tray.and.arrow.down",
                                    title: "还没有书源",
                                    message: "墨海不内置书源，\n请导入你自己的 Legado 书源 JSON。",
                                    actionTitle: "导入书源",
                                    action: { showImporter = true })
                }
            }
            if let toast {
                GlassToast(message: toast)
                    .padding(.bottom, 16)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .navigationTitle("书源管理")
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button(testing ? "测源中…" : "一键测源") {
                    Task { await testAllSources() }
                }
                .disabled(testing || sources.isEmpty)
            }
            ToolbarItem(placement: .topBarTrailing) {
                Button { showQRImport = true } label: {
                    Image(systemName: "qrcode.viewfinder")
                }
                .accessibilityLabel("扫码导入")
            }
            ToolbarItem(placement: .topBarTrailing) { EditButton() }
            ToolbarItem(placement: .topBarTrailing) {
                Button { showImporter = true } label: {
                    Image(systemName: "plus")
                }
                .accessibilityLabel("导入书源")
            }
        }
        .sheet(isPresented: $showQRImport) {
            QRImportView { code in
                Task { await importFromCode(code) }
            }
        }
        .sheet(isPresented: $showImporter) {
            SourceImportView { message in
                withAnimation(Motion.standard) { toast = message }
                Task {
                    try? await Task.sleep(for: .seconds(3))
                    withAnimation(Motion.standard) { toast = nil }
                }
            }
        }
        .animation(Motion.standard, value: toast)
    }

    private func importFromCode(_ code: String) async {
        do {
            let parsed = try await SourceImportParser.parse(code)
            let existing = Set(sources.map(\.id))
            var imported = 0, skipped = 0
            for source in parsed {
                if existing.contains(source.bookSourceUrl) {
                    skipped += 1
                    continue
                }
                let raw = (try? JSONEncoder().encode(source))
                    .flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
                let report = CompatibilityChecker.check(source)
                context.insert(BookSource(
                    id: source.bookSourceUrl,
                    name: source.bookSourceName,
                    group: source.bookSourceGroup ?? "",
                    type: source.bookSourceType ?? 0,
                    sortOrder: sources.count + imported,
                    rawJSON: raw,
                    compatibility: report.isEmpty ? "full" : "partial",
                    compatibilityReport: report
                        .map { "\($0.field)：\($0.reason)" }
                        .joined(separator: "\n")))
                imported += 1
            }
            try? context.save()
            toast = "已导入 \(imported) 个书源，跳过 \(skipped) 个重复"
        } catch {
            toast = error.localizedDescription
        }
        Task {
            try? await Task.sleep(for: .seconds(3))
            toast = nil
        }
    }

    /// 并发 8 测源：搜索→详情→目录→第一章正文四步全链路。
    private func testAllSources() async {
        testing = true
        defer { testing = false }
        let list = sources
        var usable: [String: Bool] = [:]
        await withTaskGroup(of: (String, String).self) { group in
            var iterator = list.makeIterator()
            func enqueue() {
                guard let source = iterator.next() else { return }
                let raw = source.rawJSON
                let id = source.id
                group.addTask {
                    guard let legado = try? JSONDecoder().decode(
                        LegadoSource.self, from: Data(raw.utf8)) else {
                        return (id, "不可用：书源 JSON 无法解析")
                    }
                    do {
                        let engine = LegadoEngine()
                        let results = try await engine.search(
                            source: legado, keyword: "斗罗大陆", page: 1)
                        guard let first = results.first else {
                            return (id, "不可用：规则未命中，搜索无结果")
                        }
                        let detail = try await engine.bookInfo(
                            source: legado, result: first)
                        let toc = try await engine.tableOfContents(
                            source: legado, bookURL: detail.bookURL)
                        guard let chapter = toc.first else {
                            return (id, "不可用：目录步骤失败，没解析出目录")
                        }
                        let content = try await engine.chapterContent(
                            source: legado, chapter: chapter)
                        return content.isEmpty
                            ? (id, "不可用：正文步骤失败，正文为空")
                            : (id, "可用（\(toc.count) 章）")
                    } catch {
                        return (id, "不可用：\(error.localizedDescription)")
                    }
                }
            }
            for _ in 0..<8 { enqueue() }
            for await (id, result) in group {
                testResults[id] = result
                usable[id] = result.hasPrefix("可用")
                enqueue()
            }
        }
        UserDefaults.standard.set(usable, forKey: "sourceUsable")
        let ok = usable.values.filter { $0 }.count
        let searchOK = testResults.values.filter {
            !$0.contains("搜索无结果") }.count
        let tocOK = testResults.values.filter {
            $0.hasPrefix("可用") || $0.contains("正文步骤") }.count
        toast = "测源完成：\(ok)/\(list.count) 可用"
            + "（搜索\(searchOK) 目录\(tocOK) 正文\(ok)）"
    }

    private func tag(_ text: String, color: Color) -> some View {
        Text(text)
            .font(.caption2.weight(.medium))
            .padding(.horizontal, 7).padding(.vertical, 2)
            .background(color.opacity(0.13), in: Capsule())
            .foregroundStyle(color)
    }
}

/// 书源详情：兼容性报告 + 单源调试入口。
struct SourceDetailView: View {
    let source: BookSource
    @State private var showLogin = false

    private var loginURL: URL? {
        guard let legado = try? JSONDecoder().decode(
            LegadoSource.self, from: Data(source.rawJSON.utf8)),
              let login = legado.loginUrl, !login.isEmpty else { return nil }
        return URLResolver.resolve(login, base: legado.bookSourceUrl)
    }

    var body: some View {
        List {
            Section("基本信息") {
                LabeledContent("名称", value: source.name)
                LabeledContent("地址", value: source.id)
                LabeledContent("分组", value: source.group.isEmpty ? "未分组" : source.group)
                LabeledContent("状态", value: source.enabled ? "已启用" : "已禁用")
            }
            Section("兼容性报告") {
                if source.compatibilityReport.isEmpty {
                    Label("未发现不兼容规则", systemImage: "checkmark.circle")
                        .foregroundStyle(.green)
                } else {
                    ForEach(source.compatibilityReport.split(separator: "\n"), id: \.self) { line in
                        Label(String(line), systemImage: "exclamationmark.triangle")
                            .font(.subheadline)
                            .foregroundStyle(.orange)
                    }
                }
            }
            if let loginURL {
                Section("登录") {
                    Button {
                        showLogin = true
                    } label: {
                        Label("打开登录页", systemImage: "person.crop.circle.badge.checkmark")
                    }
                    Text(CookieStore.cookieHeader(for: source.id) == nil
                         ? "该书源需要登录，登录后 Cookie 保存在本地并自动带上请求"
                         : "已保存登录 Cookie，请求会自动带上")
                        .font(.caption).foregroundStyle(.secondary)
                }
                .sheet(isPresented: $showLogin) {
                    SourceLoginView(source: source, loginURL: loginURL)
                }
            }
            Section("单源调试") {
                NavigationLink {
                    SourceDebugView(source: source)
                } label: {
                    Label("输入关键词逐步调试", systemImage: "stethoscope")
                }
            }
        }
        .navigationTitle(source.name)
        .navigationBarTitleDisplayMode(.inline)
    }
}

/// 书源导入：JSON 文件 / URL / 剪贴板 / 深链（legado://import/booksource?src=）。
struct SourceImportView: View {
    @Environment(\.modelContext) private var context
    @Environment(\.dismiss) private var dismiss
    var onDone: ((String) -> Void)? = nil
    @State private var urlText = ""
    @State private var showFilePicker = false
    @State private var errorMessage: String?

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Button {
                        showFilePicker = true
                    } label: {
                        Label("从 JSON 文件导入", systemImage: "doc.badge.plus")
                    }
                    Button {
                        importFromPasteboard()
                    } label: {
                        Label("从剪贴板导入", systemImage: "doc.on.clipboard")
                    }
                } footer: {
                    Text("支持单个书源对象或书源数组，批量导入会自动分组。墨海不内置、不分发任何书源。")
                }
                Section("从 URL 导入") {
                    TextField("https://…/sources.json", text: $urlText)
                        .keyboardType(.URL)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                    Button("下载并导入") {
                        Task { await importFromURL() }
                    }
                    .disabled(URL(string: urlText) == nil)
                }
                if let errorMessage {
                    Section {
                        Label(errorMessage, systemImage: "exclamationmark.triangle")
                            .foregroundStyle(.orange)
                    }
                }
            }
            .navigationTitle("导入书源")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
            }
            .fileImporter(isPresented: $showFilePicker,
                          allowedContentTypes: [.json, .plainText]) { result in
                switch result {
                case .success(let url):
                    let scoped = url.startAccessingSecurityScopedResource()
                    defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                    if let data = try? Data(contentsOf: url) {
                        importData(data)
                    } else {
                        errorMessage = "文件读取失败"
                    }
                case .failure(let error):
                    errorMessage = error.localizedDescription
                }
            }
        }
    }

    private func importFromPasteboard() {
        guard let text = UIPasteboard.general.string, !text.isEmpty else {
            errorMessage = "剪贴板里没有内容"
            return
        }
        importData(Data(text.utf8))
    }

    private func importFromURL() async {
        guard let url = URL(string: urlText) else { return }
        do {
            let (data, _) = try await URLSession.shared.data(from: url)
            importData(data)
        } catch {
            errorMessage = "下载失败：\(error.localizedDescription)"
        }
    }

    /// 解析并落库：逐条解析，单条失败跳过计数，不整批失败；
    /// rawJSON 存原始条目，未建模字段不丢。
    private func importData(_ data: Data) {
        guard let object = try? JSONSerialization.jsonObject(with: data) else {
            errorMessage = "不是有效的 Legado 书源 JSON"
            return
        }
        let items: [Any] = (object as? [Any]) ?? [object]
        var imported = 0
        var skipped = 0
        var seen = Set<String>()
        for item in items {
            guard let itemData = try? JSONSerialization.data(withJSONObject: item),
                  let source = try? JSONDecoder().decode(
                      LegadoSource.self, from: itemData),
                  !source.bookSourceUrl.isEmpty else {
                skipped += 1
                continue
            }
            if seen.contains(source.bookSourceUrl) { skipped += 1; continue }
            seen.insert(source.bookSourceUrl)
            let raw = String(data: itemData, encoding: .utf8) ?? "{}"
            let issues = CompatibilityChecker.check(source)
            let existingId = source.bookSourceUrl
            let existing = (try? context.fetch(FetchDescriptor<BookSource>(
                predicate: #Predicate { $0.id == existingId })))?.first
            if let existing {
                existing.name = source.bookSourceName
                existing.group = source.bookSourceGroup ?? ""
                existing.type = source.bookSourceType ?? 0
                existing.rawJSON = raw
                existing.compatibility = issues.isEmpty ? "full" : "partial"
                existing.compatibilityReport = issues
                    .map { "\($0.field)：\($0.reason)" }
                    .joined(separator: "\n")
            } else {
                context.insert(BookSource(
                    id: source.bookSourceUrl,
                    name: source.bookSourceName,
                    group: source.bookSourceGroup ?? "",
                    type: source.bookSourceType ?? 0,
                    enabled: source.enabled ?? true,
                    rawJSON: raw,
                    compatibility: issues.isEmpty ? "full" : "partial",
                    compatibilityReport: issues
                        .map { "\($0.field)：\($0.reason)" }
                        .joined(separator: "\n")))
            }
            imported += 1
        }
        try? context.save()
        onDone?(skipped > 0
                ? "导入 \(imported) 条，跳过 \(skipped) 条"
                : "已导入 \(imported) 个书源")
        dismiss()
    }
}
