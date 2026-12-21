import SwiftUI
import WebKit

// MARK: - D4 多引擎聚合搜图（换封面）

struct ImgResult: Identifiable, Sendable, Hashable {
    var id: String { fullURL }
    let thumbURL: String
    let fullURL: String
    let source: String
    let width: Int?
    let height: Int?
}

protocol ImageSearchEngine: Sendable {
    var name: String { get }
    func search(query: String, page: Int) async throws -> [ImgResult]
}

enum ImgHTTP {
    static let ua = "Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) "
        + "AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Mobile/15E148 Safari/604.1"
    static func get(_ url: String, referer: String) async throws -> Data {
        guard let u = URL(string: url) else { throw URLError(.badURL) }
        var req = URLRequest(url: u, timeoutInterval: 8)
        req.setValue(ua, forHTTPHeaderField: "User-Agent")
        req.setValue(referer, forHTTPHeaderField: "Referer")
        let (data, resp) = try await URLSession.shared.data(for: req)
        if let http = resp as? HTTPURLResponse, http.statusCode != 200 {
            throw URLError(.badServerResponse)
        }
        return data
    }
    static func enc(_ s: String) -> String {
        s.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? s
    }
    static func json(_ data: Data) -> [String: Any]? {
        (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }
}

struct BaiduEngine: ImageSearchEngine {
    let name = "百度"
    func search(query: String, page: Int) async throws -> [ImgResult] {
        // 先取 BAIDUID cookie（URLSession 共享 cookie 存储自动带上）
        _ = try? await ImgHTTP.get("https://image.baidu.com/",
                                   referer: "https://image.baidu.com/")
        let url = "https://image.baidu.com/search/acjson?tn=resultjson_com&ipn=rj"
            + "&word=\(ImgHTTP.enc(query))&pn=\(page * 30)&rn=30"
        let data = try await ImgHTTP.get(url, referer: "https://image.baidu.com/")
        guard let root = ImgHTTP.json(data),
              let list = root["data"] as? [[String: Any]] else {
            throw URLError(.cannotParseResponse)
        }
        return list.compactMap { item in
            guard let thumb = item["thumbURL"] as? String, !thumb.isEmpty else { return nil }
            let full = (item["middleURL"] as? String) ?? thumb
            return ImgResult(thumbURL: thumb, fullURL: full, source: name,
                             width: item["width"] as? Int, height: item["height"] as? Int)
        }
    }
}

struct BingEngine: ImageSearchEngine {
    let name = "Bing"
    func search(query: String, page: Int) async throws -> [ImgResult] {
        let url = "https://www.bing.com/images/async?q=\(ImgHTTP.enc(query))"
            + "&first=\(page * 35)&count=35&mmasync=1"
        let data = try await ImgHTTP.get(url, referer: "https://www.bing.com/images")
        guard let html = String(data: data, encoding: .utf8) else {
            throw URLError(.cannotParseResponse)
        }
        // HTML 内 m="{...}" JSON（实体编码）：murl 大图 / turl 缩略
        let pattern = #"murl&quot;:&quot;(.*?)&quot;.*?turl&quot;:&quot;(.*?)&quot;"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
        let ns = html as NSString
        return regex.matches(in: html, range: NSRange(location: 0, length: ns.length))
            .compactMap { m in
                guard m.numberOfRanges > 2 else { return nil }
                let full = ns.substring(with: m.range(at: 1))
                    .replacingOccurrences(of: "&amp;", with: "&")
                let thumb = ns.substring(with: m.range(at: 2))
                    .replacingOccurrences(of: "&amp;", with: "&")
                guard full.hasPrefix("http") else { return nil }
                return ImgResult(thumbURL: thumb, fullURL: full, source: name,
                                 width: nil, height: nil)
            }
    }
}

struct SogouEngine: ImageSearchEngine {
    let name = "搜狗"
    func search(query: String, page: Int) async throws -> [ImgResult] {
        _ = try? await ImgHTTP.get("https://pic.sogou.com/",
                                   referer: "https://pic.sogou.com/")
        let url = "https://pic.sogou.com/napi/pc/searchList?mode=1"
            + "&start=\(page * 48)&xml_len=48&query=\(ImgHTTP.enc(query))"
        let data = try await ImgHTTP.get(url, referer: "https://pic.sogou.com/")
        guard let root = ImgHTTP.json(data),
              let payload = root["data"] as? [String: Any],
              let items = payload["items"] as? [[String: Any]] else {
            throw URLError(.cannotParseResponse)
        }
        return items.compactMap { item in
            let full = (item["picUrl"] as? String) ?? (item["oriPicUrl"] as? String) ?? ""
            let thumb = (item["thumbnailUrl"] as? String) ?? full
            guard full.hasPrefix("http") else { return nil }
            return ImgResult(thumbURL: thumb, fullURL: full, source: name,
                             width: item["width"] as? Int, height: item["height"] as? Int)
        }
    }
}

struct So360Engine: ImageSearchEngine {
    let name = "360"
    func search(query: String, page: Int) async throws -> [ImgResult] {
        let url = "https://image.so.com/j?q=\(ImgHTTP.enc(query))"
            + "&pn=\(page * 30)&rn=30"
        let data = try await ImgHTTP.get(url, referer: "https://image.so.com/")
        guard let root = ImgHTTP.json(data),
              let list = root["list"] as? [[String: Any]] else {
            throw URLError(.cannotParseResponse)
        }
        return list.compactMap { item in
            guard let thumb = item["thumb"] as? String, thumb.hasPrefix("http") else { return nil }
            let full = (item["img"] as? String) ?? thumb
            return ImgResult(thumbURL: thumb,
                             fullURL: full.hasPrefix("http") ? full : thumb,
                             source: name,
                             width: Int(item["width"] as? String ?? ""),
                             height: Int(item["height"] as? String ?? ""))
        }
    }
}

// MARK: - 聚合 UI

struct CoverSearchView: View {
    let book: Book
    @Environment(\.dismiss) private var dismiss
    @State private var query: String
    @State private var results: [ImgResult] = []
    @State private var filter = "全部"
    @State private var loading = false
    @State private var failedEngines: [String] = []
    @State private var page = 0
    @State private var searched = false
    @State private var picked: ImgResult?
    @State private var showWebFallback = false

    private let engines: [any ImageSearchEngine] =
        [BaiduEngine(), BingEngine(), SogouEngine(), So360Engine()]
    private var chips: [String] { ["全部"] + engines.map(\.name) }
    private var shown: [ImgResult] {
        filter == "全部" ? results : results.filter { $0.source == filter }
    }

    init(book: Book) {
        self.book = book
        _query = State(initialValue: book.title + " 封面")
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 10) {
                HStack {
                    TextField("搜索关键词", text: $query)
                        .textFieldStyle(.roundedBorder)
                        .onSubmit { Task { await search(reset: true) } }
                    Button("搜索") { Task { await search(reset: true) } }
                        .buttonStyle(PressableProminentButtonStyle())
                }
                .padding(.horizontal)
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(chips, id: \.self) { chip in
                            Button(chip) { withAnimation(Motion.standard) { filter = chip } }
                                .buttonStyle(PressableBorderedButtonStyle())
                                .tint(filter == chip ? .accentColor : .secondary)
                        }
                    }
                    .padding(.horizontal)
                }
                if !failedEngines.isEmpty {
                    Text("\(failedEngines.joined(separator: "、")) 暂无结果，其余引擎正常")
                        .font(.caption).foregroundStyle(.secondary)
                }
                content
            }
            .navigationTitle("换封面")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
            }
            .sheet(item: $picked) { result in
                CoverCropView(book: book, result: result) { dismiss() }
            }
            .sheet(isPresented: $showWebFallback) {
                CoverWebFallback(query: query)
            }
            .task { await search(reset: true) }
        }
    }

    @ViewBuilder
    private var content: some View {
        if loading && results.isEmpty {
            Spacer(); ProgressView("多引擎搜索中…"); Spacer()
        } else if searched && results.isEmpty {
            Spacer()
            VStack(spacing: 12) {
                Text("全部引擎都没出图").font(.headline)
                Text("可换个关键词重试，或打开网页版手动取图")
                    .font(.subheadline).foregroundStyle(.secondary)
                Button("重试") { Task { await search(reset: true) } }
                    .buttonStyle(PressableBorderedButtonStyle())
                Button("打开网页版搜图") { showWebFallback = true }
                    .buttonStyle(PressableProminentButtonStyle())
            }
            Spacer()
        } else {
            ScrollView {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 100), spacing: 10)],
                          spacing: 10) {
                    ForEach(shown) { result in
                        Button { picked = result } label: {
                            ZStack(alignment: .bottomTrailing) {
                                AsyncImage(url: URL(string: result.thumbURL),
                                           transaction: Transaction(
                                               animation: Motion.reduceMotion ? nil : .easeOut(duration: 0.2))) { phase in
                                    if let image = phase.image {
                                        image.resizable().scaledToFill()
                                    } else {
                                        Color.secondary.opacity(0.15)
                                    }
                                }
                                .frame(height: 140)
                                .clipped()
                                Text(result.source)
                                    .font(.caption2)
                                    .padding(.horizontal, 5).padding(.vertical, 2)
                                    .background(.black.opacity(0.55), in: Capsule())
                                    .foregroundStyle(.white)
                                    .padding(4)
                            }
                            .clipShape(RoundedRectangle(cornerRadius: 8))
                        }
                        .buttonStyle(PressableButtonStyle())
                    }
                }
                .padding(.horizontal)
                if !results.isEmpty {
                    Button(loading ? "加载中…" : "加载更多") {
                        Task { await search(reset: false) }
                    }
                    .buttonStyle(PressableBorderedButtonStyle())
                    .disabled(loading)
                    .padding(.vertical, 14)
                }
            }
        }
    }

    /// 并发多引擎，单引擎失败不阻塞；按 fullURL 去重合并。
    private func search(reset: Bool) async {
        guard !loading else { return }
        loading = true
        defer { loading = false }
        if reset { page = 0; results = []; failedEngines = [] }
        let currentPage = page
        let keyword = query
        var merged: [ImgResult] = reset ? [] : results
        var seen = Set(merged.map(\.fullURL))
        var failed: [String] = []
        await withTaskGroup(of: (String, [ImgResult]?).self) { group in
            for engine in engines {
                group.addTask {
                    do {
                        return (engine.name,
                                try await engine.search(query: keyword, page: currentPage))
                    } catch {
                        return (engine.name, nil)
                    }
                }
            }
            for await (name, found) in group {
                guard let found, !found.isEmpty else {
                    failed.append(name)
                    continue
                }
                for item in found where !seen.contains(item.fullURL) {
                    seen.insert(item.fullURL)
                    merged.append(item)
                }
            }
        }
        results = merged
        failedEngines = failed
        searched = true
        page = currentPage + 1
    }
}

// MARK: - 裁剪页

struct CoverCropView: View {
    let book: Book
    let result: ImgResult
    let onDone: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var image: UIImage?
    @State private var scale: CGFloat = 1
    @State private var offset: CGSize = .zero
    @State private var saving = false
    @State private var errorText: String?

    var body: some View {
        NavigationStack {
            VStack(spacing: 16) {
                if let image {
                    GeometryReader { geo in
                        let boxW = geo.size.width - 40
                        let boxH = boxW * 1.4
                        ZStack {
                            Image(uiImage: image)
                                .resizable().scaledToFill()
                                .frame(width: boxW, height: boxH)
                                .scaleEffect(scale)
                                .offset(offset)
                                .clipped()
                                .gesture(
                                    DragGesture()
                                        .onChanged { offset = $0.translation }
                                )
                                .gesture(
                                    MagnificationGesture()
                                        .onChanged { scale = max(1, $0) }
                                )
                        }
                        .frame(width: boxW, height: boxH)
                        .clipShape(RoundedRectangle(cornerRadius: 10))
                        .overlay(
                            RoundedRectangle(cornerRadius: 10)
                                .stroke(.secondary.opacity(0.5))
                        )
                        .position(x: geo.size.width / 2, y: boxH / 2 + 10)
                    }
                    Text("拖动/双指缩放调整，确认后保存为封面")
                        .font(.caption).foregroundStyle(.secondary)
                } else if let errorText {
                    Text(errorText).foregroundStyle(.secondary)
                } else {
                    ProgressView("加载大图…")
                }
                Spacer()
            }
            .padding()
            .navigationTitle("裁剪封面")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(saving ? "保存中…" : "设为封面") {
                        Task { await save() }
                    }
                    .disabled(image == nil || saving)
                }
            }
            .task { await load() }
        }
    }

    private func load() async {
        do {
            let data = try await ImgHTTP.get(result.fullURL, referer: "https://www.bing.com/")
            guard let img = UIImage(data: data) else {
                errorText = "图片解析失败，换一张试试"
                return
            }
            image = img
        } catch {
            errorText = "大图加载失败，换一张试试"
        }
    }

    /// 按当前缩放/偏移裁出 3:4.2 封面存 Documents/covers，coverURL 指向本地文件。
    private func save() async {
        guard let image else { return }
        saving = true
        defer { saving = false }
        let target = CGSize(width: 600, height: 840)
        let renderer = UIGraphicsImageRenderer(size: target)
        let rendered = renderer.image { _ in
            let base = max(target.width / image.size.width,
                           target.height / image.size.height) * scale
            let w = image.size.width * base
            let h = image.size.height * base
            let ratio = target.width / max(1, UIScreen.main.bounds.width - 40)
            image.draw(in: CGRect(
                x: (target.width - w) / 2 + offset.width * ratio,
                y: (target.height - h) / 2 + offset.height * ratio,
                width: w, height: h))
        }
        guard let data = rendered.jpegData(compressionQuality: 0.9) else {
            errorText = "保存失败"
            return
        }
        let dir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("covers", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let safe = book.id.replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "|", with: "_")
        let file = dir.appendingPathComponent("\(safe).jpg")
        do {
            try data.write(to: file, options: .atomic)
            book.coverURL = "covers/\(safe).jpg"
            dismiss()
            onDone()
        } catch {
            errorText = "保存失败：\(error.localizedDescription)"
        }
    }
}

// MARK: - 全失败兜底：网页版手动取图

struct CoverWebFallback: View {
    let query: String
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        NavigationStack {
            CoverWebView(url: "https://www.bing.com/images/search?q=\(ImgHTTP.enc(query))")
                .ignoresSafeArea(edges: .bottom)
                .navigationTitle("网页版搜图")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("关闭") { dismiss() }
                    }
                }
        }
    }
}

struct CoverWebView: UIViewRepresentable {
    let url: String
    func makeUIView(context: Context) -> WKWebView {
        let web = WKWebView()
        web.customUserAgent = ImgHTTP.ua
        if let u = URL(string: url) { web.load(URLRequest(url: u)) }
        return web
    }
    func updateUIView(_ web: WKWebView, context: Context) {}
}
