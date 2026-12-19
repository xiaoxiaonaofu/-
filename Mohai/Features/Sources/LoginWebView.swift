import SwiftUI
import WebKit

/// 书源登录页。
/// 说明：SFSafariViewController 的 Cookie 在 Safari 的独立存储里，
/// App 读不到、也带不上请求，所以这里用 WKWebView：
/// 登录完成后从 WKHTTPCookieStore 取 Cookie 并持久化，
/// 之后该书源的请求自动带 Cookie 头。
struct LoginWebView: UIViewRepresentable {
    let url: URL
    let sourceId: String
    var onCookiesSaved: ((Int) -> Void)? = nil

    func makeUIView(context: Context) -> WKWebView {
        let webView = WKWebView()
        webView.navigationDelegate = context.coordinator
        webView.load(URLRequest(url: url))
        return webView
    }

    func updateUIView(_ webView: WKWebView, context: Context) {}

    func makeCoordinator() -> Coordinator {
        Coordinator(sourceId: sourceId, onCookiesSaved: onCookiesSaved)
    }

    final class Coordinator: NSObject, WKNavigationDelegate {
        let sourceId: String
        var onCookiesSaved: ((Int) -> Void)?

        init(sourceId: String, onCookiesSaved: ((Int) -> Void)?) {
            self.sourceId = sourceId
            self.onCookiesSaved = onCookiesSaved
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            saveCookies()
        }

        /// 取全部 Cookie 拼成 Cookie 头持久化（按书源隔离）。
        func saveCookies() {
            WKWebsiteDataStore.default().httpCookieStore.getAllCookies { [sourceId, onCookiesSaved] cookies in
                guard !cookies.isEmpty else { return }
                let header = cookies.map { "\($0.name)=\($0.value)" }
                    .joined(separator: "; ")
                CookieStore.save(cookieHeader: header, for: sourceId)
                onCookiesSaved?(cookies.count)
            }
        }
    }
}

/// 登录页容器：标题 + 完成按钮，关掉时再存一次 Cookie。
struct SourceLoginView: View {
    let source: BookSource
    let loginURL: URL
    @Environment(\.dismiss) private var dismiss
    @State private var savedCount = 0

    var body: some View {
        NavigationStack {
            LoginWebView(url: loginURL, sourceId: source.id) { count in
                savedCount = count
            }
            .navigationTitle("登录 · \(source.name)")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
            .safeAreaInset(edge: .bottom) {
                Text(savedCount > 0
                     ? "已保存 \(savedCount) 个 Cookie，之后该书源请求自动带上"
                     : "在页面里完成登录，Cookie 会自动保存到本地")
                    .font(.caption).foregroundStyle(.secondary)
                    .padding(.vertical, 8)
                    .frame(maxWidth: .infinity)
                    .background(.bar)
            }
        }
    }
}
