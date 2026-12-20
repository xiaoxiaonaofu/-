import SwiftUI
import SwiftData
import UniformTypeIdentifiers

/// 数据搬运：Legado ZIP 导入/导出、WebDAV 备份恢复、迁移检查。
struct MigrationView: View {
    @Environment(\.modelContext) private var context
    @State private var showImporter = false
    @State private var preview: DataMigration.Preview?
    @State private var strategy: DataMigration.Strategy = .merge
    @State private var report: DataMigration.Report?
    @State private var message = ""
    @State private var exportURL: URL?
    @State private var webdav = WebDAVConfig.load()
    @State private var webdavPassword = WebDAVConfig.load().password
    @State private var backups: [WebDAVFile] = []
    @State private var busy = false
    @State private var restoreTarget: WebDAVFile?

    var body: some View {
        List {
            Section("Legado 备份") {
                Button("导入 Legado ZIP 备份") { showImporter = true }
                Button("导出完整备份 ZIP") { makeExport() }
                if let exportURL {
                    ShareLink(item: exportURL) {
                        Label("分享 / 保存备份文件", systemImage: "square.and.arrow.up")
                    }
                }
                if !message.isEmpty {
                    Text(message).font(.caption).foregroundStyle(.secondary)
                }
            }
            Section("迁移检查") {
                NavigationLink {
                    MigrationCheckView()
                } label: {
                    Label("迁移检查", systemImage: "checklist")
                }
            }
            Section("WebDAV") {
                TextField("地址，如 https://dav.example.com/dav/mohai/",
                          text: $webdav.address)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                TextField("账号", text: $webdav.username)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                SecureField("密码", text: $webdavPassword)
                Toggle("每天自动备份", isOn: $webdav.autoDaily)
                Button("保存配置") {
                    webdav.save()
                    webdav.password = webdavPassword
                    message = "WebDAV 配置已保存（密码存钥匙串）"
                }
                Button("立即备份到 WebDAV") {
                    Task { await backupToWebDAV() }
                }
                .disabled(busy || webdav.address.isEmpty)
                Button("查看历史版本") {
                    Task { await loadBackups() }
                }
                .disabled(busy || webdav.address.isEmpty)
                if let last = WebDAVClient(config: webdav).lastBackupAt {
                    Text("上次备份：\(last.formatted(date: .abbreviated, time: .shortened))")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            if !backups.isEmpty {
                Section("历史版本（新到旧）") {
                    ForEach(backups) { file in
                        Button {
                            restoreTarget = file
                        } label: {
                            HStack {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(file.name).foregroundStyle(.primary)
                                    Text(file.modified?.formatted(
                                        date: .abbreviated, time: .shortened) ?? "")
                                        .font(.caption).foregroundStyle(.secondary)
                                }
                                Spacer()
                                Text(ByteCountFormatter.string(
                                    fromByteCount: Int64(file.size),
                                    countStyle: .file))
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                }
            }
        }
        .navigationTitle("数据搬运")
        .navigationBarTitleDisplayMode(.inline)
        .fileImporter(isPresented: $showImporter,
                      allowedContentTypes: [.zip]) { result in
            if case .success(let url) = result { loadPreview(url) }
        }
        .sheet(item: Binding(
            get: { preview.map { PreviewBox(preview: $0) } },
            set: { if $0 == nil { preview = nil } })) { box in
            previewSheet(box.preview)
        }
        .confirmationDialog("恢复这份备份？",
                            isPresented: Binding(
                                get: { restoreTarget != nil },
                                set: { if !$0 { restoreTarget = nil } }),
                            titleVisibility: .visible) {
            Button("合并恢复（保留现有，进度取新）") {
                if let file = restoreTarget {
                    Task { await restore(file, strategy: .merge) }
                }
            }
            Button("覆盖恢复（清空现有再导入）", role: .destructive) {
                if let file = restoreTarget {
                    Task { await restore(file, strategy: .overwrite) }
                }
            }
            Button("取消", role: .cancel) { restoreTarget = nil }
        } message: {
            Text(restoreTarget?.name ?? "")
        }
        .alert("导入完成", isPresented: Binding(
            get: { report != nil },
            set: { if !$0 { report = nil } })) {
            Button("好") { report = nil }
        } message: {
            if let report {
                Text("书源 \(report.sourcesImported) 个，书籍 \(report.booksImported) 本，章节 \(report.chaptersImported)，阅读记录 \(report.recordsImported)，替换规则 \(report.rulesImported)，跳过 \(report.skipped) 项。")
            }
        }
    }

    private struct PreviewBox: Identifiable {
        var id = UUID()
        var preview: DataMigration.Preview
    }

    private func previewSheet(_ preview: DataMigration.Preview) -> some View {
        NavigationStack {
            List {
                Section("将导入") {
                    LabeledContent("书源", value: "\(preview.sources.count) 个")
                    LabeledContent("书籍", value: "\(preview.books.count) 本")
                    LabeledContent("阅读记录", value: "\(preview.records.count) 条")
                    LabeledContent("替换规则", value: "\(preview.rules.count) 条")
                }
                Section("导入方式") {
                    Picker("导入方式", selection: $strategy) {
                        ForEach(DataMigration.Strategy.allCases, id: \.self) {
                            Text($0.rawValue).tag($0)
                        }
                    }
                    .pickerStyle(.segmented)
                    Text(strategy == .merge
                         ? "与现有数据合并，阅读进度以最后阅读新的一边为准。"
                         : "清空现有书源/书架/规则后再导入。")
                        .font(.caption).foregroundStyle(.secondary)
                }
                if !preview.failures.isEmpty {
                    Section("映射失败（将跳过）") {
                        ForEach(preview.failures, id: \.self) {
                            Text($0).font(.caption).foregroundStyle(.orange)
                        }
                    }
                }
                Section {
                    Button("跳过失败项，继续导入") {
                        // B33：apply 内每 200 项 yield，不冻 UI
                        Task { @MainActor in
                            report = await DataMigration.apply(
                                preview, strategy: strategy, context: context)
                            self.preview = nil
                        }
                    }
                    .font(.headline)
                }
            }
            .navigationTitle("导入预览")
            .navigationBarTitleDisplayMode(.inline)
        }
        .presentationDetents([.medium, .large])
    }

    private func loadPreview(_ url: URL) {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        do {
            preview = try DataMigration.parseBackup(Data(contentsOf: url))
        } catch {
            message = "解析失败：\(error.localizedDescription)"
        }
    }

    private func makeExport() {
        let data = DataMigration.exportBackup(context: context)
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("mohai-backup-\(formatter.string(from: .now)).zip")
        do {
            try data.write(to: url)
            exportURL = url
            message = "备份已生成（\(ByteCountFormatter.string(fromByteCount: Int64(data.count), countStyle: .file))），结构与 Legado 一致，可搬回安卓。"
        } catch {
            message = "导出失败：\(error.localizedDescription)"
        }
    }

    private func backupToWebDAV() async {
        busy = true
        defer { busy = false }
        webdav.save()
        webdav.password = webdavPassword
        do {
            let name = try await WebDAVClient(config: webdav)
                .uploadBackup(DataMigration.exportBackup(context: context))
            message = "已备份到 WebDAV：\(name)"
        } catch {
            message = "备份失败：\(error.localizedDescription)"
        }
    }

    private func loadBackups() async {
        busy = true
        defer { busy = false }
        webdav.save()
        webdav.password = webdavPassword
        do {
            backups = try await WebDAVClient(config: webdav).listBackups()
            if backups.isEmpty { message = "WebDAV 目录里还没有备份" }
        } catch {
            message = "列目录失败：\(error.localizedDescription)"
        }
    }

    private func restore(_ file: WebDAVFile,
                         strategy: DataMigration.Strategy) async {
        busy = true
        defer { busy = false; restoreTarget = nil }
        do {
            let data = try await WebDAVClient(config: webdav).download(file)
            let parsed = try DataMigration.parseBackup(data)
            report = await DataMigration.apply(parsed, strategy: strategy,
                                               context: context)
        } catch {
            message = "恢复失败：\(error.localizedDescription)"
        }
    }
}

/// 迁移检查页：导入后看书源数、书籍数、可解析占比、缺失字段。
struct MigrationCheckView: View {
    @Environment(\.modelContext) private var context
    @State private var stats = DataMigration.Stats()

    var body: some View {
        List {
            Section("总量") {
                LabeledContent("书源", value: "\(stats.sourceCount) 个")
                LabeledContent("书籍", value: "\(stats.bookCount) 本")
            }
            Section("书源可解析情况") {
                LabeledContent("完全可解析", value: "\(stats.fullCount) 个")
                LabeledContent("部分兼容", value: "\(stats.partialCount) 个")
                LabeledContent("可解析占比",
                               value: stats.sourceCount == 0 ? "—"
                                   : "\(Int(stats.parseableRatio * 100))%")
                LabeledContent("缺搜索规则", value: "\(stats.sourcesMissingSearch) 个")
            }
            Section("书籍缺失字段") {
                LabeledContent("缺封面", value: "\(stats.missingCover) 本")
                LabeledContent("缺作者", value: "\(stats.missingAuthor) 本")
                LabeledContent("缺简介", value: "\(stats.missingIntro) 本")
                LabeledContent("缺书籍地址", value: "\(stats.missingBookURL) 本")
            }
        }
        .navigationTitle("迁移检查")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { stats = DataMigration.stats(context: context) }
    }
}
