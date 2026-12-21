import SwiftUI
import UIKit
/// v3.3 封面相对路径：绝对路径含容器UUID，覆盖安装UUID变封面全丢。
/// 存 "covers/xxx.jpg"，显示时拼当前Documents；旧绝对路径取文件名兜底。
enum CoverStore {
    static func image(for coverURL: String) -> UIImage? {
        guard !coverURL.isEmpty, !coverURL.hasPrefix("http") else { return nil }
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let rel = coverURL.hasPrefix("/") ? "covers/" + (coverURL as NSString).lastPathComponent : coverURL
        return UIImage(contentsOfFile: docs.appendingPathComponent(rel).path)
    }
}

/// 书封：有封面图用图，没有就用主色渐变 + 竖排书名（假数据阶段）。
struct BookCover: View {
    let book: Book
    var width: CGFloat = 96
    @State private var appeared = false
    @State private var specular: CGFloat = -1

    var body: some View {
        let height = width * 1.4
        ZStack {
            if let local = CoverStore.image(for: book.coverURL) {
                Image(uiImage: local).resizable().scaledToFill()
            } else if let url = URL(string: book.coverURL), !book.coverURL.isEmpty {
                AsyncImage(url: url, transaction: Transaction(
                    animation: Motion.reduceMotion ? nil : Motion.gentle)) { phase in
                    switch phase {
                    case .success(let image):
                        image.resizable().scaledToFill()
                            .transition(.opacity)   // G2 blur-up 淡入
                    default:
                        ZStack { gradient; SkeletonShimmer() }  // G7 骨架
                    }
                }
            } else {
                gradient
                VStack(spacing: 6) {
                    Text(book.title)
                        .font(.system(size: width * 0.16, weight: .semibold, design: .serif))
                        .foregroundStyle(.white)
                        .multilineTextAlignment(.center)
                        .lineLimit(3)
                    Rectangle().fill(.white.opacity(0.5))
                        .frame(width: width * 0.3, height: 1)
                    Text(book.author)
                        .font(.system(size: width * 0.1, design: .serif))
                        .foregroundStyle(.white.opacity(0.85))
                }
                .padding(width * 0.1)
            }
        }
        .overlay {   // G2 按压/入场光泽扫过（静态渐变位移，不重绘内容）
            LinearGradient(colors: [.clear, .white.opacity(0.28), .clear],
                           startPoint: .topLeading, endPoint: .bottomTrailing)
                .offset(x: specular * width * 1.6)
                .allowsHitTesting(false)
        }
        .frame(width: width, height: height)
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .opacity(appeared ? 1 : 0.4)
        .onAppear {
            withAnimation(Motion.gentle) { appeared = true }
            guard !Motion.reduceMotion else { return }
            withAnimation(.easeOut(duration: 0.9).delay(0.15)) { specular = 1 }
        }
        .shadow(color: .black.opacity(0.18), radius: 8, y: 4)
    }

    private var gradient: some View {
        LinearGradient(
            colors: [Color(hex: book.accentHex),
                     Color(hex: book.accentHex).opacity(0.65)],
            startPoint: .topLeading, endPoint: .bottomTrailing
        )
    }
}

/// 空状态玻璃卡片。
struct GlassEmptyState: View {
    let icon: String
    let title: String
    let message: String
    var actionTitle: String? = nil
    var action: (() -> Void)? = nil

    var body: some View {
        VStack(spacing: 14) {
            Image(systemName: icon)
                .font(.system(size: 40, weight: .light))
                .foregroundStyle(.secondary)
            Text(title)
                .font(.title3.weight(.semibold))
            Text(message)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            if let actionTitle, let action {
                Button(actionTitle, action: action)
                    .buttonStyle(PressableProminentButtonStyle())
                    .padding(.top, 4)
            }
        }
        .padding(28)
        .frame(maxWidth: 340)
        .glassSurface(cornerRadius: 28)
    }
}

/// 可重试的玻璃 toast。
struct GlassToast: View {
    let message: String
    var retry: (() -> Void)? = nil

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
            Text(message)
                .font(.subheadline)
                .lineLimit(2)
            if let retry {
                Button("重试", action: retry)
                    .font(.subheadline.weight(.semibold))
            }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 12)
        .glassSurface(cornerRadius: 20, interactive: true)
        .shadow(color: .black.opacity(0.15), radius: 12, y: 6)
    }
}

/// 三态容器：loading / empty / error / content。
enum LoadState<T> {
    case loading
    case empty
    case error(String)
    case content(T)
}

struct StateView<T, Content: View>: View {
    let state: LoadState<T>
    var retry: (() -> Void)? = nil
    @ViewBuilder var content: (T) -> Content

    var body: some View {
        switch state {
        case .loading:
            VStack(spacing: 12) {
                SkeletonShimmer().frame(width: 180, height: 14)
                    .clipShape(Capsule())
                SkeletonShimmer().frame(width: 120, height: 14)
                    .clipShape(Capsule())
                Text("加载中…").font(.subheadline).foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        case .empty:
            GlassEmptyState(icon: "tray", title: "这里还空着",
                            message: "没有内容时，它会安静地等在这里。")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        case .error(let message):
            VStack {
                Spacer()
                GlassToast(message: message, retry: retry)
                Spacer()
            }
            .frame(maxWidth: .infinity)
        case .content(let value):
            content(value)
        }
    }
}

/// G7 骨架屏 shimmer：静态渐变 mask 位移，reduceMotion 时静止。
struct SkeletonShimmer: View {
    @State private var phase: CGFloat = -1
    var body: some View {
        GeometryReader { geo in
            LinearGradient(colors: [.gray.opacity(0.18), .gray.opacity(0.38),
                                    .gray.opacity(0.18)],
                           startPoint: .leading, endPoint: .trailing)
                .offset(x: phase * geo.size.width)
                .frame(width: geo.size.width * 2)
        }
        .clipped()
        .onAppear {
            guard !Motion.reduceMotion else { phase = 0; return }
            withAnimation(.linear(duration: 1.4).repeatForever(autoreverses: false)) {
                phase = 1
            }
        }
    }
}

/// v2.9 全 App 统一按钮反馈：按下缩放 0.96 + 变淡 + 轻触感，
/// 松手回弹。RootView 全局默认此样式；.plain/.bordered/
/// .borderedProminent 旧用法全部换成下面三个带反馈的等价样式，
/// 不再有按下去没反应的按钮。
/// v3.1 果冻按压：按下明显压扁（横0.93/纵0.86），松手弹簧回弹
/// 过冲，一按就知道点到了。只动 transform，不改 layout。
extension View {
    func jellyPress(_ pressed: Bool) -> some View {
        scaleEffect(x: pressed && !Motion.reduceMotion ? 1.05 : 1,
                    y: pressed && !Motion.reduceMotion ? 0.92 : 1)
            .animation(.spring(response: 0.28, dampingFraction: 0.62),
                       value: pressed)
    }
}

struct PressableButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .jellyPress(configuration.isPressed)
            .sensoryFeedback(.impact(weight: .light),
                             trigger: configuration.isPressed)
    }
}

/// .borderedProminent 等价物：主色底白字 + 按压反馈。
struct PressableProminentButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .padding(.horizontal, 14).padding(.vertical, 7)
            .foregroundStyle(.white)
            .background(Color(hex: 0x2E5C6B).opacity(
                configuration.isPressed ? 0.55 : 1),
                        in: Capsule())  // v3.1 恢复圆润胶囊
            .jellyPress(configuration.isPressed)
            .sensoryFeedback(.impact(weight: .light),
                             trigger: configuration.isPressed)
    }
}

/// .bordered 等价物：主色淡底 + 按压反馈。
struct PressableBorderedButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .padding(.horizontal, 14).padding(.vertical, 7)
            .background(Color(hex: 0x2E5C6B).opacity(
                configuration.isPressed ? 0.35 : 0.15),
                        in: Capsule())  // v3.1 恢复圆润胶囊
            .jellyPress(configuration.isPressed)
            .sensoryFeedback(.impact(weight: .light),
                             trigger: configuration.isPressed)
    }
}

/// G3 主色环境光：accentHex 低饱和 MeshGradient 缓慢呼吸（详情/菜单背景）。
struct AmbientGlow: View {
    let hex: UInt32
    @State private var breathe = false
    var body: some View {
        let c = Color(hex: hex)
        MeshGradient(width: 3, height: 3, points: [
            [0, 0], [0.5, 0], [1, 0],
            [0, 0.5], [0.5, 0.5], [1, 0.5],
            [0, 1], [0.5, 1], [1, 1],
        ], colors: [
            c.opacity(0.55), c.opacity(0.3), .clear,
            c.opacity(0.35), c.opacity(breathe ? 0.5 : 0.32), .clear,
            .clear, c.opacity(0.25), .clear,
        ])
        .opacity(breathe ? 0.9 : 0.7)
        .onAppear {
            guard !Motion.reduceMotion else { return }
            withAnimation(.easeInOut(duration: 6).repeatForever(autoreverses: true)) {
                breathe = true
            }
        }
        .allowsHitTesting(false)
    }
}

/// G4 极淡静态纸纹：Canvas 一次性绘制，不每帧重绘。
struct PaperNoise: View {
    var body: some View {
        Canvas { ctx, size in
            var seed: UInt64 = 0x9E3779B97F4A7C15
            func rnd() -> Double {
                seed ^= seed << 13; seed ^= seed >> 7; seed ^= seed << 17
                return Double(seed % 10000) / 10000
            }
            for _ in 0..<900 {
                let x = rnd() * size.width, y = rnd() * size.height
                ctx.fill(Path(CGRect(x: x, y: y, width: 1, height: 1)),
                         with: .color(.gray.opacity(0.05)))
            }
        }
        .allowsHitTesting(false)
    }
}
