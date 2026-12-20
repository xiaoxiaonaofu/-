import SwiftUI

/// 书封：有封面图用图，没有就用主色渐变 + 竖排书名（假数据阶段）。
struct BookCover: View {
    let book: Book
    var width: CGFloat = 96

    var body: some View {
        let height = width * 1.4
        ZStack {
            if book.coverURL.hasPrefix("/"),
               let local = UIImage(contentsOfFile: book.coverURL) {
                Image(uiImage: local).resizable().scaledToFill()
            } else if let url = URL(string: book.coverURL), !book.coverURL.isEmpty {
                AsyncImage(url: url) { image in
                    image.resizable().scaledToFill()
                } placeholder: {
                    gradient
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
        .frame(width: width, height: height)
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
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
                    .buttonStyle(.borderedProminent)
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
                ProgressView()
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
