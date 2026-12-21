import SwiftUI
import SwiftData

struct ProfileView: View {
    @Query private var sources: [BookSource]
    @Query private var books: [Book]
    @Query private var readingStats: [ReadingStat]
    @AppStorage("themeId") private var themeId = "xuanzhi"
    @AppStorage("faceIDLock") private var faceIDLock = false
    @Environment(\.colorScheme) private var colorScheme

    private var theme: ReadingTheme { ReadingTheme.resolved(themeId, dark: colorScheme == .dark) }

    /// B36：连续阅读天数从 ReadingStat 算（与阅读统计页同口径：
    /// 今天没读从昨天起算，seconds>0 的天连着数）。
    private var streak: Int {
        let days = Set(readingStats.filter { $0.seconds > 0 }.map {
            Calendar.current.startOfDay(for: $0.day)
        })
        var count = 0
        var day = Calendar.current.startOfDay(for: .now)
        if !days.contains(day) {
            guard let yesterday = Calendar.current.date(
                byAdding: .day, value: -1, to: day) else { return 0 }
            day = yesterday
        }
        while days.contains(day) {
            count += 1
            guard let previous = Calendar.current.date(
                byAdding: .day, value: -1, to: day) else { break }
            day = previous
        }
        return count
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    HStack(spacing: 16) {
                        stat(value: "\(books.count)", label: "书架藏书")
                        Divider().frame(height: 36)
                        stat(value: "\(sources.filter(\.enabled).count)/\(sources.count)",
                             label: "可用书源")
                        Divider().frame(height: 36)
                        stat(value: "\(streak) 天", label: "连续阅读")
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 6)
                }

                Section("阅读") {
                    NavigationLink {
                        SourceManagerView()
                    } label: {
                        Label("书源管理", systemImage: "globe")
                    }
                    NavigationLink { ReplaceRuleListView() } label: {
                        Label("替换规则", systemImage: "text.badge.checkmark")
                    }
                    NavigationLink { TTSSettingsView() } label: {
                        Label("听书 · TTS 引擎", systemImage: "headphones")
                    }
                    NavigationLink { ReadingStatsView() } label: {
                        Label("阅读统计", systemImage: "chart.bar")
                    }
                }

                Section("数据") {
                ShareLink(item: AppLog.url) {
                    Label("导出日志", systemImage: "doc.text")
                }
                    NavigationLink {
                        CloudSyncView()
                    } label: {
                        Label("iCloud 同步", systemImage: "icloud")
                    }
                    NavigationLink {
                        MigrationView()
                    } label: {
                        Label("数据搬运", systemImage: "arrow.left.arrow.right")
                    }
                    NavigationLink { CacheManagerView() } label: {
                        Label("缓存管理", systemImage: "internaldrive")
                    }
                }

                Section("隐私") {
                    Toggle("Face ID 锁", isOn: $faceIDLock)
                }
                Section("外观") {
                    Picker("阅读主题", selection: $themeId) {
                        Label("跟随系统", systemImage: "circle.lefthalf.filled")
                            .tag(ReadingTheme.autoId)
                        ForEach(ReadingTheme.all) { item in
                            Text(item.name).tag(item.id)
                        }
                    }
                    .pickerStyle(.menu)
                }

                Section("关于") {
                    NavigationLink {
                        AboutView()
                    } label: {
                        Label("关于墨海阅读", systemImage: "info.circle")
                    }
                }
            }
            .navigationTitle("我的")
        }
    }

    private func stat(value: String, label: String) -> some View {
        VStack(spacing: 3) {
            Text(value).font(.title3.weight(.bold))
                .lineLimit(1).minimumScaleFactor(0.6)
                .monospacedDigit()
            Text(label).font(.caption).foregroundStyle(.secondary)
                .lineLimit(1).minimumScaleFactor(0.8)
        }
        .frame(maxWidth: .infinity)
    }

    private func row(_ title: String, icon: String, note: String) -> some View {
        HStack {
            Label(title, systemImage: icon)
            Spacer()
            Text(note).font(.caption).foregroundStyle(.secondary)
        }
    }
}

struct AboutView: View {
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Text("墨海阅读")
                    .font(.system(size: 40, weight: .bold, design: .serif))
                Text("开源阅读（Legado）在 iOS 上的原生替代品。")
                    .foregroundStyle(.secondary)
                Text("墨海阅读不内置、不分发任何书源或书库。所有内容来自用户自行导入的第三方书源，版权归原作者所有。请在合法合规的前提下使用。")
                    .font(.body)
                Text("数据全部保存在本地；备份与同步由用户自行配置 iCloud 或 WebDAV。")
                    .font(.body)
                    .foregroundStyle(.secondary)
                Text("版本 \(Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0") · 构建 \(Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "1")")
                Text("v2.7 更新：手拖跨章、侧滑模糊双向跟手、翻页延迟优化；菜单番茄式布局保留液态玻璃；新增覆盖/平移/淡入翻页。")
                    .font(.caption).foregroundStyle(.secondary)
                    .font(.caption)
                    .foregroundStyle(.tertiary)
            }
            .padding(24)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .navigationTitle("关于")
        .navigationBarTitleDisplayMode(.inline)
    }
}

struct TTSSettingsView: View {
    // B37：@StateObject 的 autoclosure 在视图真正出现时才求值，
    // ProfileView 渲染/预建导航目标时不初始化 TTS 单例
    // （旧版 @ObservedObject = .shared 在 struct 创建时就初始化）。
    @StateObject private var tts = TTSEngine.shared
    var body: some View {
        List {
            Section("语速") {
                Slider(value: $tts.rate, in: 0.3...0.8)
                Text(String(format: "%.2f", tts.rate))
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("音调") { Slider(value: $tts.pitch, in: 0.5...2.0) }
            Section("音量") { Slider(value: $tts.volume, in: 0...1) }
            Section {
                Toggle("读完自动下一章", isOn: $tts.autoNext)
            }
            Section("音色") {
                ForEach(tts.voices, id: \.identifier) { voice in
                    Button {
                        tts.voiceId = voice.identifier
                    } label: {
                        HStack {
                            Text("\(voice.language) · \(voice.name)")
                            Spacer()
                            if tts.voiceId == voice.identifier {
                                Image(systemName: "checkmark")
                            }
                        }
                    }
                }
            }
        }
        .navigationTitle("听书 · TTS")
    }
}
