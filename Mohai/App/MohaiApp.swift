import SwiftUI
import SwiftData

@main
struct MohaiApp: App {
    var body: some Scene {
        WindowGroup {
            RootView()
        }
        .modelContainer(for: [
            BookSource.self, Book.self, Chapter.self, Bookmark.self,
            Note.self, ReplaceRule.self, ReadingSession.self,
        ])
    }
}
