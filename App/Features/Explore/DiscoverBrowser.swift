import SwiftUI
import UIKit
@preconcurrency import WebKit

// MARK: - 嗅探结果

struct SniffedSourcePayload: Identifiable {
    enum Kind { case book, rss, subscription }
    let id = UUID()
    let kind: Kind
    let names: [String]
    let raw: Data
    let host: String

    var title: String {
        switch kind {
        case .book: return "检测到书源"
        case .rss: return "检测到 RSS 订阅"
        case .subscription: return "检测到订阅清单"
        }
    }
}

// MARK: - 浏览器模型（含书源嗅探）

@MainActor
final class DiscoverBrowserModel: NSObject, ObservableObject, WKNavigationDelegate, WKUIDelegate {
    @Published var address: String = ""
    @Published var canGoBack = false
    @Published var canGoForward = false
    @Published var isLoading = false
    @Published var progress: Double = 0
    @Published var candidates: [URL] = []
    @Published var showCandidates = false
    @Published var confirm: SniffedSourcePayload?
    @Published var toast: String?

    let webView: WKWebView
    private var sniffedURLs: Set<String> = []
    private var observations: [NSKeyValueObservation] = []

    init(initialURL: URL?) {
        let configuration = WKWebViewConfiguration()
        configuration.defaultWebpagePreferences.allowsContentJavaScript = true
        configuration.allowsInlineMediaPlayback = true
        configuration.preferences.javaScriptCanOpenWindowsAutomatically = true
        webView = WKWebView(frame: .zero, configuration: configuration)
        super.init()
        webView.navigationDelegate = self
        webView.uiDelegate = self
        webView.allowsBackForwardNavigationGestures = true
        webView.customUserAgent = SourceWebViewSupport.mobileSafariUserAgent
        observations.append(webView.observe(\.estimatedProgress) { [weak self] webView, _ in
            Task { @MainActor in self?.progress = webView.estimatedProgress }
        })
        observations.append(webView.observe(\.url) { [weak self] webView, _ in
            Task { @MainActor in
                self?.address = webView.url?.absoluteString ?? ""
                self?.canGoBack = webView.canGoBack
                self?.canGoForward = webView.canGoForward
            }
        })
        if let initialURL {
            address = initialURL.absoluteString
            webView.load(URLRequest(url: initialURL))
        }
    }

    // MARK: 导航控制

    func go() {
        var text = address.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        if !text.contains("://") { text = "https://" + text }
        guard let url = URL(string: text), url.host != nil else {
            toast = "地址无效"
            return
        }
        webView.load(URLRequest(url: url))
    }

    func back() { if webView.canGoBack { webView.goBack() } }
    func forward() { if webView.canGoForward { webView.goForward() } }
    func reload() { webView.reload() }
    func stop() { webView.stopLoading(); isLoading = false }

    // MARK: WKNavigationDelegate

    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        if navigationAction.targetFrame == nil {
            webView.load(navigationAction.request)
            decisionHandler(.cancel)
            return
        }
        guard let scheme = navigationAction.request.url?.scheme?.lowercased() else {
            decisionHandler(.allow); return
        }
        if ["http", "https", "about", "file"].contains(scheme) {
            decisionHandler(.allow)
        } else {
            if let url = navigationAction.request.url { UIApplication.shared.open(url) }
            decisionHandler(.cancel)
        }
    }

    func webView(_ webView: WKWebView, decidePolicyFor navigationResponse: WKNavigationResponse,
                 decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void) {
        decisionHandler(.allow)
        let mime = navigationResponse.response.mimeType?.lowercased() ?? ""
        let url = navigationResponse.response.url
        let looksLikeJSON = mime.contains("json") || url?.pathExtension.lowercased() == "json"
        if looksLikeJSON, let url {
            Task { await sniff(url) }
        }
    }

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        isLoading = true
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        isLoading = false
        canGoBack = webView.canGoBack
        canGoForward = webView.canGoForward
        scanCandidates()
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        isLoading = false
        if (error as NSError).code != NSURLErrorCancelled { toast = "加载失败：\(error.localizedDescription)" }
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        isLoading = false
        if (error as NSError).code != NSURLErrorCancelled { toast = "加载失败：\(error.localizedDescription)" }
    }

    // MARK: WKUIDelegate

    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        if navigationAction.targetFrame == nil { webView.load(navigationAction.request) }
        return nil
    }

    func webView(_ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping @MainActor () -> Void) {
        SourceWebViewSupport.presentAlert(from: webView, message: message, completion: completionHandler)
    }

    func webView(_ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping @MainActor (Bool) -> Void) {
        SourceWebViewSupport.presentConfirm(from: webView, message: message, completion: completionHandler)
    }

    func webView(_ webView: WKWebView, runJavaScriptTextInputPanelWithPrompt prompt: String,
                 defaultText: String?, initiatedByFrame frame: WKFrameInfo,
                 completionHandler: @escaping @MainActor (String?) -> Void) {
        SourceWebViewSupport.presentPrompt(from: webView, prompt: prompt, defaultText: defaultText, completion: completionHandler)
    }

    // MARK: 嗅探

    /// 扫描当前页面里的书源/订阅链接（.json 后缀或文案含书源/订阅/source）。
    private func scanCandidates() {
        let js = """
        Array.from(document.querySelectorAll('a[href]'))
          .map(a => ({ h: a.href, t: (a.textContent || '').trim() }))
          .filter(x => /\\.json(\\?|#|$)/i.test(x.h) || /书源|订阅源|source/i.test(x.t))
          .slice(0, 60)
        """
        webView.evaluateJavaScript(js) { [weak self] value, _ in
            guard let rows = value as? [[String: Any]] else { return }
            let urls = rows.compactMap { $0["h"] as? String }
                .compactMap { URL(string: $0) }
                .filter { $0.scheme?.hasPrefix("http") == true }
            Task { @MainActor in
                self?.candidates = Array(Set(urls)).sorted { $0.absoluteString < $1.absoluteString }
            }
        }
    }

    func sniff(_ url: URL) async {
        guard !sniffedURLs.contains(url.absoluteString) else { return }
        sniffedURLs.insert(url.absoluteString)
        guard let data = try? await fetch(url), let payload = Self.parse(data, from: url) else { return }
        confirm = payload
    }

    func forceSniff(_ url: URL) async {
        sniffedURLs.remove(url.absoluteString)
        await sniff(url)
    }

    private func fetch(_ url: URL) async throws -> Data {
        var request = URLRequest(url: url)
        request.setValue(SourceWebViewSupport.mobileSafariUserAgent, forHTTPHeaderField: "User-Agent")
        let cookies = await withCheckedContinuation { continuation in
            webView.configuration.websiteDataStore.httpCookieStore.getAllCookies { continuation.resume(returning: $0) }
        }
        let host = url.host ?? ""
        let applicable = cookies.filter { cookie in
            let domain = cookie.domain.hasPrefix(".") ? String(cookie.domain.dropFirst()) : cookie.domain
            return host == domain || host.hasSuffix("." + domain)
        }
        if !applicable.isEmpty {
            request.setValue(applicable.map { "\($0.name)=\($0.value)" }.joined(separator: "; "), forHTTPHeaderField: "Cookie")
        }
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            throw URLError(.badServerResponse)
        }
        return data
    }

    /// 书源（单对象/数组/gzip/UTF-16/GB18030）与 RSS 订阅/订阅清单全覆盖。
    static func parse(_ data: Data, from url: URL) -> SniffedSourcePayload? {
        let host = url.host ?? ""
        if let inspection = try? BookSourceImporter().inspect(data), !inspection.sources.isEmpty {
            return SniffedSourcePayload(kind: .book, names: inspection.sources.map(\.bookSourceName), raw: data, host: host)
        }
        if let payload = try? RSSSourceImporter().decode(data) {
            if !payload.sources.isEmpty {
                return SniffedSourcePayload(kind: .rss, names: payload.sources.map(\.sourceName), raw: data, host: host)
            }
            if !payload.subscriptionURLs.isEmpty {
                return SniffedSourcePayload(kind: .subscription, names: payload.subscriptionURLs, raw: data, host: host)
            }
        }
        return nil
    }

    /// 用户在确认弹框点「导入」后走既有导入管线（含校验/去重/订阅递归）。
    func commitConfirm() async {
        guard let payload = confirm else { return }
        confirm = nil
        let normalized = (try? BookSourceImporter().normalizedData(payload.raw)) ?? payload.raw
        let text = String(decoding: normalized, as: UTF8.self)
        switch payload.kind {
        case .book:
            let library = SourceLibraryModel.live()
            await library.importText(text)
            toast = library.notice.map { "\($0.title)：\($0.detail)" } ?? "书源导入已提交"
        case .rss, .subscription:
            let rss = RSSLibraryModel.live()
            if let error = await rss.importText(text) {
                toast = error
            } else {
                toast = "RSS 订阅导入完成"
            }
        }
    }
}

// MARK: - WebView 表面

private struct BrowserSurface: UIViewRepresentable {
    let model: DiscoverBrowserModel
    func makeUIView(context: Context) -> WKWebView { model.webView }
    func updateUIView(_ webView: WKWebView, context: Context) {}
}

// MARK: - 浏览器视图（替换原 SFSafariViewController 实现，签名兼容旧调用点）

struct ReadingWebBrowser: View {
    let url: URL?
    let close: () -> Void
    @StateObject private var model: DiscoverBrowserModel

    init(url: URL?, close: @escaping () -> Void) {
        self.url = url
        self.close = close
        _model = StateObject(wrappedValue: DiscoverBrowserModel(initialURL: url))
    }

    // v2-k：Safari 式浏览器 chrome——顶部胶囊地址栏+刷新，底部玻璃工具栏（后退/前进/分享/嗅探chip），
    // 空白起始页占位，全屏呈现由调用方 fullScreenCover 负责。
    private var topBar: some View {
        HStack(spacing: 12) {
            Button(action: close) {
                Image(systemName: "xmark.circle.fill")
                    .font(.system(size: 22))
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(MohaiJellyButtonStyle())
            .accessibilityLabel("关闭浏览器")
            HStack(spacing: 8) {
                Image(systemName: model.webView.url?.scheme == "https" ? "lock.fill" : "globe")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(.secondary)
                TextField("搜索或输入网址", text: $model.address)
                    .textInputAutocapitalization(.never)
                    .disableAutocorrection(true)
                    .keyboardType(.URL)
                    .submitLabel(.go)
                    .onSubmit { model.go() }
                if !model.address.isEmpty {
                    Button { model.address = "" } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 14))
                            .foregroundStyle(.tertiary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("清空地址")
                }
            }
            .padding(.horizontal, 12).padding(.vertical, 9)
            .mohaiGlass(cornerRadius: 999)
            Button { model.isLoading ? model.stop() : model.reload() } label: {
                Image(systemName: model.isLoading ? "xmark" : "arrow.clockwise")
                    .font(.system(size: 17, weight: .medium))
                    .frame(width: 28, height: 28)
            }
            .buttonStyle(MohaiJellyButtonStyle())
            .disabled(model.webView.url == nil && !model.isLoading)
            .accessibilityLabel(model.isLoading ? "停止加载" : "重新载入")
        }
        .padding(.horizontal, 14).padding(.vertical, 8)
    }

    private var bottomBar: some View {
        HStack(spacing: 0) {
            browserTabButton("chevron.backward", label: "后退", disabled: !model.canGoBack) { model.back() }
            browserTabButton("chevron.forward", label: "前进", disabled: !model.canGoForward) { model.forward() }
            ReadingShareLink(item: model.webView.url ?? URL(string: "https://example.com")!) {
                Image(systemName: "square.and.arrow.up")
                    .font(.system(size: 19, weight: .regular))
                    .frame(maxWidth: .infinity, minHeight: 32)
                    .contentShape(Rectangle())
            }
            .disabled(model.webView.url == nil)
            .accessibilityLabel("分享当前页面")
            Button { model.showCandidates = true } label: {
                HStack(spacing: 5) {
                    Image(systemName: "dot.radiowaves.left.and.right")
                    Text("\(model.candidates.count)")
                }
                .font(.system(size: 14, weight: .medium))
                .padding(.horizontal, 12).padding(.vertical, 7)
                .mohaiGlass(cornerRadius: 999, tint: model.candidates.isEmpty ? nil : ReadingTheme.accent.opacity(0.25))
            }
            .buttonStyle(MohaiJellyButtonStyle())
            .disabled(model.candidates.isEmpty)
            .frame(maxWidth: .infinity)
            .accessibilityLabel("嗅探到的书源链接")
            .sheet(isPresented: $model.showCandidates) {
                NavigationView {
                    List(model.candidates, id: \.absoluteString) { url in
                        Button {
                            model.showCandidates = false
                            Task { await model.forceSniff(url) }
                        } label: {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(url.host ?? "").font(.subheadline.weight(.medium))
                                Text(url.absoluteString).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                            }
                        }
                    }
                    .navigationTitle("嗅探到的链接")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .topBarTrailing) {
                            Button("关闭") { model.showCandidates = false }
                        }
                    }
                }
            }
        }
        .padding(.horizontal, 10).padding(.vertical, 8)
        .mohaiGlass(cornerRadius: 0)
    }

    private func browserTabButton(_ symbol: String, label: String, disabled: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 19, weight: .regular))
                .frame(maxWidth: .infinity, minHeight: 32)
                .contentShape(Rectangle())
        }
        .buttonStyle(MohaiJellyButtonStyle())
        .disabled(disabled)
        .accessibilityLabel(label)
    }

    private var startPlaceholder: some View {
        VStack(spacing: 10) {
            Image(systemName: "globe")
                .font(.system(size: 44, weight: .light))
                .foregroundStyle(.tertiary)
            Text("输入网址或书源 JSON 链接开始浏览")
                .font(.subheadline).foregroundStyle(.secondary)
            Text("点进 .json 书源链接会自动弹出导入确认")
                .font(.caption).foregroundStyle(.tertiary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(ReadingTheme.canvas)
    }

    var body: some View {
        VStack(spacing: 0) {
            topBar
            if model.isLoading {
                ProgressView(value: model.progress)
                    .progressViewStyle(.linear)
                    .tint(ReadingTheme.accent)
            }
            BrowserSurface(model: model)
                .overlay {
                    if model.webView.url == nil && !model.isLoading { startPlaceholder }
                }
            bottomBar
        }
        .background(ReadingTheme.canvas.ignoresSafeArea())
        .sheet(item: $model.confirm) { payload in
            NavigationView {
                List {
                    Section {
                        Text(payload.host).font(.caption).foregroundStyle(.secondary)
                        ForEach(payload.names, id: \.self) { name in
                            Text(name).font(.subheadline)
                        }
                    } header: {
                        Text("\(payload.title) · \(payload.names.count) 项")
                    } footer: {
                        Text("导入前会校验格式并与现有书源去重；取消则仅浏览不导入。")
                    }
                    Section {
                        Button("导入") { Task { await model.commitConfirm() } }
                        Button("取消", role: .cancel) { model.confirm = nil }
                    }
                }
                .navigationTitle(payload.title)
                .navigationBarTitleDisplayMode(.inline)
            }
        }
        .overlay(alignment: .bottom) {
            if let toast = model.toast {
                Text(toast)
                    .font(.subheadline.weight(.medium))
                    .multilineTextAlignment(.center)
                    .lineLimit(4)
                    .foregroundStyle(ReadingTheme.onAccent)
                    .padding(.horizontal, 16).padding(.vertical, 10)
                    .mohaiGlass(cornerRadius: 18, tint: ReadingTheme.accent.opacity(0.8))
                    .padding(20)
                    .allowsHitTesting(false)
                    .task(id: toast) {
                        do { try await Task.sleep(nanoseconds: 2_500_000_000) } catch { return }
                        model.toast = nil
                    }
            }
        }
    }
}