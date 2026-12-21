import SwiftUI
import SwiftData

enum MohaiSchema {
    static let models: [any PersistentModel.Type] = [
        BookSource.self, Book.self, Chapter.self, Bookmark.self,
        Note.self, ReplaceRule.self, ReadingSession.self, ReadingStat.self,
    ]
    nonisolated(unsafe) static let schema = Schema(models)
}

/// 启动日志：Documents/launch.log，每次启动覆盖写。
func launchLog(_ message: String, reset: Bool = false) {
    guard let dir = FileManager.default.urls(
        for: .documentDirectory, in: .userDomainMask).first else { return }
    let url = dir.appendingPathComponent("launch.log")
    let line = message + "\n"
    if reset {
        try? line.write(to: url, atomically: true, encoding: .utf8)
    } else if let handle = try? FileHandle(forWritingTo: url) {
        handle.seekToEndOfFile()
        handle.write(Data(line.utf8))
        try? handle.close()
    } else {
        try? line.write(to: url, atomically: true, encoding: .utf8)
    }
}

/// v3.3 完整日志：Documents/mohai.log 追加，崩溃/手势/帧率/翻页落盘。
enum AppLog {
    static var url: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("mohai.log")
    }
    static func write(_ msg: String) {
        let line = "\(Date().formatted(.iso8601)) \(msg)\n"
        if let h = try? FileHandle(forWritingTo: url) {
            h.seekToEndOfFile(); h.write(Data(line.utf8)); try? h.close()
        } else { try? line.write(to: url, atomically: true, encoding: .utf8) }
    }
    static func installCrashHandler() {
        NSSetUncaughtExceptionHandler { e in
            AppLog.write("CRASH \(e.name.rawValue) \(e.reason ?? "") \(e.callStackSymbols.joined(separator: " | "))")
        }
    }
}
@main
struct MohaiApp: App {
    let container: ModelContainer = {
        AppLog.installCrashHandler(); AppLog.write("launch"); launchLog("v=\(Bundle.main.infoDictionary?["CFBundleVersion"] ?? "?")",
                  reset: true)
        let schema = MohaiSchema.schema
        do {
            let container = try ModelContainer(for: schema)
            launchLog("open store ok")
            return container
        } catch {
            launchLog("container open failed: \(error)")
        }

        let dir = FileManager.default.urls(
            for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let stamp = Int(Date().timeIntervalSince1970)
        if let files = try? FileManager.default.contentsOfDirectory(
            at: dir, includingPropertiesForKeys: nil) {
            for f in files where f.lastPathComponent.hasPrefix("default.store") {
                try? FileManager.default.moveItem(
                    at: f, to: dir.appendingPathComponent(
                        "\(f.lastPathComponent).bak-\(stamp)"))
            }
        }
        launchLog("old store backed up")
        do {
            let container = try ModelContainer(for: schema)
            launchLog("rebuild store ok")
            return container
        } catch {
            launchLog("container rebuild failed: \(error)")
        }

        launchLog("fallback in-memory store")
        // 内存库不会失败；用 try! 仅此一处，启动路径无 fatalError
        return try! ModelContainer(
            for: schema,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true))
    }()

    var body: some Scene {
        WindowGroup {
            RootView()
                .onAppear { launchLog("root appear") }
        }
        .modelContainer(container)
    }
}
