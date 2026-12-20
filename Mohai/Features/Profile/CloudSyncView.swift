import SwiftUI
import SwiftData

/// iCloud 同步页：状态、立即同步、冲突改判。
struct CloudSyncView: View {
    @Environment(\.modelContext) private var context
    @Query private var books: [Book]
    @State private var status = ""
    @State private var conflicts: [CloudSync.Conflict] = []
    @State private var lastSyncAt: Date?

    var body: some View {
        List {
            Section("状态") {
                LabeledContent("iCloud 账号",
                               value: CloudSync.shared.cloudAvailable
                                   ? "已登录" : "未登录或签名未含 iCloud 能力")
                LabeledContent("书架书籍", value: "\(books.count) 本")
                LabeledContent("上次同步",
                               value: lastSyncAt.map {
                                   $0.formatted(date: .abbreviated, time: .shortened)
                               } ?? "从未")
                if !CloudSync.shared.cloudAvailable {
                    Text("当前签名没有 iCloud 能力时，同步数据只留在本机队列，不会真的上云。用带 iCloud entitlement 的签名安装后即可真同步，代码无需改动。")
                        .font(.caption).foregroundStyle(.orange)
                }
            }
            Section {
                Button("立即同步") { runSync() }
                if !status.isEmpty {
                    Text(status).font(.caption).foregroundStyle(.secondary)
                }
            } footer: {
                Text("书架与阅读进度增量同步：只传变化过的书。两边都读过同一本时，以最后阅读时间新的一边为准，并在这里留冲突记录可改判。")
            }
            if !conflicts.isEmpty {
                Section("进度冲突") {
                    ForEach(conflicts) { conflict in
                        VStack(alignment: .leading, spacing: 6) {
                            Text(conflict.title).font(.headline)
                            Text("本机读到第 \(conflict.localChapter + 1) 章（\(conflict.localAt.formatted(date: .abbreviated, time: .shortened))）")
                                .font(.caption)
                            Text("云端读到第 \(conflict.remoteChapter + 1) 章（\(conflict.remoteAt.formatted(date: .abbreviated, time: .shortened))）")
                                .font(.caption)
                            Text(conflict.keptRemote
                                 ? "已按最后阅读时间保留云端进度"
                                 : "已按最后阅读时间保留本机进度")
                                .font(.caption).foregroundStyle(.orange)
                            HStack {
                                Button("用本机进度") {
                                    CloudSync.shared.resolveConflict(
                                        conflict, keepRemote: false, context: context)
                                    refresh()
                                }
                                Button("用云端进度") {
                                    CloudSync.shared.resolveConflict(
                                        conflict, keepRemote: true, context: context)
                                    refresh()
                                }
                                Spacer()
                                Button("知道了") {
                                    CloudSync.shared.dismissConflict(conflict)
                                    refresh()
                                }
                            }
                            .font(.caption.weight(.medium))
                        }
                        .padding(.vertical, 4)
                    }
                }
            }
        }
        .navigationTitle("iCloud 同步")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { refresh() }
    }

    private func refresh() {
        conflicts = CloudSync.shared.conflicts
        lastSyncAt = CloudSync.shared.lastSyncAt
    }

    private func runSync() {
        // B33：文件 IO 后台跑，界面不冻
        status = "同步中…"
        Task { @MainActor in
            let result = await CloudSync.shared.syncInBackground(
                context: context)
            status = "推送 \(result.pushed) 本，拉取 \(result.pulled) 本"
                + (result.conflicts.isEmpty ? "" : "，冲突 \(result.conflicts.count) 本")
                + (result.cloudAvailable ? "" : "（未上云，见上方说明）")
                + (result.errorMessage.map { "；\($0)" } ?? "")
            refresh()
        }
    }
}
