import SwiftUI
import SwiftData

struct ReplaceRuleListView: View {
    @Environment(\.modelContext) private var context
    @Query(sort: \ReplaceRule.sortIndex) private var rules: [ReplaceRule]
    @State private var editing: ReplaceRule?
    @State private var creating = false

    var body: some View {
        List {
            Section {
                Text("按顺序应用到正文与章节标题，关闭的规则不生效")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if rules.isEmpty {
                Section {
                    Text("还没有替换规则，可以试试把『本章未完，请翻页』删掉")
                        .foregroundStyle(.secondary)
                }
            }
            Section {
                ForEach(rules) { rule in
                    HStack {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(rule.name.isEmpty ? rule.pattern : rule.name)
                            Text(rule.pattern)
                                .font(.caption).foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                        Spacer()
                        Toggle("", isOn: Binding(
                            get: { rule.enabled },
                            set: { rule.enabled = $0 }))
                            .labelsHidden()
                    }
                    .contentShape(Rectangle())
                    .onTapGesture { editing = rule }
                }
                .onDelete { offsets in
                    offsets.map { rules[$0] }.forEach { context.delete($0) }
                    try? context.save()
                }
            }
        }
        .navigationTitle("替换规则")
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button { creating = true } label: {
                    Image(systemName: "plus")
                }
            }
        }
        .sheet(isPresented: $creating) {
            ReplaceRuleEditor(rule: nil, sortIndex: rules.count)
        }
        .sheet(item: $editing) { rule in
            ReplaceRuleEditor(rule: rule, sortIndex: rule.sortIndex)
        }
    }
}

struct ReplaceRuleEditor: View {
    var rule: ReplaceRule?
    var sortIndex: Int
    @Environment(\.modelContext) private var context
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var pattern = ""
    @State private var replacement = ""
    @State private var isRegex = false
    @State private var enabled = true
    @State private var globalScope = true
    @State private var bookId = ""

    private let sample = "第12章 归来（本章完）\n最新章节请访问 www.example.com"
    private var regexValid: Bool {
        !isRegex || (try? NSRegularExpression(pattern: pattern)) != nil
    }
    private var preview: AttributedString {
        var text = sample
        if !pattern.isEmpty, regexValid {
            text = isRegex
                ? text.replacingOccurrences(of: pattern, with: replacement,
                                            options: .regularExpression)
                : text.replacingOccurrences(of: pattern, with: replacement)
        }
        var attr = AttributedString(text)
        if !replacement.isEmpty,
           let range = attr.range(of: replacement) {
            attr[range].backgroundColor = .yellow.opacity(0.5)
        }
        return attr
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("名称", text: $name)
                    TextField("匹配内容", text: $pattern)
                    TextField("替换为（空 = 删除）", text: $replacement)
                    Toggle("正则表达式", isOn: $isRegex)
                    Toggle("启用", isOn: $enabled)
                    Picker("作用范围", selection: $globalScope) {
                        Text("全局").tag(true)
                        Text("当前书").tag(false)
                    }
                    if !globalScope {
                        TextField("书籍 ID", text: $bookId)
                    }
                }
                Section("预览") {
                    Text(preview)
                    if !regexValid {
                        Text("正则语法错误").foregroundStyle(.red)
                    }
                }
            }
            .navigationTitle(rule == nil ? "新建规则" : "编辑规则")
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("保存") { save() }
                        .disabled(pattern.isEmpty || !regexValid)
                }
            }
            .onAppear {
                guard let rule else { return }
                name = rule.name; pattern = rule.pattern
                replacement = rule.replacement; isRegex = rule.isRegex
                enabled = rule.enabled
                globalScope = rule.bookId.isEmpty; bookId = rule.bookId
            }
        }
    }

    private func save() {
        if let rule {
            rule.name = name; rule.pattern = pattern
            rule.replacement = replacement; rule.isRegex = isRegex
            rule.enabled = enabled
            rule.bookId = globalScope ? "" : bookId
        } else {
            let created = ReplaceRule(name: name, pattern: pattern,
                                      replacement: replacement,
                                      isRegex: isRegex, enabled: enabled,
                                      bookId: globalScope ? "" : bookId)
            created.sortIndex = sortIndex
            context.insert(created)
        }
        try? context.save()
        dismiss()
    }
}
