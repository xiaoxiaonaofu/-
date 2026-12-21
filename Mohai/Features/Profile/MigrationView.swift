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
    @State private var backupBounce = false
    @State private var historyBounce = false
    @State private var historyBusy = false
    @State private var historyLoaded = false
    @State private var showHistory = false
    @State private var saveBounce = false
    @State private var restoreTarget: WebDAVFile?
    // v2.9 自签证书信任确认 + 确认后重试原操作
    @State private var trustPrompt: TrustPrompt?
    @State private var pendingAction: PendingAction?
    @State private var trustRevision = 0
    struct TrustPrompt: Identifiable {
        var id: String { host + fingerprint }
        var host: String; var fingerprint: String; var changed: Bool
    }
    enum PendingAction {
        case backup, list
        case restore(WebDAVFile, DataMigration.Strategy)
    }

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
                TextField("密码", text: Binding(
                    get: { String(repeating: "•", count: webdavPassword.count) },
                    set: { new in
                        // v3.3 自定义星号框：截图也显示•，不明文
                        if new.count < webdavPassword.count {
                            webdavPassword = String(webdavPassword.prefix(new.count))
                        } else if new.count > webdavPassword.count {
                            let added = new.suffix(new.count - webdavPassword.count)
                                .filter { $0 != "•" }
                            webdavPassword += added
                        }
                    }))
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                Toggle("每天自动备份", isOn: $webdav.autoDaily)
                Button {
                    webdav.save()
                    webdav.password = webdavPassword
                    message = "WebDAV 配置已保存（密码存钥匙串）"
                } label: {
                    Text("保存配置").font(.subheadline.weight(.semibold))
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .contentShape(Capsule())
                        .glassSurface(cornerRadius: 22)
                }
                .buttonStyle(PressableButtonStyle())
                .listRowSeparator(.hidden)
                // v3.1 液态玻璃果冻按钮：按下弹一下，再转圈备份
                Button {
Task { await backupToWebDAV() }
                } label: {
                    HStack(spacing: 8) {
                        Text(busy ? "备份中…" : "立即备份到 WebDAV")
                            .font(.subheadline.weight(.semibold))
                        if busy { ProgressView() }
                    }
                    .frame(maxWidth: .infinity, minHeight: 44)
                    .contentShape(Capsule())
                    .glassSurface(cornerRadius: 22)
                }
                .buttonStyle(PressableButtonStyle())
                .disabled(busy || webdav.address.isEmpty)
                .listRowSeparator(.hidden)
                Button {
showHistory = true
                    Task { await loadBackups() }
                } label: {
                    HStack(spacing: 8) {
                        Text(historyBusy ? "加载中…" : "查看历史版本")
                            .font(.subheadline.weight(.semibold))
                        if historyBusy { ProgressView() }
                    }
                    .frame(maxWidth: .infinity, minHeight: 44)
                    .contentShape(Capsule())
                    .glassSurface(cornerRadius: 22)
                }
                .buttonStyle(PressableButtonStyle())
                .disabled(historyBusy || webdav.address.isEmpty)
                .listRowSeparator(.hidden)
                if historyLoaded && backups.isEmpty {
                    Text("还没有备份记录").font(.caption).foregroundStyle(.secondary)
                }
                if let host = URL(string: webdav.address)?.host,
                   let pinned = WebDAVTrust.fingerprint(for: host) {
                    HStack {
                        Text("已信任证书 \(host)（\(WebDAVTrust.short(pinned))）")
                            .font(.caption).foregroundStyle(.secondary)
                        Spacer()
                        Button("撤销信任", role: .destructive) {
                            WebDAVTrust.revoke(host: host)
                            trustRevision += 1
                            message = "已撤销对 \(host) 证书的信任"
                        }
                        .font(.caption)
                    }
                    .id(trustRevision)
                }
                if let last = WebDAVClient(config: webdav).lastBackupAt {
                    Text("上次备份：\(last.formatted(date: .abbreviated, time: .shortened))")
                        .font(.caption).foregroundStyle(.secondary)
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
        .sheet(isPresented: $showHistory) {
            VStack(spacing: 14) {
                Text("历史版本").font(.headline)
                if historyBusy { ProgressView("加载中…") }
                else if backups.isEmpty { Text("还没有备份记录").foregroundStyle(.secondary) }
                else {
                    List(backups) { file in
                        Button { showHistory = false; restoreTarget = file } label: {
                            HStack {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(file.modified?.formatted(date: .abbreviated, time: .shortened) ?? file.name)
                                    Text(file.name).font(.caption).foregroundStyle(.secondary)
                                }
                                Spacer()
                                Text(ByteCountFormatter.string(fromByteCount: Int64(file.size), countStyle: .file))
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                    .listStyle(.plain)
                }
                Button("关闭") { showHistory = false }
                    .buttonStyle(PressableButtonStyle())
            }
            .padding(20)
            .presentationDetents([.medium, .large])
            .presentationBackground(.ultraThinMaterial)
            .presentationCornerRadius(28)
        }
        .sheet(item: $trustPrompt) { prompt in
            VStack(spacing: 16) {
                Image(systemName: "lock.shield").font(.largeTitle)
                Text("信任这个服务器证书？").font(.headline)
                Text((prompt.changed
                      ? "\(prompt.host) 的证书和上次信任的不一样，可能是服务器换了证书，也可能有人冒充。"
                      : "\(prompt.host) 用的是自签/无效证书，系统无法验证。如果这是你自己的 NAS，可以信任它。")
                     + "\n证书指纹：\(WebDAVTrust.short(prompt.fingerprint))"
                     + "\n信任后只认这张证书，证书被换会再次提醒。")
                    .multilineTextAlignment(.center)
                Button("信任并重试") {
                    WebDAVTrust.trust(host: prompt.host,
                                      fingerprint: prompt.fingerprint)
                    trustRevision += 1
                    trustPrompt = nil
                    retryPending()
                }
                .buttonStyle(.borderedProminent)
                Button("取消", role: .cancel) {
                    trustPrompt = nil; pendingAction = nil
                }
            }
            .padding(24)
            .presentationDetents([.medium])
        }
    }

    private func handleTrustError(_ error: Error,
                                  action: PendingAction) -> Bool {
        guard case WebDAVError.untrustedCertificate(
            let host, let fingerprint, let changed) = error else {
            return false
        }
        pendingAction = action
        trustPrompt = TrustPrompt(host: host, fingerprint: fingerprint,
                                  changed: changed)
        return true
    }

    private func retryPending() {
        guard let action = pendingAction else { return }
        pendingAction = nil
        Task {
            switch action {
            case .backup: await backupToWebDAV()
            case .list: await loadBackups()
            case .restore(let file, let strategy):
                await restore(file, strategy: strategy)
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
            if !handleTrustError(error, action: .backup) {
                message = "备份失败：\(error.localizedDescription)"
            }
        }
    }

    private func loadBackups() async {
        historyBusy = true
        defer { historyBusy = false; historyLoaded = true }
        webdav.save()
        webdav.password = webdavPassword
        do {
            backups = try await WebDAVClient(config: webdav).listBackups()
            if backups.isEmpty { message = "WebDAV 目录里还没有备份" }
        } catch {
            if !handleTrustError(error, action: .list) {
                message = "列目录失败：\(error.localizedDescription)"
            }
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
            if !handleTrustError(error, action: .restore(file, strategy)) {
                message = "恢复失败：\(error.localizedDescription)"
            }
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
