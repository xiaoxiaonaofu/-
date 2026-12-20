import SwiftUI
import UIKit

/// 阅读主题：宣纸 / 墨夜 + 4 套护眼配色。
struct ReadingTheme: Identifiable, Hashable, Sendable {
    let id: String
    let name: String
    let background: Color
    let foreground: Color
    let isDark: Bool

    static let all: [ReadingTheme] = [
        ReadingTheme(id: "xuanzhi", name: "宣纸",
                     background: Color(hex: 0xF7F3EA), foreground: Color(hex: 0x2B2622), isDark: false),
        ReadingTheme(id: "moye", name: "墨夜",
                     background: Color(hex: 0x121212), foreground: Color(hex: 0xC9C4BC), isDark: true),
        ReadingTheme(id: "qingzhu", name: "青竹",
                     background: Color(hex: 0xE8EFE6), foreground: Color(hex: 0x26332A), isDark: false),
        ReadingTheme(id: "mifen", name: "米粉",
                     background: Color(hex: 0xF6EBDD), foreground: Color(hex: 0x3A2E24), isDark: false),
        ReadingTheme(id: "wulan", name: "雾蓝",
                     background: Color(hex: 0xE6ECF2), foreground: Color(hex: 0x24313D), isDark: false),
        ReadingTheme(id: "yeqing", name: "夜青",
                     background: Color(hex: 0x10181C), foreground: Color(hex: 0xB9C6CC), isDark: true),
    ]

    static func named(_ id: String) -> ReadingTheme {
        all.first { $0.id == id } ?? all[0]
    }

    static let autoId = "auto"
    static var autoLightId: String {
        UserDefaults.standard.string(forKey: "autoLightThemeId") ?? "xuanzhi"
    }
    static var autoDarkId: String {
        UserDefaults.standard.string(forKey: "autoDarkThemeId") ?? "moye"
    }
    static func resolved(_ id: String, dark: Bool) -> ReadingTheme {
        guard id == autoId else { return named(id) }
        return named(dark ? autoDarkId : autoLightId)
    }
}

extension Color {
    init(hex: UInt32) {
        self.init(
            red: Double((hex >> 16) & 0xFF) / 255,
            green: Double((hex >> 8) & 0xFF) / 255,
            blue: Double(hex & 0xFF) / 255
        )
    }
}

enum Motion {
    /// G组：尊重系统「减弱动态效果」——开启时全部降为短淡入，无弹跳/位移感。
    static var reduceMotion: Bool { UIAccessibility.isReduceMotionEnabled }
    /// 全局动效：0.25~0.35s spring，禁止过度弹跳。
    static var standard: Animation {
        reduceMotion ? .easeOut(duration: 0.12)
                     : .spring(duration: 0.3, bounce: 0.12)
    }
    static var gentle: Animation {
        reduceMotion ? .easeOut(duration: 0.12)
                     : .spring(duration: 0.35, bounce: 0.05)
    }
    /// v1.0 翻页：慢+顺，不打断。覆盖/平移 0.32s。
    static var turn: Animation { reduceMotion ? .easeOut(duration: 0.12) : .easeOut(duration: 0.32) }
    /// v1.5 连点积压快进：队列非空时用短时长快速消化，避免连点发 lag。
    static var fastTurn: Animation { reduceMotion ? .easeOut(duration: 0.08) : .easeOut(duration: 0.12) }
    static var fadeTurn: Animation { reduceMotion ? .easeOut(duration: 0.12) : .easeInOut(duration: 0.28) }
    /// 阅读菜单弹簧（原 0.38/0.82 原样保留，reduce 时降级）。
    static var menu: Animation {
        reduceMotion ? .easeOut(duration: 0.12)
                     : .spring(response: 0.38, dampingFraction: 0.82)
    }
}

/// Liquid Glass 兼容层：iOS 26+ 用真实 glassEffect，低版本用 ultraThinMaterial 兜底。
/// 同一屏幕玻璃层不超过 2 层：内容在下，控件浮在上。
struct GlassSurface: ViewModifier {
    var cornerRadius: CGFloat = 20
    var tint: Color? = nil
    var interactive: Bool = false

    func body(content: Content) -> some View {
        if #available(iOS 26.0, *) {
            content.glassEffect(
                interactive
                    ? .regular.tint(tint ?? .clear).interactive()
                    : .regular.tint(tint ?? .clear),
                in: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
            )
        } else {
            content
                .background(.ultraThinMaterial,
                            in: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                        .strokeBorder(.white.opacity(0.25), lineWidth: 0.5)
                )
        }
    }
}

extension View {
    func glassSurface(cornerRadius: CGFloat = 20, tint: Color? = nil,
                      interactive: Bool = false) -> some View {
        modifier(GlassSurface(cornerRadius: cornerRadius, tint: tint, interactive: interactive))
    }
}

/// 玻璃胶囊容器：iOS 26+ 用 GlassEffectContainer 让相邻玻璃形状融合，低版本普通 HStack。
struct GlassCapsule<Content: View>: View {
    var spacing: CGFloat = 6
    @ViewBuilder var content: () -> Content

    var body: some View {
        if #available(iOS 26.0, *) {
            GlassEffectContainer(spacing: spacing) {
                HStack(spacing: spacing) { content() }
            }
        } else {
            HStack(spacing: spacing) { content() }
        }
    }
}
