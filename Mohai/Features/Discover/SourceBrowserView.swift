import SwiftUI
import SwiftData
import WebKit

// MARK: - 嗅探到的书源链接

/// 页面里嗅探到的一条疑似书源链接。
/// id 是实际要下载的地址（深链已换成 src 指向的 http/https 地址）。
struct SniffedSourceLink: Identifiable, Equatable {
    let id: String          // 下载地址，http/https
    let label: String       // 锚文本或域名+路径
    let displayURL: String  // 页面里的原始 href
    let isDeepLink: Bool    // legado:// / yuedu://

    var host: String { URL(string: id)?.host ?? id }

    /// legado:// / yuedu:// 深链取 src（或 url）参数，只认 http/https。
    static func deepLinkDownloadURL(_ url: URL) -> String? {
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?
            .queryItems ?? []
        guard let src = items.first(where: {
            $0.name == "src" || $0.name == "url"
        })?.value, !src.isEmpty,
              let srcURL = URL(string: src),
              let scheme = srcURL.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              srcURL.host != nil else { return nil }
        return src
    }

    static func isJSONURL(_ url: URL) -> Bool {
        url.pathExtension.lowercased() == "json"
    }

    /// 嗅探过滤：.json 结尾 / href 含 source、bookSource、yuedu、legado /
    /// 锚文本含「书源」「导入」/ legado://、yuedu:// 深链。
    static func make(href: String, text: String) -> SniffedSourceLink? {
        guard let url = URL(string: href),
              let scheme = url.scheme?.lowercased() else { return nil }
        let anchor = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if scheme == "legado" || scheme == "yuedu" {
            guard let download = deepLinkDownloadURL(url) else { return nil }
            return SniffedSourceLink(
                id: download,
                label: anchor.isEmpty ? "深链书源" : anchor,
                displayURL: href, isDeepLink: true)
        }
        guard scheme == "http" || scheme == "https", url.host != nil
        else { return nil }
        let lower = href.lowercased()
        let matched = isJSONURL(url)
            || lower.contains("source") || lower.contains("booksource")
            || lower.contains("yuedu") || lower.contains("legado")
            || anchor.contains("书源") || anchor.contains("导入")
        guard matched else { return nil }
        let fallback = (url.host ?? "") + url.path
        return SniffedSourceLink(
            id: href,
            label: anchor.isEmpty ? fallback : anchor,
            displayURL: href, isDeepLink: false)
    }
}

// MARK: - 浏览器模型

struct BrowserIntercept: Equatable {
    let id = UUID()
    let link: SniffedSourceLink
}

struct BrowserNotice: Equatable {
    let id = UUID()
    let message: String
}

struct BrowserFinished: Equatable {
    let id = UUID()
    let urlString: String
}

/// WKWebView 持有者：导航状态、嗅探结果、拦截事件都发布给 SwiftUI。
/// 嗅探只读 DOM（querySelectorAll 读 href/文本），不注入点击、不改页面。
@MainActor
final class SourceBrowserModel: ObservableObject {
    @Published var canGoBack = false
    @Published var canGoForward = false
    @Published var isLoading = false
    @Published var progress: Double = 0
    @Published var currentURLString = ""
    @Published var sniffedLinks: [SniffedSourceLink] = []
    /// F2 正文嗅探：页面正文就是书源 JSON 时的原文（2KB 预检通过才填）。
    @Published var bodySourceJSON: String?
    @Published var intercept: BrowserIntercept?
    @Published var notice: BrowserNotice?
    @Published var finished: BrowserFinished?

    let webView: WKWebView
    private let coordinator = Coordinator()
    private var observations: [NSKeyValueObservation] = []
    private var lastInterceptID = ""
    private var lastInterceptAt = Date.distantPast

    init() {
        let config = WKWebViewConfiguration()
        // 明确用默认数据存储：登录态/Cookie 与书源登录页共用一份
        config.websiteDataStore = WKWebsiteDataStore.default()
        webView = WKWebView(frame: .zero, configuration: config)
        coordinator.model = self
        webView.navigationDelegate = coordinator
        webView.uiDelegate = coordinator
        observations = [
            webView.observe(\.estimatedProgress, options: [.new]) {
                [weak self] view, _ in
                let value = view.estimatedProgress
                DispatchQueue.main.async { self?.progress = value }
            },
            webView.observe(\.isLoading, options: [.new]) {
                [weak self] view, _ in
                let value = view.isLoading
                DispatchQueue.main.async { self?.isLoading = value }
            },
            webView.observe(\.canGoBack, options: [.new]) {
                [weak self] view, _ in
                let value = view.canGoBack
                DispatchQueue.main.async { self?.canGoBack = value }
            },
            webView.observe(\.canGoForward, options: [.new]) {
                [weak self] view, _ in
                let value = view.canGoForward
                DispatchQueue.main.async { self?.canGoForward = value }
            },
            webView.observe(\.url, options: [.new]) { [weak self] view, _ in
                let value = view.url?.absoluteString ?? ""
                DispatchQueue.main.async {
                    if !value.isEmpty { self?.currentURLString = value }
                }
            },
        ]
    }

    func load(_ url: URL) { webView.load(URLRequest(url: url)) }
    func goBack() { webView.goBack() }
    func goForward() { webView.goForward() }
    func reload() { webView.reload() }
    func stop() { webView.stopLoading() }
    func rescan() { coordinator.scanLinks(in: webView) }

    /// 拦截事件去重：同地址 2 秒内只报一次（action/response 可能各触发一遍）。
    func emitIntercept(_ link: SniffedSourceLink) {
        let now = Date.now
        if link.id == lastInterceptID,
           now.timeIntervalSince(lastInterceptAt) < 2 { return }
        lastInterceptID = link.id
        lastInterceptAt = now
        intercept = BrowserIntercept(link: link)
    }

    func emitNotice(_ message: String) {
        notice = BrowserNotice(message: message)
    }

    final class Coordinator: NSObject, WKNavigationDelegate, WKUIDelegate {
        weak var model: SourceBrowserModel?

        func webView(_ webView: WKWebView,
                     decidePolicyFor navigationAction: WKNavigationAction,
                     decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
            guard let url = navigationAction.request.url,
                  let scheme = url.scheme?.lowercased() else {
                decisionHandler(.cancel)
                return
            }
            if scheme == "legado" || scheme == "yuedu" {
                decisionHandler(.cancel)
                if let download = SniffedSourceLink.deepLinkDownloadURL(url) {
                    model?.emitIntercept(SniffedSourceLink(
                        id: download, label: "深链书源",
                        displayURL: url.absoluteString, isDeepLink: true))
                } else {
                    model?.emitNotice("这个深链里没有可用的 src 地址，已拦截")
                }
                return
            }
            if scheme == "about" {
                decisionHandler(.allow)
                return
            }
            guard scheme == "http" || scheme == "https" else {
                decisionHandler(.cancel)
                model?.emitNotice("已拦截非 http/https 链接（\(scheme)://）")
                return
            }
            // 主框架跳 .json：不打开页面，转后台下载解析+确认导入
            let isMainFrame = navigationAction.targetFrame?.isMainFrame ?? true
            if isMainFrame, SniffedSourceLink.isJSONURL(url) {
                decisionHandler(.cancel)
                model?.emitIntercept(SniffedSourceLink(
                    id: url.absoluteString,
                    label: (url.host ?? "") + url.path,
                    displayURL: url.absoluteString, isDeepLink: false))
                return
            }
            decisionHandler(.allow)
        }

        func webView(_ webView: WKWebView,
                     decidePolicyFor navigationResponse: WKNavigationResponse,
                     decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void) {
            let response = navigationResponse.response
            if navigationResponse.isForMainFrame,
               let url = response.url,
               let scheme = url.scheme?.lowercased(),
               scheme == "http" || scheme == "https" {
                let mime = (response.mimeType ?? "").lowercased()
                // 地址没写 .json 但返回 application/json（重定向/接口）同样拦截
                if mime == "application/json" || mime.hasSuffix("+json")
                    || SniffedSourceLink.isJSONURL(url) {
                    decisionHandler(.cancel)
                    model?.emitIntercept(SniffedSourceLink(
                        id: url.absoluteString,
                        label: (url.host ?? "") + url.path,
                        displayURL: url.absoluteString, isDeepLink: false))
                    return
                }
            }
            if !navigationResponse.canShowMIMEType {
                decisionHandler(.cancel)
                model?.emitNotice("这个文件浏览器打不开，已取消加载")
                return
            }
            decisionHandler(.allow)
        }

        func webView(_ webView: WKWebView,
                     didCommit navigation: WKNavigation!) {
            // 新页面已提交，旧页面的嗅探结果作废，等 didFinish 重新扫
            model?.sniffedLinks = []
            model?.bodySourceJSON = nil
            if let url = webView.url?.absoluteString, !url.isEmpty {
                model?.currentURLString = url
            }
        }

        func webView(_ webView: WKWebView,
                     didFinish navigation: WKNavigation!) {
            if let url = webView.url,
               let scheme = url.scheme?.lowercased(),
               scheme == "http" || scheme == "https" {
                model?.currentURLString = url.absoluteString
                model?.finished = BrowserFinished(urlString: url.absoluteString)
            }
            scanLinks(in: webView)
        }

        func webView(_ webView: WKWebView,
                     didFail navigation: WKNavigation!,
                     withError error: Error) {
            report(error)
        }

        func webView(_ webView: WKWebView,
                     didFailProvisionalNavigation navigation: WKNavigation!,
                     withError error: Error) {
            report(error)
        }

        private func report(_ error: Error) {
            let nsError = error as NSError
            // -999 是主动取消（拦截 .json、点停止），不是失败
            guard nsError.code != NSURLErrorCancelled else { return }
            model?.emitNotice("页面加载失败：\(error.localizedDescription)")
        }

        /// target=_blank 在当前页打开，不新开窗口。
        func webView(_ webView: WKWebView,
                     createWebViewWith configuration: WKWebViewConfiguration,
                     for navigationAction: WKNavigationAction,
                     windowFeatures: WKWindowFeatures) -> WKWebView? {
            if let url = navigationAction.request.url,
               let scheme = url.scheme?.lowercased(),
               scheme == "http" || scheme == "https",
               !SniffedSourceLink.isJSONURL(url) {
                webView.load(URLRequest(url: url))
            }
            return nil
        }

        /// 只读扫描页面全部 a[href]，在 Swift 侧按规则过滤。
        func scanLinks(in webView: WKWebView) {
            let script = """
            Array.from(document.querySelectorAll('a[href]')).map(function(a) {
                return {href: a.href,
                        text: (a.innerText || a.textContent || '')
                            .trim().slice(0, 80)};
            })
            """
            webView.evaluateJavaScript(script) { [weak self] result, _ in
                guard let rows = result as? [Any] else { return }
                var seen = Set<String>()
                var links: [SniffedSourceLink] = []
                for row in rows {
                    guard let dict = row as? [String: Any],
                          let href = dict["href"] as? String,
                          let link = SniffedSourceLink.make(
                              href: href,
                              text: dict["text"] as? String ?? ""),
                          seen.insert(link.id).inserted else { continue }
                    links.append(link)
                    if links.count >= 500 { break }
                }
                self?.model?.sniffedLinks = links
                self?.scanBody(in: webView, existing: links)
            }
        }

        /// F2 兜底：a[href] 没嗅到时扫正文 innerText。
        /// 正文以 {/[ 开头且前 2KB 含 bookSourceUrl → 整页是书源 JSON；
        /// 否则从正文提取 http(s) .json / legado 深链 URL 补进嗅探列表。
        func scanBody(in webView: WKWebView, existing: [SniffedSourceLink]) {
            let script = "(document.body ? document.body.innerText : '').slice(0, 2000000)"
            webView.evaluateJavaScript(script) { [weak self] result, _ in
                guard let text = result as? String, !text.isEmpty else { return }
                let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                let head = String(trimmed.prefix(2048))
                if (trimmed.hasPrefix("{") || trimmed.hasPrefix("[")),
                   head.contains("bookSourceUrl") {
                    self?.model?.bodySourceJSON = trimmed
                    return
                }
                guard existing.isEmpty else { return }
                let pattern = #"https?://[^\s"'<>]+\.json[^\s"'<>]*|(?:legado|yuedu)://[^\s"'<>]+"#
                guard let regex = try? NSRegularExpression(pattern: pattern) else { return }
                let ns = text as NSString
                var seen = Set<String>()
                var links: [SniffedSourceLink] = []
                for match in regex.matches(
                    in: text, range: NSRange(location: 0, length: ns.length)) {
                    let href = ns.substring(with: match.range)
                    if let link = SniffedSourceLink.make(href: href, text: "正文链接"),
                       seen.insert(link.id).inserted {
                        links.append(link)
                        if links.count >= 100 { break }
                    }
                }
                if !links.isEmpty { self?.model?.sniffedLinks = links }
            }
        }
    }
}

private struct BrowserWebView: UIViewRepresentable {
    let webView: WKWebView
    func makeUIView(context: Context) -> WKWebView { webView }
    func updateUIView(_ uiView: WKWebView, context: Context) {}
}

// MARK: - 书源浏览器页

/// 内置书源浏览器：浏览任意书源站，自动嗅探书源链接，
/// 导入前必出确认（条数/域名/前 8 条名/重复数），确认才写库。
struct SourceBrowserView: View {
    @StateObject private var model = SourceBrowserModel()
    @Environment(\.modelContext) private var context
    @AppStorage("sourceBrowserRecentURLs") private var recentRaw = ""
    @State private var addressText = ""
    @State private var started = false
    @State private var showLinkList = false
    @State private var importedLinkIDs: Set<String> = []
    @State private var pending: PendingImport?
    @State private var phase: Phase = .idle
    @State private var workTask: Task<Void, Never>?
    @FocusState private var addressFocused: Bool

    enum Phase: Equatable {
        case idle
        case working(text: String, fraction: Double)
        case done(String)
        case info(String)
        case failed(String)
        var busy: Bool {
            if case .working = self { return true }
            return false
        }
    }

    /// 确认弹窗的数据，全部在弹窗出现前算好。
    struct PendingImport {
        let items: [SourceImportParser.ParsedItem]
        let candidateIDs: [String]
        let domains: [String]
        let existingIDs: Set<String>
        let parseSkipped: Int
        let failedLinks: Int
        var duplicateCount: Int {
            items.filter { existingIDs.contains($0.source.bookSourceUrl) }.count
        }
        var newCount: Int { items.count - duplicateCount }
        var skipCount: Int { duplicateCount + parseSkipped }
    }

    private var recentURLs: [String] {
        recentRaw.split(separator: "\n").map(String.init)
            .filter { !$0.isEmpty }
    }

    var body: some View {
        VStack(spacing: 0) {
            addressBar
            ProgressView(value: model.isLoading ? model.progress : 0)
                .progressViewStyle(.linear)
                .opacity(model.isLoading ? 1 : 0)
                .frame(height: 3)
            ZStack {
                BrowserWebView(webView: model.webView)
                    .opacity(started ? 1 : 0)
                if !started { blankHint }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            if model.bodySourceJSON != nil { bodySourceBar }
            if !model.sniffedLinks.isEmpty { sniffBar }
            if phase != .idle { progressRow }
            navBar
        }
        .navigationTitle("书源浏览器")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    prepareImport(links: model.sniffedLinks)
                } label: {
                    Label("一键导入", systemImage: "square.and.arrow.down")
                }
                .disabled(model.sniffedLinks.isEmpty || phase.busy)
            }
        }
        .confirmationDialog("确认导入这些书源？导入前请核对条数与来源域名，取消不会写入任何书源。", isPresented: Binding(
            get: { pending != nil },
            set: { presented in
                if !presented, pending != nil { cancelPending() }
            })) {
            if let pending {
                Button("导入 \(pending.newCount) 条，跳过 \(pending.skipCount) 条") {
                    confirmImport()
                }
                Button("取消", role: .cancel) { cancelPending() }
            }
        } message: {
            Text(pendingMessage)
        }
        .onChange(of: model.intercept) { _, event in
            guard let event else { return }
            model.intercept = nil
            prepareImport(links: [event.link])
        }
        .onChange(of: model.notice) { _, event in
            guard let event else { return }
            model.notice = nil
            if !phase.busy { phase = .failed(event.message) }
        }
        .onChange(of: model.finished) { _, event in
            guard let event else { return }
            recordRecent(event.urlString)
        }
        .onChange(of: model.currentURLString) { _, url in
            if !addressFocused, !url.isEmpty { addressText = url }
        }
        .onDisappear { workTask?.cancel() }
    }

    // MARK: 地址栏

    private var addressBar: some View {
        HStack(spacing: 8) {
            Button {
                if let text = UIPasteboard.general.string,
                   !text.trimmingCharacters(in: .whitespacesAndNewlines)
                       .isEmpty {
                    addressText = text.trimmingCharacters(
                        in: .whitespacesAndNewlines)
                    addressFocused = false
                } else {
                    phase = .failed("剪贴板里没有内容")
                }
            } label: {
                Image(systemName: "doc.on.clipboard")
            }
            .accessibilityLabel("粘贴网址")
            TextField("粘贴或输入网址", text: $addressText)
                .keyboardType(.URL)
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)
                .submitLabel(.go)
                .focused($addressFocused)
                .onSubmit { go() }
            if !addressText.isEmpty {
                Button {
                    addressText = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.tertiary)
                }
                .accessibilityLabel("清空地址")
            }
            Button("前往") { go() }
                .font(.subheadline.weight(.semibold))
                .disabled(addressText.trimmingCharacters(
                    in: .whitespaces).isEmpty)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .glassSurface(cornerRadius: 16, interactive: true)
        .padding(.horizontal, 12)
        .padding(.top, 8)
        .padding(.bottom, 6)
    }

    private func go() {
        let text = addressText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        addressFocused = false
        // 深链直接走导入确认，不打开页面
        if let url = URL(string: text),
           let scheme = url.scheme?.lowercased(),
           scheme == "legado" || scheme == "yuedu" {
            if let download = SniffedSourceLink.deepLinkDownloadURL(url) {
                started = true
                prepareImport(links: [SniffedSourceLink(
                    id: download, label: "深链书源",
                    displayURL: text, isDeepLink: true)])
            } else {
                phase = .failed("这个深链里没有可用的 src 地址")
            }
            return
        }
        var candidate = text
        if !candidate.contains("://") { candidate = "https://" + candidate }
        guard let url = URL(string: candidate),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = url.host, !host.isEmpty,
              !candidate.contains(" ") else {
            phase = .failed("地址不对，只支持 http/https 网址")
            return
        }
        started = true
        addressText = candidate
        model.load(url)
    }

    private func recordRecent(_ urlString: String) {
        var list = recentURLs.filter { $0 != urlString }
        list.insert(urlString, at: 0)
        recentRaw = list.prefix(5).joined(separator: "\n")
    }

    // MARK: 首屏空白提示 + 最近访问

    private var blankHint: some View {
        ScrollView {
            VStack(spacing: 16) {
                Image(systemName: "globe")
                    .font(.system(size: 44))
                    .foregroundStyle(Color(hex: 0x2E5C6B))
                    .padding(.top, 48)
                Text("粘贴书源站网址开始浏览")
                    .font(.headline)
                Text("页面里的书源链接会自动嗅探出来，\n导入前会先让你确认条数和来源，不会直接写库。")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                if !recentURLs.isEmpty {
                    VStack(alignment: .leading, spacing: 10) {
                        Text("最近访问").font(.subheadline.weight(.semibold))
                        ForEach(recentURLs, id: \.self) { url in
                            Button {
                                addressText = url
                                go()
                            } label: {
                                HStack(spacing: 10) {
                                    Image(systemName: "clock.arrow.circlepath")
                                        .foregroundStyle(.secondary)
                                    Text(url)
                                        .font(.subheadline)
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                    Spacer()
                                    Image(systemName: "chevron.right")
                                        .font(.caption)
                                        .foregroundStyle(.tertiary)
                                }
                                .padding(12)
                                .glassSurface(cornerRadius: 14)
                            }
                            .buttonStyle(PressableButtonStyle())
                        }
                    }
                    .padding(.top, 12)
                }
            }
            .padding(20)
            .frame(maxWidth: .infinity)
        }
    }

    /// F2 正文即书源 JSON 时的操作条，导入仍走同一确认框。
    private var bodySourceBar: some View {
        HStack(spacing: 10) {
            Image(systemName: "doc.text.magnifyingglass")
                .foregroundStyle(Color(hex: 0x2E5C6B))
            Text("本页正文是书源 JSON").font(.subheadline.weight(.semibold))
            Spacer()
            Button("导入本页书源") { prepareImportBody() }
                .font(.subheadline.weight(.semibold))
                .disabled(phase.busy)
        }
        .padding(.horizontal, 14).padding(.vertical, 10)
        .background(.bar)
    }

    private func prepareImportBody() {
        guard !phase.busy, pending == nil,
              let text = model.bodySourceJSON else { return }
        workTask?.cancel()
        workTask = Task { @MainActor in
            phase = .working(text: "解析本页书源…", fraction: 0.5)
            do {
                let outcome = try await Task.detached(priority: .userInitiated) {
                    try SourceImportParser.parseData(Data(text.utf8))
                }.value
                guard !outcome.items.isEmpty else {
                    phase = .failed("本页正文没解析出书源，未导入")
                    return
                }
                let existing = (try? context.fetch(
                    FetchDescriptor<BookSource>())) ?? []
                let host = URL(string: model.currentURLString)?.host ?? "本页"
                pending = PendingImport(
                    items: outcome.items, candidateIDs: [],
                    domains: [host],
                    existingIDs: Set(existing.map(\.id)),
                    parseSkipped: outcome.skipped + outcome.duplicates,
                    failedLinks: 0)
                phase = .idle
            } catch {
                phase = .failed("本页书源解析失败，未导入")
            }
        }
    }

    // MARK: 嗅探结果条 + 列表

    private var sniffBar: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: "link.badge.plus")
                    .foregroundStyle(Color(hex: 0x2E5C6B))
                Text("发现 \(model.sniffedLinks.count) 个书源链接")
                    .font(.subheadline.weight(.semibold))
                Spacer()
                Button(showLinkList ? "收起" : "查看") {
                    showLinkList.toggle()
                }
                .font(.subheadline)
                Button("一键导入") {
                    prepareImport(links: model.sniffedLinks)
                }
                .font(.subheadline.weight(.semibold))
                .disabled(phase.busy)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            if showLinkList {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(model.sniffedLinks) { link in
                            sniffRow(link)
                            Divider().padding(.leading, 14)
                        }
                    }
                }
                .frame(maxHeight: 200)
            }
        }
        .background(.bar)
    }

    private func sniffRow(_ link: SniffedSourceLink) -> some View {
        let imported = importedLinkIDs.contains(link.id)
        return HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(link.label)
                    .font(.subheadline)
                    .lineLimit(1)
                Text(link.displayURL)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Spacer()
            if imported {
                Label("已导入", systemImage: "checkmark.circle.fill")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.green)
            } else {
                Button("导入") { prepareImport(links: [link]) }
                    .font(.caption.weight(.semibold))
                    .disabled(phase.busy)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
    }

    // MARK: 底部导航条

    private var navBar: some View {
        HStack(spacing: 28) {
            Button { model.goBack() } label: {
                Image(systemName: "chevron.left")
            }
            .disabled(!model.canGoBack)
            .accessibilityLabel("后退")
            Button { model.goForward() } label: {
                Image(systemName: "chevron.right")
            }
            .disabled(!model.canGoForward)
            .accessibilityLabel("前进")
            if model.isLoading {
                Button { model.stop() } label: {
                    Image(systemName: "xmark")
                }
                .accessibilityLabel("停止加载")
            } else {
                Button { model.reload() } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .disabled(!started)
                .accessibilityLabel("刷新")
            }
            Spacer()
            Button {
                model.rescan()
                phase = .info("已重新嗅探当前页面")
            } label: {
                Label("嗅探", systemImage: "magnifyingglass")
                    .font(.subheadline)
            }
            .disabled(!started || model.isLoading)
        }
        .font(.body)
        .padding(.horizontal, 20)
        .padding(.vertical, 10)
        .background(.bar)
    }

    // MARK: 单行进度

    @ViewBuilder
    private var progressRow: some View {
        HStack(spacing: 10) {
            switch phase {
            case .working(let text, let fraction):
                ProgressView(value: min(max(fraction, 0), 1))
                    .frame(width: 72)
                Text(text)
                    .font(.caption)
                    .monospacedDigit()
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer()
                Button("取消") { workTask?.cancel() }
                    .font(.caption.weight(.semibold))
            case .done(let text):
                Image(systemName: "checkmark.circle.fill")
                    .foregroundStyle(.green)
                Text(text).font(.caption).lineLimit(1)
                Spacer()
                dismissPhaseButton
            case .info(let text):
                Image(systemName: "info.circle")
                    .foregroundStyle(.secondary)
                Text(text).font(.caption).lineLimit(1)
                Spacer()
                dismissPhaseButton
            case .failed(let text):
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                Text(text).font(.caption).lineLimit(2)
                Spacer()
                dismissPhaseButton
            case .idle:
                EmptyView()
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(.bar)
    }

    private var dismissPhaseButton: some View {
        Button {
            phase = .idle
        } label: {
            Image(systemName: "xmark.circle.fill")
                .foregroundStyle(.tertiary)
        }
        .accessibilityLabel("关闭提示")
    }

    // MARK: 下载解析 → 确认 → 写入

    /// 下载全部候选链接并合并去重，算好重复数后弹确认。
    /// 下载走 SourceImportParser.downloadData（30MB 上限、30 秒请求超时、
    /// ephemeral 会话），不带页面 Cookie。解析出 0 条不弹确认。
    private func prepareImport(links: [SniffedSourceLink]) {
        guard !phase.busy, pending == nil else { return }
        var seenLinks = Set<String>()
        let candidates = links.filter { seenLinks.insert($0.id).inserted }
        guard !candidates.isEmpty else { return }
        workTask?.cancel()
        workTask = Task { @MainActor in
            var merged: [SourceImportParser.ParsedItem] = []
            var seenSources = Set<String>()
            var parseSkipped = 0
            var failedLinks = 0
            for (index, link) in candidates.enumerated() {
                if Task.isCancelled {
                    phase = .info("已取消，未写入任何书源")
                    return
                }
                phase = .working(
                    text: "下载 \(index + 1)/\(candidates.count) · \(link.host)",
                    fraction: Double(index) / Double(candidates.count))
                do {
                    let total = candidates.count
                    let data = try await SourceImportParser.downloadData(
                        link.id
                    ) { received, expected in
                        guard expected > 0 else { return }
                        let byteFraction = min(
                            1, Double(received) / Double(expected))
                        Task { @MainActor in
                            if phase.busy {
                                phase = .working(
                                    text: "下载 \(index + 1)/\(total) · \(link.host)",
                                    fraction: (Double(index) + byteFraction)
                                        / Double(total))
                            }
                        }
                    }
                    try Task.checkCancellation()
                    phase = .working(
                        text: "解析 \(index + 1)/\(candidates.count) · \(link.host)",
                        fraction: (Double(index) + 0.9) / Double(candidates.count))
                    let outcome = try await Task.detached(
                        priority: .userInitiated
                    ) {
                        try SourceImportParser.parseData(data)
                    }.value
                    parseSkipped += outcome.skipped + outcome.duplicates
                    for item in outcome.items {
                        if seenSources.insert(item.source.bookSourceUrl)
                            .inserted {
                            merged.append(item)
                        } else {
                            parseSkipped += 1
                        }
                    }
                } catch is CancellationError {
                    phase = .info("已取消，未写入任何书源")
                    return
                } catch {
                    failedLinks += 1
                }
            }
            guard !merged.isEmpty else {
                phase = .failed(failedLinks > 0
                    ? "\(candidates.count) 个链接都没解析出书源（失败 \(failedLinks) 个），未导入"
                    : "没有解析出书源，未导入")
                return
            }
            let existing = (try? context.fetch(
                FetchDescriptor<BookSource>())) ?? []
            var domains: [String] = []
            for link in candidates where !domains.contains(link.host) {
                domains.append(link.host)
            }
            pending = PendingImport(
                items: merged,
                candidateIDs: candidates.map(\.id),
                domains: domains,
                existingIDs: Set(existing.map(\.id)),
                parseSkipped: parseSkipped,
                failedLinks: failedLinks)
            phase = .idle
        }
    }

    private var pendingMessage: String {
        guard let pending else { return "" }
        var lines: [String] = []
        let domainText = pending.domains.prefix(3).joined(separator: "、")
            + (pending.domains.count > 3
               ? " 等 \(pending.domains.count) 个域名" : "")
        lines.append("共 \(pending.items.count) 条书源 · 来源域名：\(domainText)")
        if pending.duplicateCount > 0 {
            lines.append("其中 \(pending.duplicateCount) 条已导入，将跳过（不覆盖已有）")
        }
        if pending.parseSkipped > 0 {
            lines.append("\(pending.parseSkipped) 条无效或重复，已忽略")
        }
        if pending.failedLinks > 0 {
            lines.append("\(pending.failedLinks) 个链接下载或解析失败，已忽略")
        }
        lines.append("前 \(min(8, pending.items.count)) 条：")
        for item in pending.items.prefix(8) {
            let mark = pending.existingIDs.contains(item.source.bookSourceUrl)
                ? "（已导入）" : ""
            lines.append("· \(item.source.bookSourceName)\(mark)")
        }
        if pending.items.count > 8 {
            lines.append("…等共 \(pending.items.count) 条")
        }
        lines.append("导入只下载书源 JSON，不带页面 Cookie。")
        return lines.joined(separator: "\n")
    }

    private func cancelPending() {
        pending = nil
        phase = .info("已取消导入，未写入任何书源")
    }

    /// 确认后才写库：已有书源跳过不覆盖，分批保存让出主线程。
    private func confirmImport() {
        guard let pending else { return }
        self.pending = nil
        workTask?.cancel()
        workTask = Task { @MainActor in
            let existing = (try? context.fetch(
                FetchDescriptor<BookSource>())) ?? []
            var knownIDs = Set(existing.map(\.id))
            var nextSort = (existing.map(\.sortOrder).max() ?? -1) + 1
            var imported = 0
            var skippedExisting = 0
            phase = .working(
                text: "写入 0/\(pending.items.count)", fraction: 0)
            for item in pending.items {
                if Task.isCancelled {
                    try? context.save()
                    phase = .failed("已取消（已写入 \(imported) 条）")
                    return
                }
                let source = item.source
                if knownIDs.contains(source.bookSourceUrl) {
                    skippedExisting += 1
                    continue
                }
                let issues = CompatibilityChecker.check(source)
                context.insert(BookSource(
                    id: source.bookSourceUrl,
                    name: source.bookSourceName,
                    group: source.bookSourceGroup ?? "",
                    type: source.bookSourceType ?? 0,
                    enabled: source.enabled ?? true,
                    sortOrder: nextSort,
                    rawJSON: item.raw,
                    compatibility: issues.isEmpty ? "full" : "partial",
                    compatibilityReport: issues
                        .map { "\($0.field)：\($0.reason)" }
                        .joined(separator: "\n")))
                knownIDs.insert(source.bookSourceUrl)
                nextSort += 1
                imported += 1
                if imported % 200 == 0 {
                    try? context.save()
                    phase = .working(
                        text: "写入 \(imported)/\(pending.items.count)",
                        fraction: Double(imported)
                            / Double(max(pending.items.count, 1)))
                    await Task.yield()
                }
            }
            try? context.save()
            importedLinkIDs.formUnion(pending.candidateIDs)
            phase = .done(
                "导入 \(imported) / 跳过 \(skippedExisting + pending.parseSkipped)")
        }
    }
}
