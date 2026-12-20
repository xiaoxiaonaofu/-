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

/// 阅读页四角状态条：书页的页眉页脚，极轻，不吃触摸。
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
    @AppStorage("hudTopOffset") private var topOffset = 6.0
    @AppStorage("hudBottomOffset") private var bottomOffset = 0.0
    private var topBand: CGFloat {
        let window = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap(\.windows).first { $0.isKeyWindow }
        return window?.safeAreaInsets.top ?? 59
    }
    private static let clock: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "HH:mm"
        return f
    }()

    private var mainOpacity: Double { isDark ? 0.75 : 0.62 }
    private var subOpacity: Double { isDark ? 0.50 : 0.40 }
    private var mainFont: Font {
        .system(size: 12, weight: .semibold, design: .rounded)
    }
    private var subFont: Font {
        .system(size: 10, weight: .regular, design: .rounded)
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(chapterTitle).font(mainFont).lineLimit(1)
                        .foregroundStyle(foreground.opacity(mainOpacity))
                    Text("第 \(chapterNumber) / \(chapterTotal) 章")
                        .font(subFont)
                        .foregroundStyle(foreground.opacity(subOpacity))
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                Spacer().frame(width: 150)
                VStack(alignment: .trailing, spacing: 2) {
                    Text(pageText).font(mainFont).lineLimit(1)
                        .foregroundStyle(foreground.opacity(mainOpacity))
                    Text(bookPercent).font(subFont)
                        .foregroundStyle(foreground.opacity(subOpacity))
                }
                .frame(maxWidth: .infinity, alignment: .trailing)
            }
            .padding(.horizontal, 20)
            .frame(height: max(topBand, 44), alignment: .center)
            .offset(y: topOffset)
            .ignoresSafeArea(edges: .top)
            Spacer()
            HStack(alignment: .bottom) {
                TimelineView(.periodic(from: .now, by: 20)) { ctx in
                    Text(Self.clock.string(from: ctx.date)).font(mainFont)
                        .foregroundStyle(foreground.opacity(mainOpacity))
                }
                Spacer(minLength: 12)
                BatteryBadge(level: battery.level,
                             charging: battery.charging,
                             tint: foreground.opacity(mainOpacity))
                    .font(mainFont)
            }
            .padding(.horizontal, 20)
            .padding(.bottom, 6 + bottomOffset)
        }
        .tracking(0.3)
        .monospacedDigit()
        .opacity(visible ? 1 : 0)
        .offset(y: visible ? 0 : -8)  // G5 HUD 淡入下滑
        .animation(Motion.gentle, value: visible)
        .allowsHitTesting(false)
    }
}

struct BatteryBadge: View {
    let level: Float
    let charging: Bool
    let tint: Color

    var body: some View {
        HStack(spacing: 5) {
            ZStack(alignment: .leading) {
                RoundedRectangle(cornerRadius: 2.5)
                    .stroke(tint.opacity(0.45), lineWidth: 0.8)
                    .frame(width: 18, height: 9)
                RoundedRectangle(cornerRadius: 1.2)
                    .fill(fillColor)
                    .frame(width: max(1.5, 16 * CGFloat(level)),
                           height: 6.4)
                    .padding(.leading, 1)
            }
            .overlay(alignment: .trailing) {
                Capsule()
                    .fill(tint.opacity(0.45))
                    .frame(width: 1.4, height: 3.6)
                    .offset(x: 2.2)
            }
            Text("\(Int((level * 100).rounded()))%")
                .foregroundStyle(tint)
        }
    }

    private var fillColor: Color {
        if charging { return .green }
        if level < 0.2 { return .red }
        if level < 0.5 { return .orange }
        return tint
    }
}
