import SwiftUI
import SwiftData
import LocalAuthentication

struct RootView: View {
    @Environment(\.modelContext) private var context
    @AppStorage("themeId") private var themeId = "xuanzhi"
    @State private var selection = 0
    @AppStorage("didPurgeSampleData") private var didPurgeSampleData = false
    @State private var showBackups = false
    @State private var backupFiles: [String] = []
    @AppStorage("faceIDLock") private var faceIDLock = false
    @State private var unlocked = false
    @State private var lockUnavailable: String?
    @Environment(\.scenePhase) private var scenePhase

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
        // B20 TabView 常驻，锁屏 overlay 不替换层级（保导航状态）
        ZStack {
        Group {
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
            // B33：同步文件 IO 后台跑，不堵启动主线程
            await CloudSync.shared.syncInBackground(context: context)
            let webdav = WebDAVConfig.load()
            if webdav.autoDaily, !webdav.address.isEmpty {
                let client = WebDAVClient(config: webdav)
                if client.lastBackupAt == nil
                    || Date.now.timeIntervalSince(client.lastBackupAt!) > 86400 {
                    // B33：每日备份导出 detached + 后台 context，
                    // 导出/上传都不占主线程
                    let container = context.container
                    Task.detached(priority: .utility) {
                        let backgroundContext = ModelContext(container)
                        let data = DataMigration.exportBackup(
                            context: backgroundContext)
                        _ = try? await client.uploadBackup(data)
                    }
                }
            }
        }
        .onReceive(NotificationCenter.default.publisher(
            for: NSUbiquitousKeyValueStore.didChangeExternallyNotification)) { _ in
            Task { @MainActor in
                await CloudSync.shared.syncInBackground(context: context)
            }
        }
        }
        if faceIDLock, !unlocked {
            VStack(spacing: 16) {
                Image(systemName: "faceid").font(.largeTitle)
                Text("墨海阅读已锁定")
                if let lockUnavailable {
                    Text(lockUnavailable).font(.caption)
                        .foregroundStyle(.orange)
                        .multilineTextAlignment(.center)
                }
                Button("用 Face ID 解锁") { unlock() }
                    .buttonStyle(PressableProminentButtonStyle())
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(.ultraThinMaterial)
            .task { unlock() }
        } else if faceIDLock, scenePhase == .inactive {
            // B20 任务切换器隐私遮罩
            Rectangle().fill(.ultraThinMaterial)
                .ignoresSafeArea()
                .overlay(Image(systemName: "faceid").font(.largeTitle))
        }
        }
        // v2.9 全 App 按钮默认按压反馈（缩放+变淡+震动），含 sheet 继承
        .buttonStyle(PressableButtonStyle())
        .onChange(of: scenePhase) { _, phase in
            if phase == .background { unlocked = false }
        }
    }
    private func unlock() {
        let ctx = LAContext()
        var err: NSError?
        guard ctx.canEvaluatePolicy(.deviceOwnerAuthentication, error: &err) else {
            // B20 不静默放行，明示不可用
            lockUnavailable = "未设密码锁，Face ID 锁不可用："
                + (err?.localizedDescription ?? "未知原因")
            return
        }
        lockUnavailable = nil
        ctx.evaluatePolicy(.deviceOwnerAuthentication,
                           localizedReason: "解锁墨海阅读") { ok, _ in
            DispatchQueue.main.async { if ok { unlocked = true } }
        }
    }
}
