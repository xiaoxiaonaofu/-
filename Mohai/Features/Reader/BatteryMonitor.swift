import SwiftUI
import UIKit

final class BatteryMonitor: ObservableObject {
    @Published var level: Float = 0
    @Published var charging = false

    init() {
        UIDevice.current.isBatteryMonitoringEnabled = true
        refresh()
        NotificationCenter.default.addObserver(
            forName: UIDevice.batteryLevelDidChangeNotification,
            object: nil, queue: .main
        ) { [weak self] _ in self?.refresh() }
        NotificationCenter.default.addObserver(
            forName: UIDevice.batteryStateDidChangeNotification,
            object: nil, queue: .main
        ) { [weak self] _ in self?.refresh() }
    }

    private func refresh() {
        level = max(0, min(1, UIDevice.current.batteryLevel))
        charging = UIDevice.current.batteryState == .charging
                || UIDevice.current.batteryState == .full
    }

    var text: String { "\(Int((level * 100).rounded()))%" }
    var symbol: String {
        if charging { return "battery.100percent.bolt" }
        switch level {
        case ..<0.13: return "battery.0percent"
        case ..<0.38: return "battery.25percent"
        case ..<0.63: return "battery.50percent"
        case ..<0.88: return "battery.75percent"
        default:      return "battery.100percent"
        }
    }
}

/// 阅读页四角状态条：章节 / 页码 / 时间 / 电量，不吃触摸。
struct ReaderHUD: View {
    let chapterTitle: String
    let chapterNumber: Int
    let chapterTotal: Int
    let pageText: String
    let bookPercent: String
    let foreground: Color
    let isDark: Bool
    var visible: Bool = true

    @StateObject private var battery = BatteryMonitor()
    private static let clock: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "HH:mm"
        return f
    }()

    private var numFont: Font {
        .system(size: 11, weight: .medium, design: .rounded)
    }
    private var subFont: Font {
        .system(size: 10, weight: .regular, design: .rounded)
    }

    var body: some View {
        VStack {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(chapterTitle).font(numFont).lineLimit(1)
                    Text("第 \(chapterNumber) / \(chapterTotal) 章")
                        .font(subFont).opacity(0.7)
                }
                Spacer(minLength: 12)
                VStack(alignment: .trailing, spacing: 2) {
                    Text(pageText).font(numFont)
                    Text("已读 \(bookPercent)").font(subFont).opacity(0.7)
                }
            }
            Spacer()
            HStack(alignment: .bottom) {
                TimelineView(.periodic(from: .now, by: 20)) { ctx in
                    Text(Self.clock.string(from: ctx.date)).font(numFont)
                }
                Spacer(minLength: 12)
                HStack(spacing: 3) {
                    Image(systemName: battery.symbol)
                        .font(.system(size: 10, weight: .semibold))
                    Text(battery.text).font(numFont)
                }
            }
        }
        .monospacedDigit()
        .foregroundStyle(foreground.opacity(isDark ? 0.72 : 0.55))
        .padding(.horizontal, 20)
        .padding(.top, 6)
        .padding(.bottom, 8)
        .opacity(visible ? 1 : 0)
        .animation(.easeInOut(duration: 0.18), value: visible)
        .allowsHitTesting(false)
    }
}
