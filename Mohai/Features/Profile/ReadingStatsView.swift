import SwiftUI
import SwiftData
import Charts

struct ReadingStatsView: View {
    @Query private var stats: [ReadingStat]
    @AppStorage("themeId") private var themeId = "xuanzhi"
    @Environment(\.colorScheme) private var colorScheme
    private var theme: ReadingTheme {
        ReadingTheme.resolved(themeId, dark: colorScheme == .dark)
    }
    private var totalSeconds: Int { stats.reduce(0) { $0 + $1.seconds } }
    private var totalChars: Int { stats.reduce(0) { $0 + $1.chars } }
    private var streak: Int {
        let days = Set(stats.filter { $0.seconds > 0 }.map {
            Calendar.current.startOfDay(for: $0.day)
        })
        var count = 0
        var day = Calendar.current.startOfDay(for: .now)
        if !days.contains(day) {
            day = Calendar.current.date(byAdding: .day, value: -1, to: day)!
        }
        while days.contains(day) {
            count += 1
            day = Calendar.current.date(byAdding: .day, value: -1, to: day)!
        }
        return count
    }
    private var last30: [(day: Date, minutes: Double)] {
        let cal = Calendar.current
        let today = cal.startOfDay(for: .now)
        return (0..<30).reversed().map { offset in
            let day = cal.date(byAdding: .day, value: -offset, to: today)!
            let seconds = stats.filter {
                cal.isDate($0.day, inSameDayAs: day)
            }.reduce(0) { $0 + $1.seconds }
            return (day, Double(seconds) / 60)
        }
    }

    var body: some View {
        List {
            if stats.isEmpty {
                Section {
                    Text("还没有阅读记录，去书架挑一本吧")
                        .foregroundStyle(.secondary)
                }
            }
            Section {
                HStack(spacing: 16) {
                    card("\(totalSeconds / 3600) 小时 \(totalSeconds % 3600 / 60) 分",
                         "累计时长")
                    Divider().frame(height: 36)
                    card(String(format: "%.1f 万字", Double(totalChars) / 10000),
                         "累计字数")
                    Divider().frame(height: 36)
                    card("\(streak) 天", "连续阅读")
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 6)
            }
            Section("最近 30 天") {
                Chart(last30, id: \.day) { item in
                    BarMark(x: .value("日期", item.day, unit: .day),
                            y: .value("分钟", item.minutes))
                        .foregroundStyle(
                            Calendar.current.isDateInToday(item.day)
                                ? theme.foreground : theme.foreground.opacity(0.35))
                }
                .chartXAxis {
                    AxisMarks(values: .stride(by: .day, count: 5)) {
                        AxisValueLabel(format: .dateTime.day())
                    }
                }
                .frame(height: 180)
            }
            Section("本月小结") {
                let cal = Calendar.current
                let month = stats.filter {
                    cal.isDate($0.day, equalTo: .now, toGranularity: .month)
                }
                let days = Set(month.map {
                    cal.startOfDay(for: $0.day)
                }).count
                let seconds = month.reduce(0) { $0 + $1.seconds }
                let byDay = Dictionary(grouping: month) {
                    cal.startOfDay(for: $0.day)
                }.values.map { $0.reduce(0) { $0 + $1.seconds } }
                LabeledContent("本月阅读天数", value: "\(days) 天")
                LabeledContent("日均时长",
                               value: days > 0
                                   ? "\(seconds / days / 60) 分钟" : "0 分钟")
                LabeledContent("最长单日",
                               value: "\((byDay.max() ?? 0) / 60) 分钟")
            }
        }
        .navigationTitle("阅读统计")
    }

    private func card(_ value: String, _ label: String) -> some View {
        VStack(spacing: 3) {
            Text(value).font(.title3.weight(.bold))
            Text(label).font(.caption).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity)
    }
}
