import SwiftUI
import SwiftData

struct RootView: View {
    @Environment(\.modelContext) private var context
    @AppStorage("themeId") private var themeId = "xuanzhi"
    @State private var selection = 0
    @AppStorage("didPurgeSampleData") private var didPurgeSampleData = false
    @State private var showBackups = false
    @State private var backupFiles: [String] = []

    private func refreshBackups() {
        let dir = FileManager.default.urls(
            for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let files = (try? FileManager.default.contentsOfDirectory(
            at: dir, includingPropertiesForKeys: nil)) ?? []
        backupFiles = files.map(\.lastPathComponent)
            .filter { $0.contains(".bak-") }.sorted()
    }

    private func purgeSampleDataIfNeeded() {
        guard !didPurgeSampleData else { return }
        let books = (try? context.fetch(FetchDescriptor<Book>())) ?? []
        for book in books where book.title == "山海拾遗录" {
            context.delete(book)
        }
        let sources = (try? context.fetch(FetchDescriptor<BookSource>())) ?? []
        for source in sources where source.id.contains("example.com") {
            context.delete(source)
        }
        try? context.save()
        didPurgeSampleData = true
    }

    var body: some View {
        VStack(spacing: 0) {
            if !backupFiles.isEmpty {
                HStack {
                    Text("旧数据已备份，未自动恢复")
                        .font(.footnote)
                    Spacer()
                    Button("查看备份") { showBackups = true }
                        .font(.footnote.weight(.semibold))
                }
                .padding(.horizontal, 16).padding(.vertical, 8)
                .background(Color.orange.opacity(0.18))
            }
            TabView(selection: $selection) {
            BookshelfView()
                .tabItem { Label("书架", systemImage: "books.vertical") }
                .tag(0)
            DiscoverView()
                .tabItem { Label("发现", systemImage: "safari") }
                .tag(1)
            ProfileView()
                .tabItem { Label("我的", systemImage: "person.crop.circle") }
                .tag(2)
            }
        }
        .sheet(isPresented: $showBackups) {
            NavigationStack {
                List(backupFiles, id: \.self) { name in
                    Text(name).font(.footnote)
                }
                .navigationTitle("数据备份")
                .toolbar {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button("完成") { showBackups = false }
                    }
                }
            }
        }
        // 系统原生玻璃底栏；滚动收起在 iOS 26+ 由系统处理。
        .tint(Color(hex: 0x2E5C6B))
        .preferredColorScheme(themeId == ReadingTheme.autoId ? nil : (ReadingTheme.named(themeId).isDark ? .dark : .light))
        .task {
            refreshBackups()
            purgeSampleDataIfNeeded()
            // 启动自动同步一轮；云端变化时再同步（增量，只传变化的书）
            CloudSync.shared.sync(context: context)
            // WebDAV 每日自动备份：开启且距上次超过 24 小时才跑
            let webdav = WebDAVConfig.load()
            if webdav.autoDaily, !webdav.address.isEmpty {
                let client = WebDAVClient(config: webdav)
                if client.lastBackupAt == nil
                    || Date.now.timeIntervalSince(client.lastBackupAt!) > 86400 {
                    _ = try? await client.uploadBackup(
                        DataMigration.exportBackup(context: context))
                }
            }
        }
        .onReceive(NotificationCenter.default.publisher(
            for: NSUbiquitousKeyValueStore.didChangeExternallyNotification)) { _ in
            Task { @MainActor in CloudSync.shared.sync(context: context) }
        }
    }
}
