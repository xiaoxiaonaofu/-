import SwiftUI
import SwiftData
import UIKit
import UniformTypeIdentifiers
import Network

struct SourceManagerView: View {
    @Environment(\.modelContext) private var context
    @Query(sort: \BookSource.sortOrder) private var sources: [BookSource]
    @State private var showImporter = false
    @State private var showQRImport = false
    @State private var toast: String?
    @State private var testResults: [String: String] = [:]
    @State private var testing = false
    @State private var qrImporting = false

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
            if qrImporting {
                HStack(spacing: 10) {
                    ProgressView()
                    Text("扫码导入中…").font(.subheadline)
                }
                .padding(14)
                .glassSurface(cornerRadius: 20)
                .padding(.bottom, 16)
            } else if let toast {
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
        qrImporting = true
        defer { qrImporting = false }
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
            toast = "导入 \(imported) / 更新 0 / 跳过 \(skipped)"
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

/// 导入页按钮按压态：按下缩小+变淡，松手回弹。
struct ImportPressStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.97 : 1)
            .opacity(configuration.isPressed ? 0.6 : 1)
            .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
    }
}

/// 书源导入：JSON 文件 / URL / 剪贴板。四阶段进度（下载→解析→写入→完成），
/// 可取消，失败分类+重试。解析在后台，写入分批让出主线程。
struct SourceImportView: View {
    @Environment(\.modelContext) private var context
    @Environment(\.dismiss) private var dismiss
    var onDone: ((String) -> Void)? = nil
    @State private var urlText = ""
    @State private var showFilePicker = false
    @State private var phase: Phase = .idle
    @State private var importTask: Task<Void, Never>?
    @State private var lastURL: String?
    @State private var lastData: Data?
    @State private var cellularWarning = false
    @State private var lastProgressAt = Date.now
    @State private var stalledHint = false
    @State private var lastTotalProgress: Double = 0

    enum Phase: Equatable {
        case idle
        case downloading(received: Int64, total: Int64)
        case parsing
        case writing(done: Int, total: Int)
        case done(String)
        case failed(String)
        var busy: Bool {
            switch self {
            case .downloading, .parsing, .writing: return true
            default: return false
            }
        }
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Button {
                        showFilePicker = true
                    } label: {
                        Label("从 JSON 文件导入", systemImage: "doc.badge.plus")
                    }
                    .buttonStyle(ImportPressStyle())
                    .disabled(phase.busy)
                    Button {
                        importFromPasteboard()
                    } label: {
                        Label("从剪贴板导入", systemImage: "doc.on.clipboard")
                    }
                    .buttonStyle(ImportPressStyle())
                    .disabled(phase.busy)
                } footer: {
                    Text("支持单个书源对象或书源数组，批量导入会自动分组。墨海不内置、不分发任何书源。")
                }
                Section("从 URL 导入") {
                    TextField("https://…/sources.json", text: $urlText)
                        .keyboardType(.URL)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                    Button("下载并导入") {
                        startURLImport()
                    }
                    .buttonStyle(ImportPressStyle())
                    .disabled(URL(string: urlText) == nil || phase.busy)
                    if cellularWarning {
                        Label("当前是蜂窝网络，大包可能耗流量",
                              systemImage: "antenna.radiowaves.left.and.right")
                            .font(.caption).foregroundStyle(.orange)
                    }
                }
                if phase != .idle {
                    Section("进度") {
                        progressRow
                    }
                }
            }
            .navigationTitle("导入书源")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(phase.busy ? "取消导入" : "取消") {
                        if phase.busy {
                            importTask?.cancel()
                            phase = .failed("已取消")
                        } else {
                            dismiss()
                        }
                    }
                }
            }
            .fileImporter(isPresented: $showFilePicker,
                          allowedContentTypes: [.json, .plainText]) { result in
                switch result {
                case .success(let url):
                    let scoped = url.startAccessingSecurityScopedResource()
                    defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                    if let data = try? Data(contentsOf: url) {
                        startDataImport(data)
                    } else {
                        phase = .failed("文件读取失败")
                    }
                case .failure(let error):
                    phase = .failed(error.localizedDescription)
                }
            }
            .onAppear { checkCellular() }
            .interactiveDismissDisabled(phase.busy)
            .onChange(of: phase) { _, _ in
                lastProgressAt = .now
                stalledHint = false
                if phase.busy || isDonePhase {
                    lastTotalProgress = max(lastTotalProgress, computedTotalProgress)
                }
            }
            .task {
                while !Task.isCancelled {
                    try? await Task.sleep(for: .seconds(5))
                    if phase.busy,
                       Date.now.timeIntervalSince(lastProgressAt) > 15 {
                        stalledHint = true
                    }
                }
            }
        }
    }

    private var isDonePhase: Bool {
        if case .done = phase { return true }
        return false
    }

    /// 总进度加权：下载 0–0.60 / 解析 0.60–0.75 / 写入 0.75–1.00，单调不回退。
    private var computedTotalProgress: Double {
        switch phase {
        case .idle: return 0
        case .downloading(let received, let total):
            if total > 0 {
                return 0.60 * min(1, Double(received) / Double(total))
            }
            // 拿不到总长度：按 0.5 封顶缓动
            let mb = Double(received) / 1_048_576
            return 0.5 * (mb / (mb + 5))
        case .parsing: return 0.62
        case .writing(let done, let total):
            return 0.75 + 0.25 * Double(done) / Double(max(total, 1))
        case .done: return 1
        case .failed: return lastTotalProgress
        }
    }

    private var totalProgress: Double {
        max(lastTotalProgress, computedTotalProgress)
    }

    private var progressDetailText: String {
        let pct = Int((totalProgress * 100).rounded())
        switch phase {
        case .idle: return ""
        case .downloading(let received, let total):
            let detail = total > 0
                ? "下载 \(byteText(received)) / \(byteText(total))"
                : "下载 \(byteText(received))"
            return "总 \(pct)% · \(detail)\(stalledHint ? " · 网络较慢，仍在等待…" : "")"
        case .parsing:
            return "总 \(pct)% · 正在解析…"
        case .writing(let done, let total):
            return "总 \(pct)% · 写入 \(done)/\(total)"
        case .done(let message):
            return "总 100% · \(message)"
        case .failed(let message):
            return "总 \(pct)% · \(message)"
        }
    }

    /// 单行固定布局：文字行 + 进度条行，高度恒定，原位刷新不跳动。
    @ViewBuilder
    private var progressRow: some View {
        if phase != .idle {
            VStack(alignment: .leading, spacing: 8) {
                Text(progressDetailText)
                    .font(.subheadline)
                    .monospacedDigit()
                    .contentTransition(.numericText())
                    .lineLimit(2)
                    .frame(height: 40, alignment: .topLeading)
                    .foregroundStyle(progressTextColor)
                HStack(spacing: 12) {
                    ProgressView(value: totalProgress)
                        .tint(progressBarColor)
                    if phase.busy {
                        Button("取消") {
                            importTask?.cancel()
                            phase = .failed("已取消")
                        }
                        .buttonStyle(ImportPressStyle())
                        .frame(width: 56)
                    } else if case .failed = phase, lastURL != nil || lastData != nil {
                        Button("重试") {
                            lastTotalProgress = 0
                            if let lastURL {
                                urlText = lastURL
                                startURLImport()
                            } else if let lastData {
                                startDataImport(lastData)
                            }
                        }
                        .buttonStyle(ImportPressStyle())
                        .frame(width: 56)
                    } else {
                        Color.clear.frame(width: 56, height: 1)
                    }
                }
                .frame(height: 28)
            }
            .animation(.easeInOut(duration: 0.2), value: totalProgress)
        }
    }

    private var progressBarColor: Color {
        switch phase {
        case .done: return .green
        case .failed: return .red
        default: return .accentColor
        }
    }

    private var progressTextColor: Color {
        switch phase {
        case .done: return .green
        case .failed: return .red
        default: return .primary
        }
    }

    private func byteText(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    private func checkCellular() {
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { path in
            let cellular = path.usesInterfaceType(.cellular)
                && !path.usesInterfaceType(.wifi)
            DispatchQueue.main.async { cellularWarning = cellular }
            monitor.cancel()
        }
        monitor.start(queue: DispatchQueue(label: "mohai.path"))
    }

    private func importFromPasteboard() {
        guard let text = UIPasteboard.general.string, !text.isEmpty else {
            phase = .failed("剪贴板里没有内容")
            return
        }
        startDataImport(Data(text.utf8))
    }

    private func startURLImport() {
        let link = urlText.trimmingCharacters(in: .whitespaces)
        guard URL(string: link) != nil else { return }
        lastURL = link
        lastData = nil
        lastTotalProgress = 0
        phase = .downloading(received: 0, total: 0)
        importTask?.cancel()
        importTask = Task { @MainActor in
            do {
                let data = try await SourceImportParser.downloadData(link) { received, total in
                    Task { @MainActor in
                        if case .downloading = phase {
                            phase = .downloading(received: received, total: total)
                        }
                    }
                }
                try Task.checkCancellation()
                await parseAndWrite(data)
            } catch is CancellationError {
                phase = .failed("已取消")
            } catch let error as SourceImportParser.ImportError {
                phase = .failed("网络失败：\(error.localizedDescription)")
            } catch let error as URLError where error.code == .timedOut {
                phase = .failed("超时失败：30 秒无响应，检查网络后重试")
            } catch {
                phase = .failed("网络失败：\(error.localizedDescription)")
            }
        }
    }

    private func startDataImport(_ data: Data) {
        lastData = data
        lastURL = nil
        lastTotalProgress = 0
        importTask?.cancel()
        importTask = Task { @MainActor in
            await parseAndWrite(data)
        }
    }

    @MainActor
    private func parseAndWrite(_ data: Data) async {
        phase = .parsing
        let outcome: SourceImportParser.ParseOutcome
        do {
            outcome = try await Task.detached(priority: .userInitiated) {
                try SourceImportParser.parseData(data)
            }.value
            try Task.checkCancellation()
        } catch is CancellationError {
            phase = .failed("已取消")
            return
        } catch {
            phase = .failed("格式失败：不是有效的 Legado 书源 JSON")
            return
        }
        // 去重：已有书源一次 fetch 成字典，不再逐条查库
        let existing = (try? context.fetch(FetchDescriptor<BookSource>())) ?? []
        var byId: [String: BookSource] = [:]
        for source in existing { byId[source.id] = source }
        var nextSort = (existing.map(\.sortOrder).max() ?? -1) + 1
        var imported = 0
        var updated = 0
        phase = .writing(done: 0, total: outcome.items.count)
        for (index, item) in outcome.items.enumerated() {
            if Task.isCancelled {
                try? context.save()
                phase = .failed("已取消（已写入 \(imported) 条）")
                return
            }
            let source = item.source
            let issues = CompatibilityChecker.check(source)
            let report = issues.map { "\($0.field)：\($0.reason)" }
                .joined(separator: "\n")
            if let old = byId[source.bookSourceUrl] {
                old.name = source.bookSourceName
                old.group = source.bookSourceGroup ?? ""
                old.type = source.bookSourceType ?? 0
                old.rawJSON = item.raw
                old.compatibility = issues.isEmpty ? "full" : "partial"
                old.compatibilityReport = report
                updated += 1
            } else {
                let created = BookSource(
                    id: source.bookSourceUrl,
                    name: source.bookSourceName,
                    group: source.bookSourceGroup ?? "",
                    type: source.bookSourceType ?? 0,
                    enabled: source.enabled ?? true,
                    sortOrder: nextSort,
                    rawJSON: item.raw,
                    compatibility: issues.isEmpty ? "full" : "partial",
                    compatibilityReport: report)
                nextSort += 1
                context.insert(created)
                byId[source.bookSourceUrl] = created
            }
            imported += 1
            if imported % 200 == 0 {
                try? context.save()
                phase = .writing(done: imported, total: outcome.items.count)
                await Task.yield()
            }
            _ = index
        }
        try? context.save()
        let skippedTotal = outcome.duplicates + outcome.skipped
        let message = "导入 \(imported - updated) / 更新 \(updated) / 跳过 \(skippedTotal)"
        phase = .done(message)
        onDone?(message)
    }
}
