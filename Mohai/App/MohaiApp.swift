import SwiftUI
import SwiftData

enum MohaiSchemaV1: VersionedSchema {
    static let versionIdentifier = Schema.Version(1, 0, 0)
    static var models: [any PersistentModel.Type] {
        [BookSource.self, Book.self, Chapter.self, Bookmark.self,
         Note.self, ReplaceRule.self, ReadingSession.self]
    }
}

enum MohaiMigrationPlan: SchemaMigrationPlan {
    static var schemas: [any VersionedSchema.Type] { [MohaiSchemaV1.self] }
    static var stages: [MigrationStage] { [] }
}

@main
struct MohaiApp: App {
    let container: ModelContainer = {
        do {
            return try ModelContainer(
                for: Schema(versionedSchema: MohaiSchemaV1.self),
                migrationPlan: MohaiMigrationPlan.self)
        } catch {
            fatalError("数据库初始化失败：\(error)")
        }
    }()

    var body: some Scene {
        WindowGroup {
            RootView()
        }
        .modelContainer(container)
    }
}
