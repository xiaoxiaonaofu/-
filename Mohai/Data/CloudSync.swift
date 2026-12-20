import Foundation
import SwiftData

/// iCloud 同步：书架 + 阅读进度增量同步（NSUbiquitousKeyValueStore）。
/// 每本书一个 key，只推变化过的；冲突以最后阅读时间为准，并留冲突记录给用户改判。
/// 注意：真同步需要签名包含 iCloud 能力（entitlement）；没有时数据只留在本机队列，
/// 界面会如实提示，不假装已同步。
@MainActor
final class CloudSync {
    static let shared = CloudSync()

    struct BookPayload: Codable {
        var id: String
        var title: String
        var author: String
        var coverURL: String
        var intro: String
        var sourceId: String
        var bookURL: String
        var group: String
        var pinned: Bool
        var lastReadAt: Date
        var chapterIndex: Int
        var chapterOffset: Double
        var totalChapters: Int
        var accentHex: UInt32

        init(book: Book) {
            id = book.id; title = book.title; author = book.author
            coverURL = book.coverURL; intro = book.intro
            sourceId = book.sourceId; bookURL = book.bookURL
            group = book.group; pinned = book.pinned
            lastReadAt = book.lastReadAt
            chapterIndex = book.chapterIndex
            chapterOffset = book.chapterOffset
            totalChapters = book.totalChapters
            accentHex = book.accentHex
        }

        func apply(to book: Book) {
            book.title = title; book.author = author
            book.coverURL = coverURL; book.intro = intro
            book.sourceId = sourceId; book.bookURL = bookURL
            book.group = group; book.pinned = pinned
            book.lastReadAt = lastReadAt
            book.chapterIndex = chapterIndex
            book.chapterOffset = chapterOffset
            book.totalChapters = totalChapters
            book.accentHex = accentHex
        }

        func makeBook() -> Book {
            Book(id: id, title: title, author: author, coverURL: coverURL,
                 intro: intro, sourceId: sourceId, bookURL: bookURL,
                 group: group, pinned: pinned, lastReadAt: lastReadAt,
                 chapterIndex: chapterIndex, chapterOffset: chapterOffset,
                 totalChapters: totalChapters, accentHex: accentHex)
        }
    }

    struct Conflict: Codable, Identifiable {
        var id: String { bookId }
        var bookId: String
        var title: String
        var localChapter: Int
        var remoteChapter: Int
        var localAt: Date
        var remoteAt: Date
        var keptRemote: Bool
    }

    struct Result {
        var pushed = 0
        var pulled = 0
        var conflicts: [Conflict] = []
        var cloudAvailable = false
        var errorMessage: String?
    }

    /// iCloud Drive 同步目录（每本一个 json，正文不入云）。
    /// 无 iCloud 容器时退回 KV 存储。
    private var syncDirectory: URL? {
        guard let base = FileManager.default.url(
            forUbiquityContainerIdentifier: nil) else { return nil }
        let dir = base.appendingPathComponent("Documents/MohaiSync",
                                              isDirectory: true)
        try? FileManager.default.createDirectory(
            at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func fileName(for bookId: String) -> String {
        bookId.addingPercentEncoding(
            withAllowedCharacters: .alphanumerics) ?? bookId
    }

    private func remotePayloads() -> [BookPayload] {
        if let dir = syncDirectory,
           let files = try? FileManager.default.contentsOfDirectory(
               at: dir, includingPropertiesForKeys: nil) {
            return files.filter { $0.pathExtension == "json" }
                .compactMap { url in
                    (try? Data(contentsOf: url)).flatMap {
                        try? JSONDecoder().decode(BookPayload.self, from: $0)
                    }
                }
        }
        return store.dictionaryRepresentation.compactMap { key, value in
            guard key.hasPrefix("book."), let data = value as? Data
            else { return nil }
            return try? JSONDecoder().decode(BookPayload.self, from: data)
        }
    }

    @discardableResult
    private func writeRemote(_ payload: BookPayload) -> Bool {
        guard let data = try? JSONEncoder().encode(payload) else { return false }
        if let dir = syncDirectory {
            let url = dir.appendingPathComponent(
                fileName(for: payload.id) + ".json")
            return (try? data.write(to: url, options: .atomic)) != nil
        }
        store.set(data, forKey: "book." + payload.id)
        return store.synchronize()
    }

    private let store = NSUbiquitousKeyValueStore.default
    private let defaults = UserDefaults.standard

    var cloudAvailable: Bool {
        FileManager.default.ubiquityIdentityToken != nil
    }

    var lastSyncAt: Date? {
        defaults.object(forKey: "cloudSync.lastSyncAt") as? Date
    }

    var conflicts: [Conflict] {
        guard let data = defaults.data(forKey: "cloudSync.conflicts"),
              let list = try? JSONDecoder().decode([Conflict].self, from: data)
        else { return [] }
        return list
    }

    /// 全量对账一轮：拉远端合并，再推本地变化。增量体现在只推指纹变化的书。
    @discardableResult
    func sync(context: ModelContext) -> Result {
        var result = Result(cloudAvailable: cloudAvailable)
        let books = (try? context.fetch(FetchDescriptor<Book>())) ?? []
        var localById = Dictionary(books.map { ($0.id, $0) },
                                   uniquingKeysWith: { first, _ in first })
        let lastSync = lastSyncAt ?? .distantPast
        var newConflicts: [Conflict] = []

        // 拉：远端每本书（iCloud Drive 每本一个 json；无容器时 KV）
        for remote in remotePayloads() {
            if let local = localById[remote.id] {
                let bothAdvanced = local.lastReadAt > lastSync
                    && remote.lastReadAt > lastSync
                    && local.chapterIndex != remote.chapterIndex
                if remote.lastReadAt > local.lastReadAt {
                    if bothAdvanced {
                        newConflicts.append(Conflict(
                            bookId: remote.id, title: remote.title,
                            localChapter: local.chapterIndex,
                            remoteChapter: remote.chapterIndex,
                            localAt: local.lastReadAt, remoteAt: remote.lastReadAt,
                            keptRemote: true))
                    }
                    remote.apply(to: local)
                    result.pulled += 1
                } else if bothAdvanced {
                    newConflicts.append(Conflict(
                        bookId: remote.id, title: local.title,
                        localChapter: local.chapterIndex,
                        remoteChapter: remote.chapterIndex,
                        localAt: local.lastReadAt, remoteAt: remote.lastReadAt,
                        keptRemote: false))
                }
            } else {
                let book = remote.makeBook()
                context.insert(book)
                localById[remote.id] = book
                result.pulled += 1
            }
        }

        // 拉：远端删除标记（比本地最后阅读新才删）
        for (key, value) in store.dictionaryRepresentation
        where key.hasPrefix("del.") {
            let bookId = String(key.dropFirst(4))
            guard let deletedAt = value as? Date,
                  let local = localById[bookId],
                  deletedAt > local.lastReadAt else { continue }
            context.delete(local)
            localById[bookId] = nil
            result.pulled += 1
        }

        // 推：指纹（最后阅读时间）变化过的书才写
        var fingerprints = defaults.dictionary(
            forKey: "cloudSync.fingerprints") as? [String: Double] ?? [:]
        for book in localById.values {
            let stamp = book.lastReadAt.timeIntervalSince1970
            if fingerprints[book.id] == stamp { continue }
            if writeRemote(BookPayload(book: book)) {
                fingerprints[book.id] = stamp
                result.pushed += 1
            } else {
                result.errorMessage = "iCloud 写入失败（多为当前签名无 iCloud 权限），进度未同步"
            }
        }
        defaults.set(fingerprints, forKey: "cloudSync.fingerprints")
        if syncDirectory == nil, !store.synchronize() {
            result.errorMessage = "当前签名无 iCloud 权限，无法同步。需用正式签名（开发者账号开启 iCloud capability）安装；侧载重签时保留 entitlements 也不够，签名证书本身要有 iCloud 权限。"
        }

        if !newConflicts.isEmpty {
            var all = conflicts
            for conflict in newConflicts {
                all.removeAll { $0.bookId == conflict.bookId }
                all.append(conflict)
            }
            if let data = try? JSONEncoder().encode(all) {
                defaults.set(data, forKey: "cloudSync.conflicts")
            }
            result.conflicts = newConflicts
        }
        try? context.save()
        defaults.set(Date.now, forKey: "cloudSync.lastSyncAt")
        return result
    }

    /// 用户对冲突改判：选另一边的进度。
    func resolveConflict(_ conflict: Conflict, keepRemote: Bool,
                         context: ModelContext) {
        defer { dismissConflict(conflict) }
        guard keepRemote != conflict.keptRemote else { return }
        let bookId = conflict.bookId
        let descriptor = FetchDescriptor<Book>(
            predicate: #Predicate { $0.id == bookId })
        guard let book = try? context.fetch(descriptor).first else { return }
        if keepRemote,
           let remote = remotePayloads().first(where: { $0.id == bookId }) {
            remote.apply(to: book)
        } else {
            book.chapterIndex = conflict.localChapter
            book.lastReadAt = .now
            // 清指纹，下轮同步把本地选择推上去
            var fingerprints = defaults.dictionary(
                forKey: "cloudSync.fingerprints") as? [String: Double] ?? [:]
            fingerprints[bookId] = nil
            defaults.set(fingerprints, forKey: "cloudSync.fingerprints")
        }
        try? context.save()
        sync(context: context)
    }

    func dismissConflict(_ conflict: Conflict) {
        let remaining = conflicts.filter { $0.bookId != conflict.bookId }
        if let data = try? JSONEncoder().encode(remaining) {
            defaults.set(data, forKey: "cloudSync.conflicts")
        }
    }

    /// 删书时写删除标记，同步到其他设备。
    func markDeleted(bookId: String) {
        store.set(Date.now, forKey: "del." + bookId)
        store.removeObject(forKey: "book." + bookId)
        if let dir = syncDirectory {
            try? FileManager.default.removeItem(
                at: dir.appendingPathComponent(fileName(for: bookId) + ".json"))
        }
        _ = store.synchronize()
    }
}
