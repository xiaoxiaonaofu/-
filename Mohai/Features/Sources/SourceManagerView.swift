import SwiftUI
import SwiftData
import UIKit
import UniformTypeIdentifiers

struct SourceManagerView: View {
    @Environment(\.modelContext) private var context
    @Query(sort: \BookSource.sortOrder) private var sources: [BookSource]
    @State private var showImporter = false
    @State private var toast: String?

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
                                HStack(spacing: 6) {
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
            ToolbarItem(placement: .topBarTrailing) { EditButton() }
            ToolbarItem(placement: .topBarTrailing) {
                Button { showImporter = true } label: {
                    Image(systemName: "plus")
                }
                .accessibilityLabel("导入书源")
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
    @State private var debugKeyword = ""
    @State private var debugOutput: [(step: String, raw: String)] = []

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
            Section("单源调试") {
                HStack {
                    TextField("输入关键词", text: $debugKeyword)
                    Button("调试") {
                        Task {
                            let engine = StubSourceEngine()
                            let legado = (try? JSONDecoder().decode(
                                LegadoSource.self,
                                from: Data(source.rawJSON.utf8)))
                                ?? LegadoSource(bookSourceUrl: source.id,
                                                bookSourceName: source.name)
                            debugOutput = await engine.debug(source: legado,
                                                             keyword: debugKeyword)
                        }
                    }
                    .disabled(debugKeyword.isEmpty)
                }
                ForEach(debugOutput, id: \.step) { item in
                    VStack(alignment: .leading, spacing: 4) {
                        Text(item.step).font(.caption.weight(.semibold))
                        Text(item.raw).font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                    }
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

    /// 解析并落库：兼容性检查在导入时完成，部分兼容的源会带报告。
    private func importData(_ data: Data) {
        let decoder = JSONDecoder()
        let list: [LegadoSource]
        if let array = try? decoder.decode([LegadoSource].self, from: data) {
            list = array
        } else if let single = try? decoder.decode(LegadoSource.self, from: data) {
            list = [single]
        } else {
            errorMessage = "不是有效的 Legado 书源 JSON"
            return
        }
        var imported = 0
        for item in list {
            let issues = CompatibilityChecker.check(item)
            let raw = (try? JSONEncoder().encode(item))
                .flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
            let source = BookSource(
                id: item.bookSourceUrl,
                name: item.bookSourceName,
                group: item.bookSourceGroup ?? "",
                type: item.bookSourceType ?? 0,
                enabled: item.enabled ?? true,
                rawJSON: raw,
                compatibility: issues.isEmpty ? "full" : "partial",
                compatibilityReport: issues
                    .map { "\($0.field)：\($0.reason)" }
                    .joined(separator: "\n")
            )
            context.insert(source)
            imported += 1
        }
        try? context.save()
        onDone?("已导入 \(imported) 个书源")
        dismiss()
    }
}
