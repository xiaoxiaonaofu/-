import SwiftUI
import SwiftData

struct ProfileView: View {
    @Query private var sources: [BookSource]
    @Query private var books: [Book]
    @AppStorage("themeId") private var themeId = "xuanzhi"
    @Environment(\.colorScheme) private var colorScheme

    private var theme: ReadingTheme { ReadingTheme.resolved(themeId, dark: colorScheme == .dark) }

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
                        stat(value: "0 天", label: "连续阅读")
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
                    row("替换规则", icon: "text.badge.checkmark", note: "下一版")
                    row("听书 · TTS 引擎", icon: "headphones", note: "下一版")
                    row("阅读统计", icon: "chart.bar", note: "下一版")
                }

                Section("数据") {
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
                    row("缓存管理", icon: "internaldrive", note: "下一版")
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
            Text(label).font(.caption).foregroundStyle(.secondary)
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
                Text("版本 0.1.0 · UI 壳")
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
