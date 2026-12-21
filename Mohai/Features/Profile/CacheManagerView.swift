import SwiftUI
import SwiftData

struct CacheManagerView: View {
    @Environment(\.modelContext) private var context
    @Query private var books: [Book]
    @Query private var chapters: [Chapter]
    @State private var confirmBook: Book?
    @State private var confirmAll = false
    @State private var confirmCover = false
    @State private var refreshTick = 0
    @State private var exportURL: URL?
    @State private var exportError: String?

    private var cached: [Chapter] { chapters.filter { !$0.content.isEmpty } }
    private var totalBytes: Int {
        cached.reduce(0) { $0 + $1.content.utf8.count }
    }
    private func stats(for book: Book) -> (count: Int, bytes: Int) {
        let list = cached.filter { $0.bookId == book.id }
        return (list.count, list.reduce(0) { $0 + $1.content.utf8.count })
    }
    private var cachesBytes: Int {
        guard let dir = FileManager.default.urls(
            for: .cachesDirectory, in: .userDomainMask).first,
              let enumerator = FileManager.default.enumerator(
                at: dir, includingPropertiesForKeys: [.fileSizeKey])
        else { return 0 }
        var total = 0
        for case let url as URL in enumerator {
            total += (try? url.resourceValues(
                forKeys: [.fileSizeKey]).fileSize) ?? 0
        }
        return total
    }
    private func format(_ bytes: Int) -> String {
        let f = ByteCountFormatter()
        f.allowedUnits = [.useKB, .useMB]
        f.countStyle = .file
        return f.string(fromByteCount: Int64(bytes))
    }

    var body: some View {
        List {
            Section {
                VStack(alignment: .leading, spacing: 4) {
                    Text(format(totalBytes))
                        .font(.largeTitle.weight(.bold))
                    Text("已缓存 \(cached.count) 章 / \(Set(cached.map(\.bookId)).count) 本")
                        .font(.caption).foregroundStyle(.secondary)
                    Text("封面与临时文件 \(format(cachesBytes))")
                        .font(.caption).foregroundStyle(.secondary)
                }
                .padding(.vertical, 6)
            }
            Section("按书") {
                ForEach(books) { book in
                    let s = stats(for: book)
                    if s.count > 0 {
                        HStack {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(book.title).lineLimit(1)
                                Text("\(s.count) 章 · \(format(s.bytes))")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            // v3.1 导出已缓存正文移到缓存管理（详情页已删）
                            Button("导出 TXT") {
                                do { exportURL = try LocalBook.exportTXT(book: book, context: context) }
                                catch { exportError = error.localizedDescription }
                            }
                            Button("清理", role: .destructive) {
                                confirmBook = book
                            }
                        }
                        .swipeActions {
                            Button("清理", role: .destructive) {
                                confirmBook = book
                            }
                        }
                    }
                }
            }
            if let exportURL {
                Section {
                    ShareLink(item: exportURL) {
                        Label("分享导出的 TXT", systemImage: "square.and.arrow.up")
                    }
                }
            }
            if let exportError {
                Section { Text(exportError).font(.caption).foregroundStyle(.secondary) }
            }
            Section {
                Button("清理全部正文缓存", role: .destructive) {
                    confirmAll = true
                }
                Button("清理封面与临时文件", role: .destructive) {
                    confirmCover = true
                }
            }
        }
        .id(refreshTick)
        .navigationTitle("缓存管理")
        .confirmationDialog("清理这本书的正文缓存？",
                            isPresented: Binding(
                                get: { confirmBook != nil },
                                set: { if !$0 { confirmBook = nil } }),
                            titleVisibility: .visible) {
            Button("清理", role: .destructive) {
                if let book = confirmBook { clear(bookId: book.id) }
                confirmBook = nil
            }
            Button("取消", role: .cancel) { confirmBook = nil }
        } message: {
            Text("清理后下次打开需重新联网加载")
        }
        .confirmationDialog("清理全部正文缓存？", isPresented: $confirmAll,
                            titleVisibility: .visible) {
            Button("清理全部", role: .destructive) { clear(bookId: nil) }
            Button("取消", role: .cancel) {}
        } message: {
            Text("清理后下次打开需重新联网加载")
        }
        .confirmationDialog("清理封面与临时文件？", isPresented: $confirmCover,
                            titleVisibility: .visible) {
            Button("清理", role: .destructive) { clearCaches() }
            Button("取消", role: .cancel) {}
        } message: {
            Text("清理后下次打开需重新联网加载")
        }
    }

    private func clear(bookId: String?) {
        for chapter in chapters
        where bookId == nil || chapter.bookId == bookId {
            chapter.content = ""
            chapter.isCached = false
        }
        try? context.save()
        refreshTick += 1
    }
    private func clearCaches() {
        if let dir = FileManager.default.urls(
            for: .cachesDirectory, in: .userDomainMask).first,
           let items = try? FileManager.default.contentsOfDirectory(
            at: dir, includingPropertiesForKeys: nil) {
            for item in items {
                try? FileManager.default.removeItem(at: item)
            }
        }
        URLCache.shared.removeAllCachedResponses()
        refreshTick += 1
    }
}
