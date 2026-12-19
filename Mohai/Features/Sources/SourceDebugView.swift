import SwiftUI

/// 单源调试：输入关键词，按步骤看 URL、原始响应、字段解析结果，对着源改规则。
struct SourceDebugView: View {
    let source: BookSource
    var prefillKeyword: String = ""
    var prefillBookURL: String = ""
    @State private var keyword = ""
    @State private var steps: [DebugStep] = []
    @State private var isRunning = false

    var body: some View {
        List {
            if !prefillBookURL.isEmpty {
                Section("书籍地址") {
                    Text(prefillBookURL).font(.caption.monospaced())
                        .textSelection(.enabled)
                }
            }
            Section {
                HStack {
                    TextField("输入关键词", text: $keyword)
                        .submitLabel(.search)
                        .onSubmit { run() }
                    Button(isRunning ? "运行中…" : "调试") { run() }
                        .disabled(keyword.isEmpty || isRunning)
                }
            } footer: {
                Text("依次跑搜索 → 详情 → 目录 → 正文，每步展示请求 URL、原始响应前 2000 字符和字段解析结果。")
            }

            ForEach(steps) { step in
                Section(step.title) {
                    if !step.url.isEmpty {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("URL").font(.caption.weight(.semibold))
                            Text(step.url)
                                .font(.caption.monospaced())
                                .foregroundStyle(.secondary)
                                .textSelection(.enabled)
                        }
                    }
                    ForEach(step.fields, id: \.name) { field in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(field.name).font(.caption.weight(.semibold))
                            Text(field.value.isEmpty ? "（空）" : field.value)
                                .font(.subheadline)
                                .textSelection(.enabled)
                        }
                    }
                    if !step.issues.isEmpty {
                        ForEach(step.issues) { issue in
                            Label("\(issue.field)：\(issue.reason)",
                                  systemImage: "exclamationmark.triangle")
                                .font(.caption)
                                .foregroundStyle(.orange)
                        }
                    }
                    if !step.rawPreview.isEmpty {
                        DisclosureGroup("原始响应（前 2000 字符）") {
                            Text(step.rawPreview)
                                .font(.caption2.monospaced())
                                .foregroundStyle(.secondary)
                                .textSelection(.enabled)
                        }
                    }
                }
            }
        }
        .navigationTitle("调试 · \(source.name)")
        .onAppear { if keyword.isEmpty { keyword = prefillKeyword } }
        .navigationBarTitleDisplayMode(.inline)
    }

    private func run() {
        isRunning = true
        steps = []
        Task {
            let legado = (try? JSONDecoder().decode(
                LegadoSource.self, from: Data(source.rawJSON.utf8)))
                ?? LegadoSource(bookSourceUrl: source.id,
                                bookSourceName: source.name)
            steps = await LegadoEngine().debugSteps(source: legado, keyword: keyword)
            isRunning = false
        }
    }
}
