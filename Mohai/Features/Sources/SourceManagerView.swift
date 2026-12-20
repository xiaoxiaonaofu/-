import SwiftUI
import SwiftData
import UIKit
import UniformTypeIdentifiers
import Network

/// 测速等级：五档 + 未测。
enum SourceGrade: String, CaseIterable {
    case swift, good, fair, slow, dead, untested
    var label: String {
        switch self {
        case .swift: return "极速"
        case .good: return "良好"
        case .fair: return "一般"
        case .slow: return "慢速"
        case .dead: return "失效"
        case .untested: return "未测"
        }
    }
    var color: Color {
        switch self {
        case .swift: return .green
        case .good: return .teal
        case .fair: return .orange
        case .slow: return .red
        case .dead: return .gray
        case .untested: return .secondary
        }
    }
    var rank: Int {
        switch self {
        case .swift: return 0
        case .good: return 1
        case .fair: return 2
        case .slow: return 3
        case .untested: return 4
        case .dead: return 5
        }
    }
    /// B35：全链路（搜索→详情→目录→正文）延迟分档，
    /// 旧 1.5/3/6 秒是单请求口径，全链路下几乎全判慢速。
    static func from(latencyMs: Int) -> SourceGrade {
        switch latencyMs {
        case ..<4000: return .swift
        case ..<8000: return .good
        case ..<15000: return .fair
        default: return .slow
        }
    }
}

struct SourceManagerView: View {
    @Environment(\.modelContext) private var context
    @Query(sort: \BookSource.sortOrder) private var sources: [BookSource]
    @State private var showImporter = false
    @State private var showQRImport = false
    @State private var toast: String?
    @State private var testResults: [String: String] = [:]
    @State private var testing = false
    @State private var searchText = ""
    @State private var gradeFilter: SourceGrade?
    @State private var selecting = false
    @State private var selection: Set<String> = []
    @State private var qrImporting = false
    @State private var confirmDelete: String?
    @State private var testTask: Task<Void, Never>?

    private var displayed: [BookSource] {
        sources.filter { source in
            if let gradeFilter, source.grade != gradeFilter.rawValue {
                return false
            }
            if !searchText.isEmpty,
               !source.name.localizedCaseInsensitiveContains(searchText),
               !source.id.localizedCaseInsensitiveContains(searchText),
               !source.group.localizedCaseInsensitiveContains(searchText) {
                return false
            }
            return true
        }.sorted {
            let l = SourceGrade(rawValue: $0.grade)?.rank ?? 4
            let r = SourceGrade(rawValue: $1.grade)?.rank ?? 4
            if l != r { return l < r }
            if $0.latencyMs != $1.latencyMs {
                return $0.latencyMs < $1.latencyMs
            }
            return $0.sortOrder < $1.sortOrder
        }
    }

    var body: some View {
        ZStack(alignment: .bottom) {
            VStack(spacing: 0) {
                filterChips
                List {
                    ForEach(displayed) { source in
                        HStack(spacing: 10) {
                            if selecting {
                                Image(systemName: selection.contains(source.id)
                                      ? "checkmark.circle.fill" : "circle")
                                    .foregroundStyle(selection.contains(source.id)
                                                     ? Color.accentColor : .secondary)
                                    .onTapGesture { toggleSelect(source.id) }
                            }
                            NavigationLink {
                                SourceDetailView(source: source)
                            } label: {
                                sourceRow(source)
                            }
                        }
                    }
                    .onDelete { offsets in
                        offsets.map { displayed[$0] }
                            .forEach { context.delete($0) }
                        try? context.save()
                    }
                }
                .searchable(text: $searchText, prompt: "搜名称/地址/分组")
                if selecting { selectionBar }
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
                Menu {
                    if testing {
                        Button("停止测速", role: .destructive) {
                            testTask?.cancel()
                        }
                    } else {
                        Button("一键测速评优") {
                            testTask = Task { await testSources(displayed) }
                        }
                        .disabled(displayed.isEmpty)
                    }
                    Button(selecting ? "退出多选" : "多选") {
                        selecting.toggle()
                        if !selecting { selection.removeAll() }
                    }
                    Divider()
                    Button("删除全部失效源", role: .destructive) {
                        confirmDelete = "dead"
                    }
                    Button("删除全部未测试源", role: .destructive) {
                        confirmDelete = "untested"
                    }
                    Button("删除当前筛选（\(displayed.count)）", role: .destructive) {
                        confirmDelete = "filtered"
                    }
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
            }
            ToolbarItem(placement: .topBarTrailing) {
                Button { showQRImport = true } label: {
                    Image(systemName: "qrcode.viewfinder")
                }
                .accessibilityLabel("扫码导入")
            }
            ToolbarItem(placement: .topBarTrailing) {
                Button { showImporter = true } label: {
                    Image(systemName: "plus")
                }
                .accessibilityLabel("导入书源")
            }
        }
        .confirmationDialog("确认删除？", isPresented: Binding(
            get: { confirmDelete != nil },
            set: { if !$0 { confirmDelete = nil } }),
                            titleVisibility: .visible) {
            Button("删除 \(confirmDeleteCount) 个书源", role: .destructive) {
                performConfirmDelete()
            }
            Button("取消", role: .cancel) { confirmDelete = nil }
        } message: {
            Text("删除后不可恢复，书架里引用这些书源的书将无法更新目录。")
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

    private var filterChips: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                chip(nil, label: "全部 \(sources.count)")
                ForEach(SourceGrade.allCases, id: \.self) { grade in
                    chip(grade, label: "\(grade.label) \(sources.filter { $0.grade == grade.rawValue }.count)")
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
        }
    }

    private func chip(_ grade: SourceGrade?, label: String) -> some View {
        Button(label) { gradeFilter = grade }
            .font(.caption.weight(.medium))
            .padding(.horizontal, 12).padding(.vertical, 6)
            .background(gradeFilter == grade
                        ? Color.accentColor.opacity(0.2)
                        : Color.secondary.opacity(0.12),
                        in: Capsule())
            .foregroundStyle(gradeFilter == grade ? Color.accentColor : .primary)
    }

    private var selectionBar: some View {
        HStack(spacing: 16) {
            Button("全选") { selection = Set(displayed.map(\.id)) }
            Button("反选") {
                let all = Set(displayed.map(\.id))
                selection = all.subtracting(selection)
            }
            Spacer()
            Text("已选 \(selection.count)").foregroundStyle(.secondary)
            Button("启用") {
                displayed.filter { selection.contains($0.id) }
                    .forEach { $0.enabled = true }
                try? context.save(); toast = "已启用 \(selection.count) 个书源"
            }.disabled(selection.isEmpty)
            Button("禁用") {
                displayed.filter { selection.contains($0.id) }
                    .forEach { $0.enabled = false }
                try? context.save(); toast = "已禁用 \(selection.count) 个书源"
            }.disabled(selection.isEmpty)
            if testing {
                Button("停止测速", role: .destructive) {
                    testTask?.cancel()
                }
            } else {
                Button("测速") {
                    let targets = displayed.filter {
                        selection.contains($0.id)
                    }
                    testTask = Task { await testSources(targets) }
                }
                .disabled(selection.isEmpty)
            }
            // B23：多选删除先确认（旧版点即删，无确认无数量）
            Button("删除", role: .destructive) {
                confirmDelete = "selected"
            }
            .disabled(selection.isEmpty)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .glassSurface(cornerRadius: 0)
    }

    private func toggleSelect(_ id: String) {
        if selection.contains(id) { selection.remove(id) }
        else { selection.insert(id) }
    }

    private var confirmDeleteCount: Int {
        switch confirmDelete {
        case "dead": return sources.filter { $0.grade == "dead" }.count
        case "untested": return sources.filter { $0.grade == "untested" }.count
        case "selected":
            return displayed.filter { selection.contains($0.id) }.count
        default: return displayed.count
        }
    }

    private func performConfirmDelete() {
        let targets: [BookSource]
        switch confirmDelete {
        case "dead":
            targets = sources.filter { $0.grade == "dead" }
        case "untested":
            targets = sources.filter { $0.grade == "untested" }
        case "selected":
            targets = displayed.filter { selection.contains($0.id) }
        default:
            targets = displayed
        }
        targets.forEach { context.delete($0) }
        try? context.save()
        if confirmDelete == "selected" { selection.removeAll() }
        toast = "已删除 \(targets.count) 个书源"
        confirmDelete = nil
    }

    private func sourceRow(_ source: BookSource) -> some View {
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
                    gradeCapsule(source)
                    if !source.group.isEmpty {
                        tag(source.group, color: .secondary)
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

    private func gradeCapsule(_ source: BookSource) -> some View {
        let grade = SourceGrade(rawValue: source.grade) ?? .untested
        let text = grade == .untested
            ? grade.label
            : "\(grade.label) \(source.latencyMs)ms"
        return tag(text, color: grade.color)
    }

    private func importFromCode(_ code: String) async {
        qrImporting = true
        defer { qrImporting = false }
        do {
            let parsed = try await SourceImportParser.parse(code)
            // B40：兼容性检查后台算好，主线程只落库
            let reports = await Task.detached(priority: .userInitiated) {
                parsed.map { source -> (String, String) in
                    let issues = CompatibilityChecker.check(source)
                    return (issues.isEmpty ? "full" : "partial",
                            issues.map { "\($0.field)：\($0.reason)" }
                                .joined(separator: "\n"))
                }
            }.value
            let existing = Set(sources.map(\.id))
            var imported = 0, skipped = 0
            for (source, report) in zip(parsed, reports) {
                if existing.contains(source.bookSourceUrl) {
                    skipped += 1
                    continue
                }
                let raw = (try? JSONEncoder().encode(source))
                    .flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
                context.insert(BookSource(
                    id: source.bookSourceUrl,
                    name: source.bookSourceName,
                    group: source.bookSourceGroup ?? "",
                    type: source.bookSourceType ?? 0,
                    sortOrder: sources.count + imported,
                    rawJSON: raw,
                    compatibility: report.0,
                    compatibilityReport: report.1))
                imported += 1
                if imported % 200 == 0 {
                    try? context.save()
                    await Task.yield()
                }
            }
            try? context.save()
            toast = "导入 \(imported) / 更新 0 / 跳过 \(skipped)"
        } catch {
            toast = "导入失败：\(error.localizedDescription)"
        }
        Task {
            try? await Task.sleep(for: .seconds(3))
            toast = nil
        }
    }

    struct TestOutcome: Sendable {
        let id: String
        let latencyMs: Int
        let failStage: String
        let message: String
    }

    /// 测速评优：四步全链路，并发 6，结果持久化 grade/latency/failStage。
    /// B35：可停止——取消后不再入队新源，在跑的取消网络请求，
    /// 已完成的结果保留，未测的保持原等级（不误判失效）。
    private func testSources(_ list: [BookSource]) async {
        guard !list.isEmpty else { return }
        testing = true
        defer { testing = false; testTask = nil }
        let byId = Dictionary(uniqueKeysWithValues: list.map { ($0.id, $0) })
        var done = 0
        await withTaskGroup(of: TestOutcome.self) { group in
            var iterator = list.makeIterator()
            func enqueue() {
                guard !Task.isCancelled,
                      let source = iterator.next() else { return }
                let raw = source.rawJSON
                let id = source.id
                group.addTask {
                    let t0 = Date.now
                    func outcome(_ stage: String, _ message: String) -> TestOutcome {
                        TestOutcome(id: id,
                                    latencyMs: Int(Date.now.timeIntervalSince(t0) * 1000),
                                    failStage: stage, message: message)
                    }
                    guard let legado = try? JSONDecoder().decode(
                        LegadoSource.self, from: Data(raw.utf8)) else {
                        return outcome("parse", "不可用：书源 JSON 无法解析")
                    }
                    let engine = LegadoEngine()
                    do {
                        let results = try await engine.search(
                            source: legado, keyword: "斗罗大陆", page: 1)
                        guard let first = results.first else {
                            return outcome("search", "不可用：搜索无结果")
                        }
                        let detail: SearchResult
                        do {
                            detail = try await engine.bookInfo(
                                source: legado, result: first)
                        } catch {
                            return outcome("detail", "不可用：详情失败 \(error.localizedDescription)")
                        }
                        let toc: [ChapterInfo]
                        do {
                            toc = try await engine.tableOfContents(
                                source: legado, bookURL: detail.bookURL)
                        } catch {
                            return outcome("toc", "不可用：目录失败 \(error.localizedDescription)")
                        }
                        guard let chapter = toc.first else {
                            return outcome("toc", "不可用：目录为空")
                        }
                        let content: String
                        do {
                            content = try await engine.chapterContent(
                                source: legado, chapter: chapter)
                        } catch {
                            return outcome("content", "不可用：正文失败 \(error.localizedDescription)")
                        }
                        return content.isEmpty
                            ? outcome("content", "不可用：正文为空")
                            : outcome("", "可用（\(toc.count) 章）")
                    } catch {
                        return outcome("search", "不可用：\(error.localizedDescription)")
                    }
                }
            }
            for _ in 0..<6 { enqueue() }
            for await result in group {
                if Task.isCancelled {
                    group.cancelAll()
                    break
                }
                testResults[result.id] = result.message
                if let source = byId[result.id] {
                    source.lastTestAt = .now
                    source.latencyMs = result.latencyMs
                    source.failStage = result.failStage
                    source.grade = result.failStage.isEmpty
                        ? SourceGrade.from(latencyMs: result.latencyMs).rawValue
                        : SourceGrade.dead.rawValue
                }
                done += 1
                if done % 50 == 0 { try? context.save() }
                toast = "测速中 \(done)/\(list.count)"
                enqueue()
            }
        }
        try? context.save()
        if Task.isCancelled {
            toast = "测速已停止：已测 \(done)/\(list.count)，未测的保持原等级"
        } else {
            let ok = list.filter { $0.grade != "dead" }.count
            toast = "测速完成：\(ok)/\(list.count) 可用，已按等级排序"
        }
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
                        if stalledHint, phase.busy {
                            Label("15 秒无进度，网络可能很慢，可继续等或取消重试",
                                  systemImage: "clock.badge.exclamationmark")
                                .font(.caption).foregroundStyle(.orange)
                        }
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
            // B40：兼容性已在 parseData 后台算好，这里只落库
            let report = item.compatibilityReport
            if let old = byId[source.bookSourceUrl] {
                old.name = source.bookSourceName
                old.group = source.bookSourceGroup ?? ""
                old.type = source.bookSourceType ?? 0
                old.rawJSON = item.raw
                old.compatibility = item.compatibility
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
                    compatibility: item.compatibility,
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
