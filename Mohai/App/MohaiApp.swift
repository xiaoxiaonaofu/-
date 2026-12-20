import SwiftUI
import SwiftData

enum MohaiSchemaV1: VersionedSchema {
    static let versionIdentifier = Schema.Version(1, 0, 0)
    static var models: [any PersistentModel.Type] {
        [BookSource.self, Book.self, Chapter.self, Bookmark.self,
         Note.self, ReplaceRule.self, ReadingSession.self]
    }
}

enum MohaiSchemaV2: VersionedSchema {
    static let versionIdentifier = Schema.Version(2, 0, 0)
    static var models: [any PersistentModel.Type] {
        [BookSource.self, Book.self, Chapter.self, Bookmark.self,
         Note.self, ReplaceRule.self, ReadingSession.self, ReadingStat.self]
    }
}

enum MohaiMigrationPlan: SchemaMigrationPlan {
    static var schemas: [any VersionedSchema.Type] {
        [MohaiSchemaV1.self, MohaiSchemaV2.self]
    }
    static var stages: [MigrationStage] {
        [.lightweight(fromVersion: MohaiSchemaV1.self,
                      toVersion: MohaiSchemaV2.self)]
    }
}

@main
struct MohaiApp: App {
    let container: ModelContainer = {
        do {
            return try ModelContainer(
                for: Schema(versionedSchema: MohaiSchemaV2.self),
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
