import Foundation
import SwiftData

/// iCloud 同步：书架 + 阅读进度增量同步（NSUbiquitousKeyValueStore）。
/// 每本书一个 key，只推变化过的；冲突以最后阅读时间为准，并留冲突记录给用户改判。
/// 注意：真同步需要签名包含 iCloud 能力（entitlement）；没有时数据只留在本机队列，
/// 界面会如实提示，不假装已同步。
@MainActor
final class CloudSync {
    static let shared = CloudSync()

    struct BookPayload: Codable, Sendable {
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

    struct Conflict: Codable, Identifiable, Sendable {
        var id: String { bookId }
        var bookId: String
        var title: String
        var localChapter: Int
        var remoteChapter: Int
        var localAt: Date
        var remoteAt: Date
        var keptRemote: Bool
    }

    struct Result: Sendable {
        var pushed = 0
        var pulled = 0
        var conflicts: [Conflict] = []
        var cloudAvailable = false
        var errorMessage: String?
    }

    /// B33：同步目录只解析一次并缓存（旧版每次访问都查 ubiquity
    /// 容器 + createDirectory，推 N 本书就查 N 次）。
    /// 外层 nil = 尚未解析；解析结果（含 nil=无容器）缓存后复用。
    private var cachedSyncDirectory: URL??
    private var syncDirectory: URL? {
        if let cachedSyncDirectory { return cachedSyncDirectory }
        let resolved: URL?
        if let base = FileManager.default.url(
            forUbiquityContainerIdentifier: nil) {
            let dir = base.appendingPathComponent("Documents/MohaiSync",
                                                  isDirectory: true)
            try? FileManager.default.createDirectory(
                at: dir, withIntermediateDirectories: true)
            resolved = dir
        } else {
            resolved = nil
        }
        cachedSyncDirectory = resolved
        return resolved
    }

    private nonisolated static func fileName(for bookId: String) -> String {
        bookId.addingPercentEncoding(
            withAllowedCharacters: .alphanumerics) ?? bookId
    }

    private func fileName(for bookId: String) -> String {
        Self.fileName(for: bookId)
    }

    /// 远端 payload 读取（纯文件/KV IO，可放后台队列跑，B33）。
    private nonisolated static func loadRemotePayloads(directory: URL?) -> [BookPayload] {
        if let dir = directory,
           let files = try? FileManager.default.contentsOfDirectory(
               at: dir, includingPropertiesForKeys: nil) {
            return files.filter { $0.pathExtension == "json" }
                .compactMap { url in
                    (try? Data(contentsOf: url)).flatMap {
                        try? JSONDecoder().decode(BookPayload.self, from: $0)
                    }
                }
        }
        return NSUbiquitousKeyValueStore.default.dictionaryRepresentation
            .compactMap { key, value in
                guard key.hasPrefix("book."), let data = value as? Data
                else { return nil }
                return try? JSONDecoder().decode(BookPayload.self, from: data)
            }
    }

    private func remotePayloads() -> [BookPayload] {
        Self.loadRemotePayloads(directory: syncDirectory)
    }

    /// 远端 payload 批量写入（纯 IO，可放后台队列跑，B33）。
    /// 返回成功写入的 bookId 集合。
    private nonisolated static func writeRemotePayloads(
        _ payloads: [BookPayload], directory: URL?) -> Set<String> {
        var written: Set<String> = []
        let store = NSUbiquitousKeyValueStore.default
        for payload in payloads {
            guard let data = try? JSONEncoder().encode(payload) else { continue }
            if let dir = directory {
                let url = dir.appendingPathComponent(
                    fileName(for: payload.id) + ".json")
                if (try? data.write(to: url, options: .atomic)) != nil {
                    written.insert(payload.id)
                }
            } else {
                store.set(data, forKey: "book." + payload.id)
                written.insert(payload.id)
            }
        }
        if directory == nil, !payloads.isEmpty { _ = store.synchronize() }
        return written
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

    // MARK: B30 删除标记与 30 天过期

    /// 删除标记保留期：30 天后清理（足够其他设备完成一轮同步，
    /// 又不让 del.* 键无限堆积）。
    static let deletionMarkerTTL: TimeInterval = 30 * 86400

    struct DeletionMarker: Sendable {
        let bookId: String
        let deletedAt: Date
    }

    /// 清理过期删除标记，返回仍有效的标记。
    @discardableResult
    func purgeExpiredDeletionMarkers(now: Date = .now) -> [DeletionMarker] {
        var active: [DeletionMarker] = []
        var purged = false
        for (key, value) in store.dictionaryRepresentation
        where key.hasPrefix("del.") {
            guard let deletedAt = value as? Date else { continue }
            if now.timeIntervalSince(deletedAt) > Self.deletionMarkerTTL {
                store.removeObject(forKey: key)
                purged = true
            } else {
                active.append(DeletionMarker(
                    bookId: String(key.dropFirst(4)), deletedAt: deletedAt))
            }
        }
        if purged { _ = store.synchronize() }
        return active
    }

    /// 删书时写删除标记，同步到其他设备（B30：书架移除时调用，
    /// 标记 30 天后由 purgeExpiredDeletionMarkers 清理）。
    func markDeleted(bookId: String) {
        store.set(Date.now, forKey: "del." + bookId)
        store.removeObject(forKey: "book." + bookId)
        if let dir = syncDirectory {
            try? FileManager.default.removeItem(
                at: dir.appendingPathComponent(fileName(for: bookId) + ".json"))
        }
        var fingerprints = defaults.dictionary(
            forKey: "cloudSync.fingerprints") as? [String: Double] ?? [:]
        fingerprints[bookId] = nil
        defaults.set(fingerprints, forKey: "cloudSync.fingerprints")
        _ = store.synchronize()
    }

    // MARK: 同步（B33：文件 IO 后台，SwiftData 合并在主线程）

    private struct SyncPlan {
        var result: Result
        var toWrite: [BookPayload] = []
        var fingerprints: [String: Double] = [:]
    }

    /// 合并阶段（主线程）：应用删除标记与远端 payload，
    /// 算出待推列表，不做文件 IO。
    private func mergePhase(context: ModelContext,
                            remote: [BookPayload],
                            deletions: [DeletionMarker]) -> SyncPlan {
        var plan = SyncPlan(result: Result(cloudAvailable: cloudAvailable))
        let books = (try? context.fetch(FetchDescriptor<Book>())) ?? []
        var localById = Dictionary(books.map { ($0.id, $0) },
                                   uniquingKeysWith: { first, _ in first })
        let lastSync = lastSyncAt ?? .distantPast
        let deletedAtById = Dictionary(
            deletions.map { ($0.bookId, $0.deletedAt) },
            uniquingKeysWith: { max($0, $1) })

        // 拉：远端删除标记（比本地最后阅读新才删）
        for marker in deletions {
            guard let local = localById[marker.bookId],
                  marker.deletedAt > local.lastReadAt else { continue }
            context.delete(local)
            localById[marker.bookId] = nil
            plan.result.pulled += 1
        }

        // 拉：远端每本书（iCloud Drive 每本一个 json；无容器时 KV）
        for remote in remote {
            // B30 防复活：删除标记比远端记录新时不重新插入
            if let deletedAt = deletedAtById[remote.id],
               deletedAt > remote.lastReadAt {
                continue
            }
            if let local = localById[remote.id] {
                let bothAdvanced = local.lastReadAt > lastSync
                    && remote.lastReadAt > lastSync
                    && local.chapterIndex != remote.chapterIndex
                if remote.lastReadAt > local.lastReadAt {
                    if bothAdvanced {
                        plan.result.conflicts.append(Conflict(
                            bookId: remote.id, title: remote.title,
                            localChapter: local.chapterIndex,
                            remoteChapter: remote.chapterIndex,
                            localAt: local.lastReadAt, remoteAt: remote.lastReadAt,
                            keptRemote: true))
                    }
                    remote.apply(to: local)
                    plan.result.pulled += 1
                } else if bothAdvanced {
                    plan.result.conflicts.append(Conflict(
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
                plan.result.pulled += 1
            }
        }

        // 推：指纹（最后阅读时间）变化过的书才写
        plan.fingerprints = defaults.dictionary(
            forKey: "cloudSync.fingerprints") as? [String: Double] ?? [:]
        for book in localById.values {
            let stamp = book.lastReadAt.timeIntervalSince1970
            if plan.fingerprints[book.id] == stamp { continue }
            plan.toWrite.append(BookPayload(book: book))
        }
        return plan
    }

    /// 收尾阶段（主线程）：按写入结果更新指纹/冲突/时间戳。
    private func finishPhase(context: ModelContext, plan: SyncPlan,
                             written: Set<String>) -> Result {
        var result = plan.result
        var fingerprints = plan.fingerprints
        for payload in plan.toWrite {
            if written.contains(payload.id) {
                fingerprints[payload.id] =
                    payload.lastReadAt.timeIntervalSince1970
                result.pushed += 1
            } else {
                result.errorMessage = "iCloud 写入失败（多为当前签名无 iCloud 权限），进度未同步"
            }
        }
        defaults.set(fingerprints, forKey: "cloudSync.fingerprints")
        if syncDirectory == nil, !store.synchronize() {
            result.errorMessage = "当前签名无 iCloud 权限，无法同步。需用正式签名（开发者账号开启 iCloud capability）安装；侧载重签时保留 entitlements 也不够，签名证书本身要有 iCloud 权限。"
        }
        if !result.conflicts.isEmpty {
            var all = conflicts
            for conflict in result.conflicts {
                all.removeAll { $0.bookId == conflict.bookId }
                all.append(conflict)
            }
            if let data = try? JSONEncoder().encode(all) {
                defaults.set(data, forKey: "cloudSync.conflicts")
            }
        }
        try? context.save()
        defaults.set(Date.now, forKey: "cloudSync.lastSyncAt")
        return result
    }

    /// 全量对账一轮（同步版，保留给冲突改判等小场景）。
    @discardableResult
    func sync(context: ModelContext) -> Result {
        let deletions = purgeExpiredDeletionMarkers()
        let plan = mergePhase(context: context, remote: remotePayloads(),
                              deletions: deletions)
        let written = Self.writeRemotePayloads(plan.toWrite,
                                               directory: syncDirectory)
        return finishPhase(context: context, plan: plan, written: written)
    }

    /// B33 后台版：远端读取与写入放 detached 任务，
    /// SwiftData 合并仍在主线程（ModelContext 不跨线程）。
    @discardableResult
    func syncInBackground(context: ModelContext) async -> Result {
        let deletions = purgeExpiredDeletionMarkers()
        let directory = syncDirectory
        let remote = await Task.detached(priority: .utility) {
            Self.loadRemotePayloads(directory: directory)
        }.value
        let plan = mergePhase(context: context, remote: remote,
                              deletions: deletions)
        let toWrite = plan.toWrite
        let written = await Task.detached(priority: .utility) {
            Self.writeRemotePayloads(toWrite, directory: directory)
        }.value
        return finishPhase(context: context, plan: plan, written: written)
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
        Task { @MainActor in
            await syncInBackground(context: context)
        }
    }

    func dismissConflict(_ conflict: Conflict) {
        let remaining = conflicts.filter { $0.bookId != conflict.bookId }
        if let data = try? JSONEncoder().encode(remaining) {
            defaults.set(data, forKey: "cloudSync.conflicts")
        }
    }
}
