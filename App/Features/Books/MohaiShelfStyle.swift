import SwiftUI

/// 墨海书架/详情视觉定版：暖纸内容层 + 控制层玻璃 + 果冻压感。
/// 内容层不铺玻璃；玻璃只用于卡片/按钮/工具层。
enum MohaiShelfStyle {
    static let dayPaper = Color(red: 0xF6 / 255.0, green: 0xF1 / 255.0, blue: 0xE7 / 255.0)
    static let dayInk = Color(red: 0x2B / 255.0, green: 0x26 / 255.0, blue: 0x20 / 255.0)
    static let nightPaper = Color(red: 0x10 / 255.0, green: 0x12 / 255.0, blue: 0x14 / 255.0)
    static let nightInk = Color(red: 0xC9 / 255.0, green: 0xC4 / 255.0, blue: 0xBB / 255.0)

    static func paper(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? nightPaper : dayPaper
    }

    static func ink(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? nightInk : dayInk
    }
}

/// 果冻压感：squash 1.05/0.92 spring(0.28,0.62)，回弹 spring(0.38,0.55)，clamp[0.90,1.08]。
/// 只动 transform，identity 稳定，不做 opacity/重排，避免"闪一下"。
struct MohaiJellyPress: ViewModifier {
    let isPressed: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        if reduceMotion {
            content
                .opacity(isPressed ? 0.85 : 1.0)
                .animation(.easeOut(duration: 0.12), value: isPressed)
        } else {
            content
                .scaleEffect(x: isPressed ? 1.05 : 1.0,
                             y: isPressed ? 0.92 : 1.0,
                             anchor: .center)
                .animation(isPressed ? .spring(response: 0.28, dampingFraction: 0.62)
                                     : .spring(response: 0.38, dampingFraction: 0.55),
                           value: isPressed)
        }
    }
}

struct MohaiJellyButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .modifier(MohaiJellyPress(isPressed: configuration.isPressed))
            .contentShape(Rectangle())
    }
}

/// 书架网格单元入场 stagger（G8）：opacity + offset，reduceMotion 时直出。
struct MohaiStaggerAppear: ViewModifier {
    let index: Int
    @State private var appeared = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        content
            .opacity(appeared ? 1 : 0)
            .offset(y: appeared ? 0 : 14)
            .animation(.spring(response: 0.38, dampingFraction: 0.82)
                        .delay(reduceMotion ? 0 : Double(min(index, 12)) * 0.03),
                       value: appeared)
            .onAppear { appeared = true }
    }
}

extension View {
    func mohaiStagger(index: Int) -> some View {
        modifier(MohaiStaggerAppear(index: index))
    }

    /// 液态玻璃共享面：iOS 26 真折射（自动日夜暗色变体），iOS 15–25 ultraThinMaterial + 日夜 tint + 高光描边模拟折射；
    /// ReduceTransparency 退实底。玻璃只上控制层，不上正文纸面。
    func mohaiGlass(cornerRadius: CGFloat = 20, tint: Color? = nil, interactive: Bool = false) -> some View {
        modifier(MohaiGlassSurface(cornerRadius: cornerRadius, tint: tint, interactive: interactive))
    }
}

struct MohaiGlassSurface: ViewModifier {
    var cornerRadius: CGFloat = 20
    var tint: Color? = nil
    var interactive: Bool = false
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        if reduceTransparency {
            content.background(shape.fill(Color(uiColor: .secondarySystemBackground)))
        } else if #available(iOS 26.0, *) {
            // v2-h：无 tint 时补日夜 scrim，避免空白纸面上裸玻璃发灰发虚。
            let effectiveTint = tint ?? (scheme == .dark ? Color.black.opacity(0.30) : Color.white.opacity(0.45))
            content.background(
                shape.fill(.clear)
                    .glassEffect(interactive ? .regular.tint(effectiveTint).interactive()
                                             : .regular.tint(effectiveTint),
                                 in: shape)
            )
        } else {
            content.background {
                ZStack {
                    shape.fill(.ultraThinMaterial)
                    shape.fill(scheme == .dark ? Color.black.opacity(0.35) : Color.white.opacity(0.55))
                    if let tint { shape.fill(tint) }
                    shape.strokeBorder(
                        LinearGradient(colors: scheme == .dark
                                       ? [.white.opacity(0.30), .white.opacity(0.06)]
                                       : [.white.opacity(0.85), .black.opacity(0.10)],
                                       startPoint: .topLeading, endPoint: .bottomTrailing),
                        lineWidth: 0.5)
                }
            }
        }
    }
}

/// iOS 26 GlassEffectContainer 让相邻玻璃形状融合；低版本普通 HStack。
struct MohaiGlassCapsule<Content: View>: View {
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