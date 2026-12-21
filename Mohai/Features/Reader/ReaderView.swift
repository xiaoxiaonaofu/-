import SwiftUI
import SwiftData
import UIKit
import UniformTypeIdentifiers
import CoreText
import AVFoundation
import MediaPlayer

/// reader.log：每次进阅读页覆盖写，真机卡死时用「文件」App 导出定位。
private let readerLogQueue = DispatchQueue(label: "mohai.readerlog")
func readerLog(_ message: String, reset: Bool = false) {
    let stamp = ISO8601DateFormatter().string(from: Date())
    let line = "[\(stamp)] \(message)\n"
    // 同步落盘：卡死时日志必须已经在磁盘上，不能等异步队列。
    readerLogQueue.sync {
        guard let dir = FileManager.default.urls(
            for: .documentDirectory, in: .userDomainMask).first else { return }
        let url = dir.appendingPathComponent("reader.log")
        if reset || !FileManager.default.fileExists(atPath: url.path) {
            try? line.write(to: url, atomically: false, encoding: .utf8)
        } else if let handle = try? FileHandle(forWritingTo: url) {
            defer { try? handle.close() }
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: Data(line.utf8))
            try? handle.synchronize()
        }
    }
}

/// 听书条观察者：引擎创建后才观察其发布变化（入场不初始化单例）。
private struct TTSBarObserver<Content: View>: View {
    @ObservedObject var engine: TTSEngine
    @ViewBuilder var content: () -> Content
    var body: some View { content() }
}

/// 阅读页：仿真卷角 / 上下滚动两种方式，玻璃胶囊菜单，
/// 底部抽屉设置，沉浸模式。只打磨阅读页，不动其他模块。
struct ReaderView: View {
    let book: Book
    @Environment(\.modelContext) private var context
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.dismiss) private var dismiss
    @State private var chapters: [Chapter] = []
    @State private var chaptersLoaded = false
    // 入口瘦身：不用 @Query（push 转场期同步 fetch 抢主线程），
    // 首屏渲染后异步加载到 @State。
    @State private var notes: [Note] = []
    @State private var replaceRules: [ReplaceRule] = []
    @State private var auxLoaded = false
    @State private var entryReady = false   // 首屏出字后才挂 HUD/拦截/统计/TTS

    @AppStorage("themeId") private var themeId = "xuanzhi"
    @AppStorage("fontSize") private var fontSize = 19.0
    @AppStorage("lineSpacing") private var lineSpacing = 1.65
    @AppStorage("reader.paragraphSpacing") private var paragraphSpacing = 4.0
    @AppStorage("readerIndentChars") private var indentChars = 2.0
    @AppStorage("textAlignment") private var textAlignment = "justify"
    @AppStorage("fontWeight") private var fontWeight = 0.3
    @AppStorage("pageMode") private var pageMode = "curl"   // curl/cover/slide/fade/scroll
    @AppStorage("customFontName") private var customFontName = ""
    @AppStorage("showReaderHUD") private var showReaderHUD = true
    @AppStorage("hudTopOffset") private var hudTopOffset = 6.0
    @AppStorage("hudBottomOffset") private var hudBottomOffset = 0.0
    @AppStorage("chineseMode") private var chineseMode = "off"
    @AppStorage("readerBrightness") private var brightness = 1.0  // v2.8 相对亮度百分比，1=系统亮度，只调低不改系统
    @AppStorage("volumeKeyPaging") private var volumeKeyPaging = false
    @AppStorage("warmLight") private var warmLight = false
    @AppStorage("autoScroll") private var autoScroll = false

    @State private var chapterIndex: Int
    @State private var pageIndex = 0
    @State private var pages: [NSAttributedString] = []
    /// v1.5 本章曾渲染过正文： thereafter 不再掉灰骨架（灰字根因门控）。
    @State private var everHadPages = false
    /// v1.4 行框切片（startY/height/charRange），供进度/TTS 定位。
    @State private var pageSlices: [ReaderPaginator.PageSlice] = []
    @State private var fullAttributed = NSAttributedString()
    @State private var slicesCache: [String: [ReaderPaginator.PageSlice]] = [:]
    @State private var fullCache: [String: NSAttributedString] = [:]
    @State private var pageCache: [String: [NSAttributedString]] = [:]
    @State private var pageCacheOrder: [String] = []   // LRU，最多 3 章
    @State private var showMenu = false
    // v2.9 左右下角章节 chevron：闲置 3 秒自动隐藏，翻页/进页唤醒
    @State private var showChapterNav = true
    @State private var chapterNavHideTask: Task<Void, Never>?
    @State private var menuTab: String?          // brightness / font / page，展开横条
    @State private var showTOC = false
    @State private var showSwitchSource = false
    @State private var showSettings = false
    @State private var typographySliderEditing = false  // v2.6 滑杆拖动中不重排
    @State private var pendingAnchorChar: Int?          // v2.6 重排字符锚点
    @State private var scrollInitialCharOffset: Int?    // v2.6 切滚动字符偏移
    @State private var lastVolume: Float = AVAudioSession.sharedInstance().outputVolume
    @State private var autoScrollTick = 0
    @State private var scrollOverscrollSince: Date?
    @State private var pendingTTSRestart = false
    @State private var volumeBaselineReady = false
    @State private var lastTapTurnAt = Date.distantPast
    @State private var scrollProgress = 0.0
    @State private var annotateText: String?
    @State private var annotationDraft = ""
    @State private var toast: String?
    private var brightnessBinding: Binding<Double> {
        Binding(get: { brightness < 0 ? 1 : min(1, max(0.05, brightness)) },
                set: { brightness = min(1, max(0.05, $0)) })
    }
    @State private var loadingChapterIndex: Int?     // 防重复加载
    @State private var loadError: String?
    @State private var restoredProgress = false      // 首次进入恢复进度只做一次
    @State private var landOnLastPage = false        // 跨章后退落末页
    @State private var crossTurnDirection = 0        // v2.2 仿真跨章卷角方向 ±1，0=无
    @State private var pagesChapterIndex: Int?       // v2.2 pages 实际所属章（跨章等待期为旧章）
    @State private var scrollInitial: Double         // 滚动模式初始位置
    @State private var lastChapterChange = Date.distantPast  // 滚动跨章防抖
    @State private var measuredTextSize: CGSize = .zero  // 实测文字框尺寸（已扣 padding）
    @State private var lastMeasureRepaginateSize: CGSize = .zero
    @State private var processedBody = ""
    @State private var scrollAttributed = NSAttributedString()
    @State private var paginateToken = 0
    @State private var paginatingKey: String?
    @State private var contentRevision = 0
    @State private var loadTimedOut = false
    @State private var saveTask: Task<Void, Never>?
    @State private var statSeconds = 0
    @State private var statChars = 0
    @State private var lastPageTurnAt = Date.now
    @State private var showTTSBar = false
    @State private var isTransitioning = true
    @State private var statusBarHiddenState = true
    @State private var ttsHighlightRect: CGRect?
    @State private var firstGeometrySize: CGSize = .zero
    @State private var bodyBuildToken = 0
    @State private var bodyBuilding = false
    @State private var paginateFailed = false
    @State private var didStartReaderLog = false
    // 入口瘦身：TTSEngine 单例（含音频会话/远程命令注册）不在入场时初始化，
    // 打开听书时才创建。
    @State private var ttsEngine: TTSEngine?
    private var tts: TTSEngine {
        if let ttsEngine { return ttsEngine }
        let engine = TTSEngine.shared
        DispatchQueue.main.async { ttsEngine = engine }
        return engine
    }
    private static let paginateQueue = DispatchQueue(
        label: "mohai.paginate", qos: .userInitiated)
    final class PageBox: @unchecked Sendable {
        let pages: [NSAttributedString]
        init(_ p: [NSAttributedString]) { pages = p }
    }
    @Namespace private var glassNamespace

    init(book: Book, startChapter: Int? = nil) {
        readerLog("init chapter=\(startChapter ?? book.chapterIndex)", reset: true)
        self.book = book
        _chapterIndex = State(initialValue: max(0, startChapter ?? book.chapterIndex))
        _scrollInitial = State(initialValue: startChapter == nil
                                ? book.chapterOffset : 0)
    }

    private var theme: ReadingTheme { ReadingTheme.resolved(themeId, dark: colorScheme == .dark) }
    private var isDark: Bool { colorScheme == .dark }
    /// 玻璃 tint 透明度：深色下减半，避免发浊。
    private var glassTintOpacity: Double { isDark ? 0.06 : 0.12 }
    private var typography: ReaderTypography {
        ReaderTypography(fontSize: fontSize, lineSpacing: lineSpacing,
                         paragraphSpacing: paragraphSpacing,
                         indentChars: indentChars, alignment: textAlignment,
                         fontWeight: fontWeight, customFontName: customFontName)
    }
    private var chapter: Chapter? {
        chapters.first { $0.index == chapterIndex }
    }
    private var chapterPosition: Int? {
        chapters.firstIndex { $0.index == chapterIndex }
    }
    private var nextChapterIndex: Int? {
        guard let pos = chapterPosition, pos + 1 < chapters.count else { return nil }
        return chapters[pos + 1].index
    }
    private var previousChapterIndex: Int? {
        guard let pos = chapterPosition, pos > 0 else { return nil }
        return chapters[pos - 1].index
    }
    /// 正文四态：有缓存 / 加载中 / 加载失败 / 空正文。
    private enum ContentState { case ready, loading, failed, empty }
    private var contentState: ContentState {
        if !chaptersLoaded { return .loading }
        if chapter?.content.isEmpty == false { return .ready }
        if loadingChapterIndex == chapterIndex { return .loading }
        if loadError != nil { return .failed }
        return .empty
    }
    private var chapterTitle: String {
        applyRules(chapter?.title ?? "第 \(chapterIndex + 1) 章")
    }
    private func applyRules(_ text: String) -> String {
        var result = text
        for rule in replaceRules.sorted(by: { $0.sortIndex < $1.sortIndex })
        where rule.bookId.isEmpty || rule.bookId == book.id {
            result = rule.isRegex
                ? result.replacingOccurrences(
                    of: rule.pattern, with: rule.replacement,
                    options: .regularExpression)
                : result.replacingOccurrences(
                    of: rule.pattern, with: rule.replacement)
        }
        return result
    }
    /// 正文：净化规则 + 繁简转换后渲染。
    private func computeBodyText() -> String {
        var text = (chapter?.content.isEmpty == false)
            ? chapter!.content
            : ""
        for rule in replaceRules.sorted(by: { $0.sortIndex < $1.sortIndex }) where rule.bookId.isEmpty || rule.bookId == book.id {
            if rule.isRegex {
                text = text.replacingOccurrences(
                    of: rule.pattern, with: rule.replacement,
                    options: .regularExpression)
            } else {
                text = text.replacingOccurrences(of: rule.pattern, with: rule.replacement)
            }
        }
        return ChineseConverter.convert(text, mode: chineseMode)
    }
    private var highlights: [String] {
        notes.filter { $0.chapterIndex == chapterIndex }.map(\.selectedText)
    }
    private var progress: Double {
        if pageMode == "scroll" { return scrollProgress }
        guard !pages.isEmpty else { return 0 }
        return Double(pageIndex + 1) / Double(pages.count)
    }

    private var hudPageText: String {
        if pageMode == "scroll" {
            return "\(Int((progress * 100).rounded()))%"
        }
        return "\(min(pageIndex + 1, max(pages.count, 1))) / \(max(pages.count, 1))"
    }
    /// 全书页数估算：本章页数×总章数，当前页按章序折算
    private var hudBookPageText: String {
        let perChapter = max(pages.count, 1)
        let totalChapters = max(chapters.count, 1)
        let total = perChapter * totalChapters
        let inChapter = pageMode == "scroll"
            ? Int((progress * Double(perChapter)).rounded())
            : min(pageIndex + 1, perChapter)
        let current = min(total, chapterIndex * perChapter + max(inChapter, 1))
        return "\(current) / \(total) 页"
    }

    private static func currentWindowInsets() -> EdgeInsets {
        let window = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap(\.windows)
            .first { $0.isKeyWindow }
        let i = window?.safeAreaInsets ?? .zero
        let statusH = window?.windowScene?.statusBarManager?
            .statusBarFrame.height ?? 0
        return EdgeInsets(top: max(i.top, statusH),
                          leading: i.left,
                          bottom: max(i.bottom, 20),
                          trailing: i.right)
    }

    var body: some View { AnyView(readerBody) }

    private var readerStage1: AnyView { AnyView(readerStage1Content) }

    private var readerStage1Content: some View {
        GeometryReader { geometry in
            ZStack(alignment: .bottom) {
                theme.background.ignoresSafeArea()
                    .animation(Motion.gentle, value: theme.id)  // G6 主题交叉渐变
                PaperNoise().ignoresSafeArea().allowsHitTesting(false)  // G4 静态纸纹
                readerContent(size: geometry.size,
                              insets: baseInsets)
                    // v2.6 菜单开时正文层不接触摸：滑杆等控件手势
                    // 不再穿透到 PVC pan/三区 tap 误翻页。
                    .allowsHitTesting(!showMenu)
                // v2.8 相对调暗：只在阅读页内叠黑，不动系统亮度，退出无影响
                if brightnessBinding.wrappedValue < 0.999 {
                    Color.black.opacity((1 - brightnessBinding.wrappedValue) * 0.85)
                        .ignoresSafeArea()
                        .allowsHitTesting(false)
                }
                if showReaderHUD, entryReady {
                    ReaderHUD(chapterTitle: chapterTitle,
                              bookPageText: hudBookPageText,
                              foreground: theme.foreground,
                              isDark: theme.isDark,
                              visible: !showMenu)
                    .allowsHitTesting(false)
                }
                // v2.8 HUD 加入书架：搜索直达的临时书顶部显示，点后进书架
                if !book.inShelf, entryReady, !showMenu {
                    VStack {
                        Button {
                            book.inShelf = true
                            try? context.save()
                            showToast("已加入书架")
                        } label: {
                            Label("加入书架", systemImage: "plus.circle.fill")
                                .font(.caption.weight(.semibold))
                                .padding(.horizontal, 12).padding(.vertical, 7)
                                .background(.ultraThinMaterial, in: Capsule())
                                .foregroundStyle(theme.foreground)
                        }
                        .buttonStyle(PressableButtonStyle())
                        Spacer()
                    }
                    .padding(.top, 54)
                }
                if entryReady, !showMenu, showChapterNav {
                    chapterNavRow
                        .transition(.opacity)
                }
                if showMenu {
                    // v2.6 scrim：菜单开时全屏遮罩吸收点按/滑动，
                    // 只关菜单不翻页；正文层已 allowsHitTesting(false)
                    Color.black.opacity(0.001)
                        .ignoresSafeArea()
                        .contentShape(Rectangle())
                        .onTapGesture { closeMenu() }
                        .gesture(DragGesture(minimumDistance: 10)
                            .onEnded { _ in closeMenu() })
                    glassMenu
                        .background(AmbientGlow(hex: book.accentHex)
                            .blur(radius: 40).opacity(0.5))  // G3 菜单环境光
                        .animation(.spring(response: 0.38,
                                           dampingFraction: 0.82),
                                   value: showMenu)
                        .animation(Motion.standard, value: menuTab)
                        .padding(.horizontal, 16)
                        .padding(.bottom, 18)
                        .transition(.asymmetric(
                            insertion: .scale(scale: 0.88, anchor: .bottom)
                                .combined(with: .opacity)
                                .combined(with: .offset(y: 24)),
                            removal: .scale(scale: 0.92, anchor: .bottom)
                                .combined(with: .opacity)
                                .combined(with: .offset(y: 16))))
                }
                if let toast {
                    GlassToast(message: toast)
                        .padding(.bottom, 96)
                }
            }
            .onChange(of: geometry.size) { _, size in
                // 转场期间也要记录尺寸，只跳过重排；
                // 否则转场结束后尺寸不再变化，永远没人触发首次分页 → 白屏卡死。
                let widthChanged = abs(size.width - lastSize.width) > 2
                let heightJumped = abs(size.height - lastSize.height) > 100
                if firstGeometrySize.width == 0, size.width > 0 {
                    firstGeometrySize = size
                    readerLog("firstGeometry(\(Int(size.width)),\(Int(size.height)))")
                }
                lastSize = size
                guard !isTransitioning else { return }
                guard widthChanged || heightJumped else { return }
                repaginate(size: size)
            }
            .onAppear {
                baseInsets = Self.currentWindowInsets()
                if firstGeometrySize.width == 0, geometry.size.width > 0 {
                    firstGeometrySize = geometry.size
                    readerLog("firstGeometry(\(Int(geometry.size.width)),\(Int(geometry.size.height)))")
                }
                repaginate(size: geometry.size)
            }
        }
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(.hidden, for: .navigationBar)
        .navigationBarBackButtonHidden(true)
        .toolbarBackground(.hidden, for: .navigationBar)
        .toolbar(.hidden, for: .tabBar)
        .statusBarHidden(statusBarHiddenState)
        .persistentSystemOverlays(.hidden)  // v2.4 阅读页隐藏底部系统横条
        .preferredColorScheme(themeId == ReadingTheme.autoId ? nil : (theme.isDark ? .dark : .light))
        .sheet(isPresented: $showTOC) { tocSheet }
        .sheet(isPresented: $showSettings) { settingsSheet }
        .alert("写批注", isPresented: Binding(
            get: { annotateText != nil },
            set: { if !$0 { annotateText = nil } })) {
            TextField("批注内容", text: $annotationDraft)
            Button("保存") { saveAnnotation() }
            Button("取消", role: .cancel) { annotateText = nil }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .inactive || phase == .background {
                saveProgress()
                flushStats()
            }
        }
        .onReceive(Timer.publish(every: 1, on: .main, in: .common)
            .autoconnect()) { _ in handleSecondTick() }
        .onChange(of: pageIndex) { _, new in
            wakeChapterNav()
            NotificationCenter.default.post(name: .mohaiPageChanged, object: nil)
            scheduleSaveProgress()
            lastPageTurnAt = .now
            if pages.indices.contains(new) {
                statChars += pages[new].length
            }
        }
        .onChange(of: typography) { _, _ in
            // v2.6 滑杆拖动中不逐帧重排（卡顿+页码乱跳），松手才重排
            guard !typographySliderEditing else { return }
            commitTypographyRepaginate()
        }
        .onChange(of: pageMode) { old, new in
            inheritPositionOnModeSwitch(from: old, to: new)
        }
        .onChange(of: colorScheme) { _, _ in
            repaginate(size: lastSize, keepProgress: true)
        }
        .onChange(of: themeId) { _, _ in
            refreshProcessedBody(keepProgress: true)
            repaginate(size: lastSize, keepProgress: true)
        }
        .onChange(of: chineseMode) { _, _ in
            refreshProcessedBody(keepProgress: true)
            repaginate(size: lastSize, keepProgress: true)
        }
        .onChange(of: chapterIndex) { _, _ in wakeChapterNav(); handleChapterChange() }
        .onChange(of: showMenu) { _, v in
            guard !isTransitioning else { return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                statusBarHiddenState = !v
            }
        }
        .onAppear { readerDidAppear(); wakeChapterNav() }
        .onAppear {
            isTransitioning = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) {
                isTransitioning = false
                readerLog("transitionEnd")
                statusBarHiddenState = !showMenu
                loadChaptersIfNeeded()
                refreshProcessedBody()
                loadCurrentChapter()
                // 无论转场期间有没有量到尺寸，这里都必须触发一次首排；
                // 量不到就用屏幕尺寸兜底（repaginate 内部还会再扣边距）。
                // 正文还在后台构建时 repaginate 内部延后，构建完成自动首排。
                repaginate(size: fallbackPageSize())
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                    preloadNextChapters()
                }
            }
            // 字体注册/归一化延后到首屏后，不占入场主线程
            normalizeCustomFontName()
            if brightness < 0 { brightness = 1 }  // 旧版跟随标记迁移为100%
            lastChapterChange = .now
            startReaderWatchdog()
        }
        .onDisappear {
            saveProgress()
            flushStats()
            if showTTSBar { tts.stop() }
        }
    }

    private var readerBody: some View {
        readerStage1
        .sheet(isPresented: $showSwitchSource) {
            SourceSwitchSheet(book: book) {
                // B8 换源保进度：用 applySwitch 映射好的 chapterIndex/offset
                chapterIndex = book.chapterIndex
                scrollInitial = book.chapterOffset
                restoredProgress = false
                pageIndex = 0
                pageCache.removeAll()
                pages = []
                chaptersLoaded = false
                loadChaptersIfNeeded()
                repaginate(size: lastSize)
                loadCurrentChapter()
            }
        }
                .overlay(alignment: .bottom) {
            if showTTSBar { TTSBarObserver(engine: tts) { ttsBar }.padding(.bottom, 90) }
        }
        .overlay(alignment: .topLeading) {
            if showTTSBar, tts.isPlaying, let rect = ttsHighlightRect {
                RoundedRectangle(cornerRadius: 6)
                    .fill(theme.foreground.opacity(0.10))
                    .frame(width: rect.width, height: rect.height)
                    .offset(x: rect.minX, y: rect.minY)
                    .allowsHitTesting(false)
            }
        }
        .onChange(of: ttsEngine?.currentParagraph) { _, _ in
            updateTTSHighlight()
        }
        .onChange(of: contentRevision) { _, _ in handleContentRevisionChange() }
        .overlay {
            if warmLight {
                Color.orange.opacity(0.10).ignoresSafeArea()
                    .allowsHitTesting(false)
            }
        }
        .overlay {
            if !showMenu, entryReady { EdgeTouchBlocker() }
        }
        // v1.0-6 阅读页不放返回钮，返回靠侧滑 zoom；下层书架模糊预览。
        .background { ZoomEdgeOnlyLimiter() }
        .background {
            if volumeKeyPaging {
                HiddenVolumeView().frame(width: 1, height: 1).opacity(0.01)
            }
        }
    }

    @State private var lastSize: CGSize = .zero
    @State private var baseInsets = EdgeInsets(top: 59, leading: 0, bottom: 34, trailing: 0)

    /// 目录只取元数据字段，正文 content 不进内存、用到哪章 fault 哪章。
    /// 旧版 @Query 全量 fetch，缓存全本的书（上千章带正文）在 push
    /// 转场期间同步物化，主线程被占满表现为点继续阅读卡死。
    /// 看门狗最多三次 5s/10s/20s；排出页即取消后续检查。
    private func handleSecondTick() {
        if entryReady, scenePhase == .active,
           Date.now.timeIntervalSince(lastPageTurnAt) < 180 {
            statSeconds += 1
        }
        if volumeKeyPaging, entryReady, !showMenu {
            let v = AVAudioSession.sharedInstance().outputVolume
            if !volumeBaselineReady {
                volumeBaselineReady = true
            } else if !(ttsEngine?.isPlaying ?? false) {
                if v > lastVolume + 0.01 {
                    pageMode == "scroll" ? scrollByScreen(-1) : turnPage(-1)
                } else if v < lastVolume - 0.01 {
                    pageMode == "scroll" ? scrollByScreen(1) : turnPage(1)
                }
            }
            lastVolume = v
        }
        if autoScroll, entryReady, !showMenu, scenePhase == .active,
           !(ttsEngine?.isPlaying ?? false) {
            if pageMode == "scroll" {
                if let tv = TTSHighlight.textView, tv.isScrollEnabled,
                   !tv.isDragging, !tv.isDecelerating {
                    tv.setContentOffset(
                        CGPoint(x: 0, y: tv.contentOffset.y + 36),
                        animated: true)
                }
            } else {
                autoScrollTick += 1
                if autoScrollTick >= 8 {
                    autoScrollTick = 0
                    turnPage(1)
                }
            }
        }
    }

    private func handleChapterChange() {
        NotificationCenter.default.post(name: .mohaiChapterChanged, object: nil)
        flushStats()
        if showTTSBar { tts.stop(); pendingTTSRestart = true }
        // v2.2 仿真跨章：保留旧章页与 PVC 挂载，新章分页就绪后卷角过渡；
        // 清空 pages 会卸载 PVC，新章只能无动画重置（章首回退上章末尾无翻页效果根因）。
        let keepOldPages = crossTurnDirection != 0 && !pages.isEmpty
        if !keepOldPages {
            pages = []
            everHadPages = false   // v1.5 新章重新允许首载骨架
            pageIndex = 0
        }
        processedBody = ""
        scrollAttributed = NSAttributedString()
        paginateFailed = false
        scrollProgress = scrollInitial
        book.chapterOffset = 0
        loadError = nil
        lastChapterChange = .now
        saveProgress()
        refreshProcessedBody()
        repaginate(size: lastSize)
        loadCurrentChapter()
        preloadNextChapters()
    }

    private func handleContentRevisionChange() {
        if showTTSBar, let engine = ttsEngine, engine.isPlaying,
           !processedBody.isEmpty {
            let ratio = engine.paragraphs.isEmpty ? 0
                : Double(engine.currentParagraph)
                    / Double(engine.paragraphs.count)
            pendingTTSRestart = false
            engine.start(text: processedBody, book: book.title,
                         chapter: chapterTitle)
            let idx = Int(ratio * Double(max(0, engine.paragraphs.count - 1)))
            if idx > 0 { engine.jump(to: idx) }
        }
    }

    private func startReaderWatchdog() {
        Task { @MainActor in
            let steps: [(Int, Double)] = [(1, 4), (2, 4), (3, 4)]  // v1.0-5 8s 落失败态
            for (n, delay) in steps {
                try? await Task.sleep(for: .seconds(delay))
                if !pages.isEmpty { return }
                readerLog("watchdog(\(n))")
                readerWatchdogLog()
                if contentState != .ready {
                    if n == 1 { loadTimedOut = true }
                } else if !bodyBuilding {
                    repaginate(size: fallbackPageSize())
                }
                if n >= 2, pages.isEmpty {
                    entryReady = true  // 超时兜底，不灰白锁死
                    if contentState == .ready { paginateFailed = true }
                    else if loadError == nil {
                        loadError = "加载超时，可重试或换源"
                    }
                }
            }
        }
    }

    private func readerWatchdogLog() {
        let chaptersCount: Int = chapters.count
        let bodyChars: Int = processedBody.count
        launchLog("reader watchdog pages empty chapters=\(chaptersCount) bodyChars=\(bodyChars)")
    }

    private func readerDidAppear() {
        if !["curl","cover","slide","fade","scroll"].contains(pageMode) { pageMode = "curl" }
        if !didStartReaderLog {
            didStartReaderLog = true
            readerLog("appear chapter=\(chapterIndex) mode=\(pageMode)")
        }
        launchLog("reader appear chapter=\(chapterIndex) mode=\(pageMode)")
    }

    private func loadChaptersIfNeeded() {
        guard !chaptersLoaded else { return }
        readerLog("chaptersFetchStart")
        let t0 = Date.now
        let bookId = book.id
        var descriptor = FetchDescriptor<Chapter>(
            predicate: #Predicate { $0.bookId == bookId },
            sortBy: [SortDescriptor(\.index)])
        descriptor.propertiesToFetch = [\.id, \.bookId, \.index, \.title,
                                        \.url, \.volumeTitle, \.isCached]
        chapters = (try? context.fetch(descriptor)) ?? []
        chaptersLoaded = true
        readerLog("chaptersFetchEnd count=\(chapters.count) ms=\(Int(Date.now.timeIntervalSince(t0) * 1000))")
        launchLog("reader chapters loaded count=\(chapters.count) ms=\(Int(Date.now.timeIntervalSince(t0) * 1000))")
    }

    /// 首屏出字后才做的事：加载批注/替换规则、注册导入字体、挂 HUD 等。
    private func scheduleEntryReady() {
        guard !entryReady else { return }
        readerLog("firstPageReady")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
            guard !entryReady else { return }
            entryReady = true
            readerLog("entryReady")
            loadAuxDataIfNeeded()
            Task.detached(priority: .utility) {
                Self.registerImportedFonts()
            }
        }
    }

    private func loadAuxDataIfNeeded() {
        guard !auxLoaded else { return }
        auxLoaded = true
        readerLog("auxFetchStart")
        let t0 = Date.now
        let bookId = book.id
        notes = (try? context.fetch(FetchDescriptor<Note>(
            predicate: #Predicate { $0.bookId == bookId }))) ?? []
        replaceRules = (try? context.fetch(FetchDescriptor<ReplaceRule>(
            predicate: #Predicate { $0.enabled }))) ?? []
        readerLog("auxFetchEnd notes=\(notes.count) rules=\(replaceRules.count) ms=\(Int(Date.now.timeIntervalSince(t0) * 1000))")
        if !replaceRules.isEmpty || !notes.isEmpty {
            refreshProcessedBody(keepProgress: true)
        }
    }

    /// 正文构建下主线程：替换规则正则 + 繁简 ICU 转写 + 整章属性串/高亮扫描
    /// 全部在 detached 里做，主线程只赋值。token+chapterIndex 丢弃过期结果。
    private func refreshProcessedBody(keepProgress: Bool = false) {
        contentRevision += 1
        bodyBuildToken += 1
        let token = bodyBuildToken
        let revision = contentRevision
        let forChapter = chapterIndex
        let rawBody = (chapter?.content.isEmpty == false) ? chapter!.content : ""
        let rawTitle = chapter?.title ?? "第 \(chapterIndex + 1) 章"
        let rules = replaceRules
            .filter { $0.bookId.isEmpty || $0.bookId == book.id }
            .sorted { $0.sortIndex < $1.sortIndex }
            .map { (pattern: $0.pattern, replacement: $0.replacement, isRegex: $0.isRegex) }
        let mode = chineseMode
        let typo = typography
        let foreground = UIColor(theme.foreground)
        let marks = highlights
        bodyBuilding = true
        readerLog("bodyBuildStart chapter=\(forChapter) rawChars=\(rawBody.count) rules=\(rules.count) marks=\(marks.count)")
        Task.detached(priority: .userInitiated) {
            let t0 = Date.now
            func apply(_ text: String) -> String {
                var result = text
                for rule in rules {
                    result = rule.isRegex
                        ? result.replacingOccurrences(
                            of: rule.pattern, with: rule.replacement,
                            options: .regularExpression)
                        : result.replacingOccurrences(
                            of: rule.pattern, with: rule.replacement)
                }
                return result
            }
            var body = ChineseConverter.convert(apply(rawBody), mode: mode)
            if body.count > 150000 { body = String(body.prefix(150000)) }
            let title = apply(rawTitle)
            let attributed = PageBox([typo.attributedText(
                title: title, body: body,
                foreground: foreground, highlights: marks)])
            let ms = Int(Date.now.timeIntervalSince(t0) * 1000)
            await MainActor.run {
                guard token == bodyBuildToken, revision == contentRevision,
                      forChapter == chapterIndex else { return }
                bodyBuilding = false
                processedBody = body
                scrollAttributed = attributed.pages.first ?? NSAttributedString()
                readerLog("bodyReady chapter=\(forChapter) chars=\(body.count) ms=\(ms)")
                if !body.isEmpty { scheduleEntryReady() }
                if pendingTTSRestart, showTTSBar, !body.isEmpty {
                    pendingTTSRestart = false
                    tts.start(text: body, book: book.title,
                              chapter: chapterTitle)
                }
                launchLog("reader body ready chars=\(body.count) ms=\(ms)")
                repaginate(size: fallbackPageSize(), keepProgress: keepProgress)
            }
        }
    }

    private func scheduleSaveProgress() {
        saveTask?.cancel()
        saveTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(400))
            if !Task.isCancelled { saveProgress() }
        }
    }

    /// 保存进度：pages 为空不写 offset，避免旧章比例串到新章。
    private func saveProgress() {
        book.chapterIndex = chapterIndex
        if !pages.isEmpty {
            book.chapterOffset = min(1, max(0, progress))
        }
        book.lastReadAt = .now
        try? context.save()
    }

    // MARK: 仿真卷角 / 上下滚动

    @ViewBuilder
    private func readerContent(size: CGSize, insets rawInsets: EdgeInsets)
        -> some View {
        let insets = showReaderHUD
            ? EdgeInsets(top: rawInsets.top + 26, leading: rawInsets.leading,
                         bottom: rawInsets.bottom, trailing: rawInsets.trailing)
            : rawInsets
        if contentState != .ready,
           !(crossTurnDirection != 0 && !pages.isEmpty
             && contentState != .failed) {
            // v2.2 跨章加载中保留旧页（PVC 不卸载），失败才落状态页
            contentStateView
        } else if paginateFailed, pages.isEmpty {
            VStack(spacing: 12) {
                Button("排版失败，点此重试") {
                    paginateFailed = false
                    refreshProcessedBody()
                    repaginate(size: fallbackPageSize())
                }
                .buttonStyle(PressableProminentButtonStyle())
                stateActionButtons
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background { ReaderNavGestureLayer() }
        } else if (pageMode == "scroll" && scrollAttributed.length == 0) || (pageMode != "scroll" && pages.isEmpty && !everHadPages) {
            VStack(spacing: 12) {
                SkeletonShimmer().frame(width: 220, height: 16).clipShape(Capsule())
                SkeletonShimmer().frame(width: 160, height: 16).clipShape(Capsule())
                Text(bodyBuilding || processedBody.isEmpty ? "加载中…" : "正在排版…")
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background { ReaderNavGestureLayer() }
        } else {
        if pageMode == "scroll" {
            ReaderTextView(
                attributedText: scrollAttributed,
                scrollable: true,
                onSelection: handleSelection,
                onScrollProgress: { scrollProgress = $0 },
                onScrollMetrics: handleScrollMetrics,
                onEdgeTap: handleEdgeTap,
                gesturesEnabled: !showMenu && !showSettings
                    && !showTOC && !showSwitchSource,
                initialScrollProgress: scrollInitial,
                initialCharOffset: scrollInitialCharOffset,
                revision: chapterIndex ^ processedBody.count
                    ^ Int(fontSize * 10) ^ theme.id.hashValue)
                .id(chapterIndex)
                .padding(.horizontal, 22)
                .padding(.top, rawInsets.top + 20)
                .padding(.bottom, rawInsets.bottom + 16)
                .ignoresSafeArea(edges: .top)
        } else if pageMode != "curl" {
            PagedPageView(pages: pages, pageIndex: $pageIndex,
                         chapterIndex: chapterIndex,
                         pagesChapterIndex: pagesChapterIndex ?? chapterIndex,
                         crossDirection: $crossTurnDirection,
                         contentRevision: contentRevision,
                         mode: pageMode,
                         background: theme.background, foreground: theme.foreground,
                         insets: rawInsets,
                         onEdgeTap: handleEdgeTap,
                         onSelection: handleSelection,
                         onMeasure: handleMeasure,
                         gesturesEnabled: !showMenu && !showSettings
                             && !showTOC && !showSwitchSource)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .ignoresSafeArea()
        } else {
            CurlPageView(pages: pages, pageIndex: $pageIndex,
                         chapterIndex: chapterIndex,
                         pagesChapterIndex: pagesChapterIndex ?? chapterIndex,
                         crossDirection: $crossTurnDirection,
                         contentRevision: contentRevision,
                         background: theme.background, foreground: theme.foreground,
                         insets: rawInsets,
                         onEdgeTap: handleEdgeTap,
                         onSelection: handleSelection,
                         onMeasure: handleMeasure,
                         gesturesEnabled: !showMenu && !showSettings
                             && !showTOC && !showSwitchSource)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .ignoresSafeArea()
        }
        }
    }

    /// E组：失败/空态操作行：重试 / 换源 / 返回。
    private var stateActionButtons: some View {
        HStack(spacing: 12) {
            Button("重试") { loadCurrentChapter(force: true) }
                .buttonStyle(PressableProminentButtonStyle())
            Button("换源") { showSwitchSource = true }
                .buttonStyle(PressableBorderedButtonStyle())
            Button("返回") { dismiss() }
                .buttonStyle(PressableBorderedButtonStyle())
        }
    }

    /// 加载中 / 失败 / 空正文状态页，绝不显示假正文。
    private var contentStateView: some View {
        VStack(spacing: 16) {
            Text(chapterTitle)
                .font(.headline)
                .foregroundStyle(theme.foreground)
            switch contentState {
            case .loading:
                if loadTimedOut {
                    Button("这一章加载超时，点此重试") {
                        loadTimedOut = false
                        loadCurrentChapter(force: true)
                        repaginate(size: lastSize)
                    }
                    .buttonStyle(PressableProminentButtonStyle())
                }
                ProgressView()
                Text("正在加载 第 \(chapterIndex + 1) 章")
                    .foregroundStyle(.secondary)
            case .failed:
                Image(systemName: "exclamationmark.triangle")
                    .foregroundStyle(.orange)
                Text(loadError ?? "加载失败")
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                stateActionButtons
            default:
                Text(chapters.isEmpty
                     ? "这本书还没有目录，回到详情页重新加载"
                     : "本章正文为空")
                    .foregroundStyle(.secondary)
                stateActionButtons
            }
        }
        .padding(32)
        .background { ReaderNavGestureLayer() }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    /// 拉取当前章正文：防重复，成功写回缓存，失败保留原因。
    private func loadCurrentChapter(force: Bool = false) {
        guard let chapter else {
            loadError = "这本书还没有目录，回到详情页重新加载"
            return
        }
        guard chapter.content.isEmpty else { return }
        if loadingChapterIndex == chapterIndex, !force { return }
        let targetIndex = chapterIndex
        loadingChapterIndex = targetIndex
        loadError = nil
        Task { @MainActor in
            defer {
                if loadingChapterIndex == targetIndex {
                    loadingChapterIndex = nil
                }
            }
            guard let source = await loadLegadoSource() else {
                if chapterIndex == targetIndex {
                    loadError = "找不到这本书的书源，可能已被删除"
                }
                return
            }
            let info = ChapterInfo(index: chapter.index, title: chapter.title,
                                   url: chapter.url,
                                   volumeTitle: chapter.volumeTitle)
            do {
                let text = try await LegadoEngine()
                    .chapterContent(source: source, chapter: info)
                if text.isEmpty {
                    if chapterIndex == targetIndex {
                        loadError = "正文解析为空，这个来源可能需要 JS 或登录"
                    }
                    return
                }
                chapter.content = text
                chapter.isCached = true
                try? context.save()
                if chapterIndex == targetIndex {
                    refreshProcessedBody()
                    repaginate(size: lastSize)
                }
            } catch {
                if chapterIndex == targetIndex, !force {
                    // v1.0-5 失败自动退避重试一次再落失败态
                    try? await Task.sleep(for: .seconds(1))
                    if chapterIndex == targetIndex {
                        loadingChapterIndex = nil
                        loadCurrentChapter(force: true)
                    }
                } else if chapterIndex == targetIndex {
                    loadError = "正文加载失败：\(error.localizedDescription)"
                }
            }
        }
    }

    /// 拿到实测尺寸后若与当前分页尺寸差 > 1pt，按实测重排一次。
    private func handleMeasure(_ size: CGSize) {
        guard size.width > 60, size.height > 60 else { return }
        let diff = max(abs(size.width - measuredTextSize.width),
                       abs(size.height - measuredTextSize.height))
        // v2.6 尺寸缓存：每页 hosting onAppear 都报同一尺寸，
        // 相同尺寸直接返回，不写 @State/不打日志，免连点时反复重算 body。
        guard diff > 0.5 else { return }
        measuredTextSize = size          // 转场期间也记录，只跳过重排
        readerLog("measure(\(Int(size.width)),\(Int(size.height)))")
        guard !isTransitioning else { return }
        let loopDiff = max(abs(size.width - lastMeasureRepaginateSize.width),
                           abs(size.height - lastMeasureRepaginateSize.height))
        if diff > 1, loopDiff > 1, lastSize.width > 0 {
            lastMeasureRepaginateSize = size
            repaginate(size: lastSize, keepProgress: true)
        }
    }

    private func fallbackPageSize() -> CGSize {
        if lastSize.width > 0 { return lastSize }
        if firstGeometrySize.width > 0 { return firstGeometrySize }
        let bounds: CGRect = UIScreen.main.bounds
        return CGSize(width: bounds.width, height: bounds.height - 120)
    }

    private func normalizeCustomFontName() {
        if customFontName == "sans"
            || customFontName == "PingFangSC-Regular" {
            customFontName = ""
            return
        }
        if !customFontName.isEmpty,
           UIFont(name: customFontName, size: 17) == nil {
            customFontName = ""
        }
    }

    private func closeMenu() {
        withAnimation(Motion.menu) {
            showMenu = false
            menuTab = nil
        }
        wakeChapterNav()
    }

    private func handleEdgeTap(_ zone: Int) {
        if showMenu {
            closeMenu()
            return
        }
        if pageMode != "scroll" {
            switch zone {
            case -1: turnPage(-1); return
            case 1: turnPage(1); return
            default: break
            }
        }
        withAnimation(Motion.menu) { showMenu.toggle() }
        if !showMenu { menuTab = nil }
    }

    /// 音量键滚动一屏（到顶/到底由越界跨章处理）。
    private func scrollByScreen(_ delta: Int) {
        guard let tv = TTSHighlight.textView, tv.isScrollEnabled else { return }
        let maxOffset = max(0, tv.contentSize.height - tv.bounds.height)
        let target = min(maxOffset, max(0, tv.contentOffset.y
            + CGFloat(delta) * tv.bounds.height * 0.9))
        tv.setContentOffset(CGPoint(x: 0, y: target), animated: true)
    }

    private func flushStats() {
        guard statSeconds > 0 || statChars > 0 else { return }
        let day = Calendar.current.startOfDay(for: .now)
        let bookId = book.id
        let descriptor = FetchDescriptor<ReadingStat>(
            predicate: #Predicate { $0.day == day && $0.bookId == bookId })
        if let existing = try? context.fetch(descriptor).first {
            existing.seconds += statSeconds
            existing.chars += statChars
        } else {
            context.insert(ReadingStat(day: day, bookId: bookId,
                                       seconds: statSeconds,
                                       chars: statChars))
        }
        try? context.save()
        statSeconds = 0
        statChars = 0
    }

    /// v2.6 滑杆松手才重排，锚点=当前页首字在全文中的位置，
    /// 重排后落到含锚点的页，不用百分比粗估跳页。
    private func sliderEditingChanged(_ editing: Bool) {
        typographySliderEditing = editing
        if editing {
            if pageSlices.indices.contains(pageIndex) {
                pendingAnchorChar = pageSlices[pageIndex].charRange.location
            } else if pages.indices.contains(pageIndex) {
                pendingAnchorChar = pages[..<pageIndex].reduce(0) { $0 + $1.length }
            }
        } else {
            commitTypographyRepaginate()
        }
    }

    /// v2.6 模式切换继承位置（字符锚点）：仿真→滚动以当前页首字
    /// 换算滚动进度；滚动→仿真以滚动进度换算字符落到含锚点的整页。
    /// 半行处理：滚动初始偏移在 ReaderTextView 里向下对齐整行行首。
    private func inheritPositionOnModeSwitch(from old: String, to new: String) {
        guard old != new, !pages.isEmpty else { return }
        let fullLen = max(fullAttributed.length, scrollAttributed.length)
        guard fullLen > 0 else { return }
        if new == "scroll" {
            let anchor: Int
            if pageSlices.indices.contains(pageIndex) {
                anchor = pageSlices[pageIndex].charRange.location
            } else {
                anchor = pages[..<min(pageIndex, pages.count)]
                    .reduce(0) { $0 + $1.length }
            }
            let fraction = min(1, max(0, Double(anchor) / Double(fullLen)))
            scrollInitial = fraction
            scrollProgress = fraction
            scrollInitialCharOffset = anchor   // 精确字符偏移优先于比例
        } else if old == "scroll" {
            scrollInitialCharOffset = nil
            let anchor = Int(scrollProgress * Double(fullLen))
            if !pageSlices.isEmpty {
                pageIndex = pageSlices.lastIndex {
                    $0.charRange.location <= anchor
                } ?? 0
            } else {
                var acc = 0
                for (i, pg) in pages.enumerated() {
                    pageIndex = i
                    if acc + pg.length > anchor { break }
                    acc += pg.length
                }
            }
            pageIndex = min(max(0, pageIndex), max(0, pages.count - 1))
        }
    }

    private func commitTypographyRepaginate() {
        refreshProcessedBody(keepProgress: true)
        repaginate(size: lastSize, keepProgress: true)
    }

    private func turnPage(_ delta: Int) {
        // v2.6 提交守卫：菜单/设置/目录打开时任何翻页提交一律拒绝
        guard !showMenu, !showSettings, !showTOC, !showSwitchSource else { return }
        autoScrollTick = 0
        let next = pageIndex + delta
        if pages.indices.contains(next) {
            pageIndex = next
        } else if delta > 0 {
            crossChapter(forward: true)
        } else if delta < 0 {
            crossChapter(forward: false)
        }
    }

    /// 跨章：前进落新章第一页，后退落上一章最后一页；到头 toast。
    private func crossChapter(forward: Bool) {
        // 防重复跨章
        guard Date.now.timeIntervalSince(lastChapterChange) > 0.8 else { return }
        if forward {
            guard let next = nextChapterIndex else {
                showToast("已经是最后一章")
                return
            }
            landOnLastPage = false
            scrollInitial = 0
            crossTurnDirection = pageMode == "scroll" || pages.isEmpty ? 0 : 1
            chapterIndex = next
        } else {
            guard let previous = previousChapterIndex else {
                showToast("已经是第一章")
                return
            }
            landOnLastPage = true
            scrollInitial = 1
            crossTurnDirection = pageMode == "scroll" || pages.isEmpty ? 0 : -1
            chapterIndex = previous
        }
    }

    /// 滚动模式跨章：不用比例阈值，看越界量——顶部下拉超过 60pt 回上一章，
    /// 底部上拉超过 60pt 进下一章；0.8 秒防抖。轻微回弹不会误跳。
    private func handleScrollMetrics(_ metrics: ReaderScrollMetrics) {
        guard contentState == .ready,
              Date.now.timeIntervalSince(lastChapterChange) > 0.8 else { return }
        let maxOffset = metrics.contentSizeH - metrics.boundsH
        let overscroll = metrics.contentOffsetY < -60
            || metrics.contentOffsetY > maxOffset + 60
        guard overscroll else { scrollOverscrollSince = nil; return }
        // B7 越界须持续 0.25s，强力回弹瞬间越界不误跨章
        if scrollOverscrollSince == nil {
            scrollOverscrollSince = .now
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.26) {
                if let since = scrollOverscrollSince,
                   Date.now.timeIntervalSince(since) >= 0.25 {
                    scrollOverscrollSince = nil
                    if metrics.contentOffsetY < -60,
                       previousChapterIndex != nil {
                        crossChapter(forward: false)
                    } else if metrics.contentOffsetY > maxOffset + 60,
                              nextChapterIndex != nil {
                        crossChapter(forward: true)
                    }
                }
            }
        }
    }

    // MARK: 分页与预加载

    private func cacheKey(size: CGSize) -> String {
        "\(chapterIndex)|\(processedBody.count)|\(Int(measuredTextSize.width))x\(Int(measuredTextSize.height))|\(Int(size.width))x\(Int(size.height))|\(fontSize)|\(lineSpacing)|\(paragraphSpacing)|\(indentChars)|\(textAlignment)|\(fontWeight)|\(customFontName)|\(theme.id)|\(showReaderHUD)|\(chineseMode)|\(highlights.count)|\(replaceRules.map { "\($0.sortIndex):\($0.pattern)=\($0.replacement)" }.joined(separator: ","))"
    }

    private func repaginate(size: CGSize, keepProgress: Bool = false) {
        guard !isTransitioning else { return }
        guard size.width > 0 else { return }
        // 正文后台构建中：不拿空正文排标题页，构建完成会自动首排。
        if bodyBuilding { return }
        lastSize = size
        let fraction = progress
        let key = cacheKey(size: size)
        if let cached = pageCache[key] {
            pageCacheOrder.removeAll { $0 == key }
            pageCacheOrder.append(key)
            applyPages(cached, fraction: fraction, keepProgress: keepProgress,
                       slices: slicesCache[key], full: fullCache[key])
            return
        }
        let pageSize = (measuredTextSize.width > 80
                        && measuredTextSize.height > 80)
            ? measuredTextSize
            : CGSize(width: max(80, size.width - 44),
                     height: max(80, size.height - 56))
        if paginatingKey == key { return }
        paginatingKey = key
        readerLog("repaginateStart(chapter=\(chapterIndex),bodyLen=\(processedBody.count))")
        launchLog("reader paginate start chapter=\(chapterIndex) chars=\(processedBody.count)")
        paginateToken += 1
        let token = paginateToken
        let forChapter = chapterIndex
        let title = chapterTitle
        let body = processedBody
        let typo = typography
        let foreground = UIColor(theme.foreground)
        let marks = highlights
        Self.paginateQueue.async {
            let r = ReaderPaginator.paginateWithSlices(
                title: title, body: body, size: pageSize,
                typography: typo, foreground: foreground,
                highlights: marks)
            let box = PageBox(r.pages)
            let slices = r.slices
            let full = r.full
            DispatchQueue.main.async {
                if paginatingKey == key { paginatingKey = nil }
                guard token == paginateToken, forChapter == chapterIndex else { return }
                readerLog("repaginateEnd(pages=\(box.pages.count))")
                launchLog("reader paginate end pages=\(box.pages.count)")
                // v1.6 首帧同源：用与渲染同配置的 UITextView 在主线程复核切片，
                // 消除独立 NSLayoutManager 与 UITextView 的每页一行漂移。
                let ms = ReaderTextView.measureSlices(full: full, size: pageSize)
                let useSlices = ms.isEmpty ? slices : ms
                let usePages = ms.isEmpty ? box.pages
                    : ms.map { full.attributedSubstring(from: $0.charRange) }
                pageCache[key] = usePages
                slicesCache[key] = useSlices
                fullCache[key] = full
                pageCacheOrder.removeAll { $0 == key }
                pageCacheOrder.append(key)
                while pageCacheOrder.count > 3 {
                    let k = pageCacheOrder.removeFirst()
                    pageCache[k] = nil
                    slicesCache[k] = nil
                    fullCache[k] = nil
                }
                applyPages(usePages, fraction: fraction,
                           keepProgress: keepProgress, slices: useSlices, full: full)
            }
        }
    }

    /// v1.4 取第 i 页切片（越界兜底 nil）。
    private func slice(at i: Int) -> ReaderPaginator.PageSlice? {
        pageSlices.indices.contains(i) ? pageSlices[i] : nil
    }
    /// v1.4 渲染端同源切片回传：仅当变化时更新，防 updateUIView 循环。
    func adoptLiveSlices(_ s: [ReaderPaginator.PageSlice]) {
        guard !s.isEmpty, fullAttributed.length > 0 else { return }
        let same = s.count == pageSlices.count
            && zip(s, pageSlices).allSatisfy {
                abs($0.startY - $1.startY) < 0.5 && abs($0.height - $1.height) < 0.5
            }
        guard !same else { return }
        // v1.5 防越界崩溃：切片 charRange 必须落在当前全文内，否则丢弃（防旧切片 substring 新全文 NSRangeException）。
        let total = fullAttributed.length
        guard s.allSatisfy({ $0.charRange.location >= 0
            && $0.charRange.location + $0.charRange.length <= total }) else { return }
        pageSlices = s
        pages = s.map { fullAttributed.attributedSubstring(from: $0.charRange) }
    }

    private func applyPages(_ newPages: [NSAttributedString],
                            fraction: Double, keepProgress: Bool,
                            slices: [ReaderPaginator.PageSlice]? = nil,
                            full: NSAttributedString? = nil) {
        // v1.5 灰字根因：新页为空时保留旧页，绝不掉进灰骨架/空白卡死。
        if newPages.isEmpty, !pages.isEmpty {
            if let slices { pageSlices = slices }
            if let full { fullAttributed = full }
            return
        }
        pages = newPages
        if !newPages.isEmpty {
            everHadPages = true
            pagesChapterIndex = chapterIndex
        }
        if let slices { pageSlices = slices }
        if let full { fullAttributed = full }
        if !newPages.isEmpty, !processedBody.isEmpty { scheduleEntryReady() }
        pageIndex = keepProgress
            ? min(max(0, Int(fraction * Double(pages.count))),
                  max(0, pages.count - 1))
            : min(pageIndex, max(0, pages.count - 1))
        // v2.6 字符锚点优先于百分比：落到含锚点字符的页
        if let anchor = pendingAnchorChar, !pages.isEmpty {
            pendingAnchorChar = nil
            if let slices, !slices.isEmpty {
                pageIndex = slices.lastIndex {
                    $0.charRange.location <= anchor
                } ?? 0
            } else {
                var acc = 0
                for (i, pg) in pages.enumerated() {
                    if acc + pg.length > anchor { pageIndex = i; break }
                    acc += pg.length
                    pageIndex = i
                }
            }
            pageIndex = min(max(0, pageIndex), pages.count - 1)
        }
        if !restoredProgress, !pages.isEmpty, !processedBody.isEmpty {
            restoredProgress = true
            pageIndex = min(Int(book.chapterOffset * Double(pages.count)),
                            pages.count - 1)
            pageIndex = max(0, pageIndex)
            scrollProgress = book.chapterOffset
        }
        if landOnLastPage, !pages.isEmpty, !processedBody.isEmpty {
            landOnLastPage = false
            pageIndex = pages.count - 1
        }
        // v2.2 跨章前进落新章首版（跨章时保留了旧 pageIndex，不能沿用）
        if crossTurnDirection > 0, !pages.isEmpty, !processedBody.isEmpty {
            pageIndex = 0
        }
    }

    /// 预加载后 3 章：有 URL 且未缓存的先取正文，再后台分页。
    private func preloadNextChapters() {
        let upcoming = chapters.filter {
            $0.index > chapterIndex && $0.index <= chapterIndex + 3
        }
        guard !upcoming.isEmpty else { return }
        let size = lastSize
        let typo = typography
        let foreground = UIColor(theme.foreground)
        Task { @MainActor in
            for chapter in upcoming where chapter.content.isEmpty && !chapter.url.isEmpty {
                if let source = await loadLegadoSource() {
                    let info = ChapterInfo(index: chapter.index, title: chapter.title,
                                           url: chapter.url,
                                           volumeTitle: chapter.volumeTitle)
                    if let text = try? await LegadoEngine()
                        .chapterContent(source: source, chapter: info),
                       !text.isEmpty {
                        chapter.content = text
                        chapter.isCached = true
                    }
                }
            }
            try? context.save()
            // 后台分页预热
            let texts = upcoming.map { ($0.index, $0.title, $0.content) }
            Task.detached(priority: .background) {
                for (_, title, content) in texts where !content.isEmpty {
                    _ = ReaderPaginator.paginate(
                        title: title, body: content,
                        size: CGSize(width: size.width - 44, height: size.height - 56),
                        typography: typo, foreground: foreground)
                }
            }
        }
    }

    private func loadLegadoSource() async -> LegadoSource? {
        let sourceId = book.sourceId
        let descriptor = FetchDescriptor<BookSource>(
            predicate: #Predicate { $0.id == sourceId })
        guard let stored = try? context.fetch(descriptor).first else { return nil }
        return try? JSONDecoder().decode(LegadoSource.self,
                                         from: Data(stored.rawJSON.utf8))
    }

    // MARK: 选中动作

    private func handleSelection(_ action: ReaderSelectionAction, _ text: String) {
        switch action {
        case .highlight:
            context.insert(Note(bookId: book.id, chapterIndex: chapterIndex,
                                selectedText: text, note: ""))
            try? context.save()
            repaginate(size: lastSize, keepProgress: true)
            showToast("已高亮划线")
        case .annotate:
            annotationDraft = ""
            annotateText = text
        case .purify:
            let rule = ReplaceRule(
                name: "净化：\(text.prefix(12))",
                pattern: NSRegularExpression.escapedPattern(for: text),
                replacement: "", isRegex: true, bookId: book.id)
            context.insert(rule)
            try? context.save()
            repaginate(size: lastSize, keepProgress: true)
            showToast("已生成净化规则，这段文字以后自动去掉")
        }
    }

    private func saveAnnotation() {
        guard let text = annotateText else { return }
        context.insert(Note(bookId: book.id, chapterIndex: chapterIndex,
                            selectedText: text, note: annotationDraft))
        try? context.save()
        annotateText = nil
        repaginate(size: lastSize, keepProgress: true)
        showToast("批注已保存")
    }

    private func showToast(_ message: String) {
        withAnimation(Motion.standard) { toast = message }
        Task {
            try? await Task.sleep(for: .seconds(2.5))
            withAnimation(Motion.standard) { toast = nil }
        }
    }

    // MARK: 玻璃菜单（胶囊 ⇄ 横条形变）

    /// v2.8 恢复原液态玻璃菜单（胶囊横条+展开面板）；番茄式布局移入设置页。
    private var glassMenu: some View {
        Group {
            if #available(iOS 26.0, *) {
                GlassEffectContainer(spacing: 8) {
                    VStack(spacing: 8) {
                        if let menuTab {
                            expandedPanel(menuTab)
                                .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 32, style: .continuous))
                                .glassEffectID("reader-panel", in: glassNamespace)
                                .glassEffectTransition(.matchedGeometry)
                                .transition(.opacity.combined(with: .scale(scale: 0.96, anchor: .bottom)))
                        }
                        menuBarContent
                            .padding(.horizontal, 10).padding(.vertical, 6)
                            .frame(maxWidth: menuTab == nil ? 340 : .infinity)
                            .glassEffect(.clear.interactive(), in: Capsule(style: .continuous))
                            .glassEffectID("reader-menu", in: glassNamespace)
                            .glassEffectTransition(.matchedGeometry)
                    }
                }
            } else {
                VStack(spacing: 8) {
                    if let menuTab { expandedPanel(menuTab).glassSurface(cornerRadius: 32) }
                    menuBarContent
                        .padding(.horizontal, 10).padding(.vertical, 6)
                        .frame(maxWidth: menuTab == nil ? 340 : .infinity)
                        .glassSurface(cornerRadius: 28)
                }
            }
        }
        .animation(Motion.standard, value: menuTab)
    }

    /// 番茄式快捷面板：只在设置页出现，与菜单/设置共用同一批 @AppStorage 绑定（单一数据源，不另存状态）。
    private var tomatoPanel: some View {
        VStack(spacing: 14) {
            // 亮度 + 护眼
            HStack(spacing: 10) {
                Text("亮度").font(.subheadline).frame(width: 36, alignment: .leading)
                Slider(value: brightnessBinding, in: 0.05...1)
                Button {
                    warmLight.toggle()
                } label: {
                    HStack(spacing: 2) {
                        Text("护眼").font(.subheadline)
                        Image(systemName: warmLight ? "eye.fill" : "eye.slash")
                            .font(.caption)
                    }
                    .foregroundStyle(warmLight ? Color.accentColor : theme.foreground)
                }
                .buttonStyle(PressableButtonStyle())
            }
            HStack(spacing: 10) {
                Text("").frame(width: 36)
                Button {
                    brightness = 1
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: brightness >= 0.999 ? "checkmark.circle.fill" : "circle")
                        Text("跟随系统亮度（100%）").font(.subheadline)
                    }
                    .foregroundStyle(brightness >= 0.999 ? Color.accentColor : theme.foreground)
                }.buttonStyle(PressableButtonStyle())
                Spacer(minLength: 0)
            }
            // 字号 A- 数值 A+ 字体
            HStack(spacing: 10) {
                Text("字号").font(.subheadline).frame(width: 36, alignment: .leading)
                Button {
                    fontSize = max(14, fontSize - 0.5)
                    commitTypographyRepaginate()
                } label: {
                    Text("A-").font(.body)
                        .frame(maxWidth: .infinity, minHeight: 38)
                        .background(Capsule().fill(Color.primary.opacity(0.07)))
                }.buttonStyle(PressableButtonStyle())
                Text("\(Int(fontSize))").monospacedDigit().frame(width: 26)
                Button {
                    fontSize = min(30, fontSize + 0.5)
                    commitTypographyRepaginate()
                } label: {
                    Text("A+").font(.body)
                        .frame(maxWidth: .infinity, minHeight: 38)
                        .background(Capsule().fill(Color.primary.opacity(0.07)))
                }.buttonStyle(PressableButtonStyle())
                Button { settingsTab = "排版" } label: {
                    HStack(spacing: 2) {
                        Text(customFontName.isEmpty ? "系统字体" : "字体")
                            .font(.subheadline).lineLimit(1)
                        Image(systemName: "chevron.right").font(.caption2)
                    }
                    .padding(.horizontal, 10).frame(minHeight: 38)
                    .background(Capsule().fill(Color.primary.opacity(0.07)))
                }.buttonStyle(PressableButtonStyle())
            }
            // 颜色（主题圆点）
            HStack(spacing: 10) {
                Text("颜色").font(.subheadline).frame(width: 36, alignment: .leading)
                ForEach(ReadingTheme.all) { item in
                    Button {
                        withAnimation(Motion.standard) { themeId = item.id }
                    } label: {
                        Circle().fill(item.background)
                            .frame(width: 34, height: 34)
                            .overlay(Circle().strokeBorder(
                                themeId == item.id ? Color.accentColor
                                    : Color.primary.opacity(0.25),
                                lineWidth: themeId == item.id ? 2 : 1))
                    }.buttonStyle(PressableButtonStyle())
                }
                Spacer(minLength: 0)
            }
            // 背景（主题色块）
            HStack(spacing: 10) {
                Text("背景").font(.subheadline).frame(width: 36, alignment: .leading)
                ForEach(ReadingTheme.all) { item in
                    Button {
                        withAnimation(Motion.standard) { themeId = item.id }
                    } label: {
                        RoundedRectangle(cornerRadius: 8)
                            .fill(item.background)
                            .frame(width: 44, height: 30)
                            .overlay {
                                Text(item.name).font(.caption2)
                                    .foregroundStyle(item.foreground)
                            }
                            .overlay(RoundedRectangle(cornerRadius: 8)
                                .strokeBorder(
                                    themeId == item.id ? Color.accentColor
                                        : Color.primary.opacity(0.2),
                                    lineWidth: themeId == item.id ? 2 : 1))
                    }.buttonStyle(PressableButtonStyle())
                }
                Spacer(minLength: 0)
            }
            // 翻页方式胶囊（仿真/覆盖/平移/淡入/上下）
            HStack(spacing: 10) {
                Text("翻页").font(.subheadline).frame(width: 36, alignment: .leading)
                PageModeSegmented(pageMode: $pageMode, isDark: isDark)
            }
            // 其他：间距设置 / 更多
            HStack(spacing: 10) {
                Text("其他").font(.subheadline).frame(width: 36, alignment: .leading)
                Button { settingsTab = "排版" } label: {
                    Text("间距设置").font(.subheadline)
                        .frame(maxWidth: .infinity, minHeight: 38)
                        .background(Capsule().fill(Color.primary.opacity(0.07)))
                }.buttonStyle(PressableButtonStyle())
                Button { settingsTab = "翻页" } label: {
                    HStack(spacing: 2) {
                        Text("更多").font(.subheadline)
                        Image(systemName: "chevron.right").font(.caption2)
                    }
                    .padding(.horizontal, 12).frame(minHeight: 38)
                    .background(Capsule().fill(Color.primary.opacity(0.07)))
                }.buttonStyle(PressableButtonStyle())
            }
            // 自动阅读
            Button {
                autoScroll.toggle()
            } label: {
                HStack(spacing: 4) {
                    Text(autoScroll ? "关闭自动阅读" : "开启自动阅读")
                        .font(.subheadline)
                    Image(systemName: autoScroll ? "pause.fill" : "play.fill")
                        .font(.caption)
                }
                .foregroundStyle(autoScroll ? Color.accentColor : theme.foreground)
                .frame(maxWidth: .infinity, minHeight: 36)
                .contentShape(Rectangle())
            }.buttonStyle(PressableButtonStyle())
        }
        .padding(16)
        .foregroundStyle(theme.foreground)
    }

    /// 菜单条纯内容（不含容器），玻璃由 glassMenu 统一提供以便形变融合。
    private func updateTTSHighlight() {
        guard showTTSBar,
              tts.paragraphs.indices.contains(tts.currentParagraph)
        else { ttsHighlightRect = nil; return }
        let paragraph = tts.paragraphs[tts.currentParagraph]
        if pageMode == "scroll" {
            let full = scrollAttributed.string as NSString
            // 精确段落 range（顺序扫描），标题前缀差用顺序查找兜底
            var range = tts.paragraphRanges.indices.contains(tts.currentParagraph)
                ? tts.paragraphRanges[tts.currentParagraph]
                : full.range(of: paragraph)
            if range.location == NSNotFound
                || range.location + range.length > full.length
                || full.substring(with: range) != paragraph {
                let from = min(max(0, range.location), full.length)
                range = full.range(of: paragraph, options: [],
                                   range: NSRange(location: from,
                                                  length: full.length - from))
                if range.location == NSNotFound {
                    range = full.range(of: paragraph)
                }
            }
            guard range.location != NSNotFound else { return }
            ttsHighlightRect = TTSHighlight.rect(
                characterRange: range, scrollToUpperThird: true)
            return
        }
        // 翻页：找段落所在页，不在当前页先翻过去
        let order = Array(pageIndex..<pages.count) + Array(0..<pageIndex)
        if let target = order.first(where: {
            pages[$0].string.contains(paragraph)
        }), target != pageIndex {
            pageIndex = target
        }
        guard pages.indices.contains(pageIndex) else { return }
        let pageText = pages[pageIndex].string as NSString
        let range = pageText.range(of: paragraph)
        guard range.location != NSNotFound else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
            ttsHighlightRect = TTSHighlight.rect(
                characterRange: range, scrollToUpperThird: false)
        }
    }

    private var ttsBar: some View {
        HStack(spacing: 14) {
            Button { crossChapter(forward: false) } label: {
                Image(systemName: "backward.end.fill")
            }
            Button {
                tts.isPlaying ? tts.pause() : tts.resume()
            } label: {
                Image(systemName: tts.isPlaying
                      ? "pause.fill" : "play.fill")
            }
            Button { crossChapter(forward: true) } label: {
                Image(systemName: "forward.end.fill")
            }
            Menu {
                ForEach([0.3, 0.4, 0.5, 0.6, 0.7, 0.8], id: \.self) { r in
                    Button(String(format: "%.1f", r)) { tts.rate = r; tts.applyRateChange() }
                }
            } label: { Image(systemName: "gauge.with.dots.needle.33percent") }
            Menu {
                ForEach([5, 15, 30, 60], id: \.self) { m in
                    Button("\(m) 分钟") { tts.setSleepTimer(minutes: m) }
                }
                Button("关闭定时") { tts.setSleepTimer(minutes: nil) }
            } label: { Image(systemName: "moon.zzz") }
            Menu {
                ForEach(tts.voices, id: \.identifier) { voice in
                    Button("\(voice.language) · \(voice.name)") {
                        tts.voiceId = voice.identifier
                    }
                }
            } label: { Image(systemName: "person.wave.2") }
            if let deadline = tts.sleepDeadline {
                Text("已定时 \(deadline.formatted(date: .omitted, time: .shortened))"
                     + (tts.sleepRemaining.map {
                         " · \($0 / 60):\(String(format: "%02d", $0 % 60))"
                     } ?? ""))
                    .foregroundStyle(
                        (tts.sleepRemaining ?? 99) <= 10
                            ? Color.accentColor : .secondary)
                    .font(.caption2)
            }
            Button {
                tts.stop()
                showTTSBar = false
            } label: { Image(systemName: "xmark") }
        }
        .font(.system(size: 17))
        .foregroundStyle(theme.foreground)
        .padding(.horizontal, 18).padding(.vertical, 12)
        .background(.ultraThinMaterial, in: Capsule())
    }

    private func followTTSParagraph(_ index: Int) {
        // B14 与高亮统一 paragraphRanges 顺序查找，从当前页向后找
        guard tts.paragraphRanges.indices.contains(index) else { return }
        let target = tts.paragraphRanges[index].location
        guard target != NSNotFound else { return }
        var accumulated = 0
        var pageStarts: [Int] = []
        for text in pages { pageStarts.append(accumulated); accumulated += text.length }
        let order = Array(pageIndex..<pages.count) + Array(0..<pageIndex)
        for page in order {
            let start = pageStarts[page]
            if target >= start, target < start + pages[page].length {
                if page != pageIndex { pageIndex = page }
                break
            }
        }
    }

    /// v2.9 左右下角 44pt 圆形液态玻璃 chevron：左下上一章、右下下一章；
    /// 菜单开时隐藏（调用处 gate），闲置 3 秒自动隐藏。
    private var chapterNavRow: some View {
        HStack {
            chapterNavButton("上一章", icon: "chevron.left",
                             enabled: previousChapterIndex != nil) {
                crossChapter(forward: false)
            }
            Spacer()
            chapterNavButton("下一章", icon: "chevron.right",
                             enabled: nextChapterIndex != nil) {
                crossChapter(forward: true)
            }
        }
        .padding(.horizontal, 16)
        .padding(.bottom, 40)
    }

    private func chapterNavButton(_ label: String, icon: String,
                                  enabled: Bool,
                                  action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(theme.foreground)
                .frame(width: 44, height: 44)
                .contentShape(Circle())
        }
        .buttonStyle(PressableButtonStyle())
        .modifier(ChapterNavGlass())
        .opacity(enabled ? 1 : 0.35)
        .disabled(!enabled)
        .accessibilityLabel(label)
    }

    /// 唤醒章节 chevron 并重置 3 秒闲置隐藏计时。
    private func wakeChapterNav() {
        withAnimation(Motion.standard) { showChapterNav = true }
        chapterNavHideTask?.cancel()
        chapterNavHideTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(3))
            guard !Task.isCancelled else { return }
            withAnimation(Motion.standard) { showChapterNav = false }
        }
    }

    private var menuBarContent: some View {
        HStack(spacing: 2) {
            menuButton("list.bullet", label: "目录", tab: nil) { showTOC = true }
            menuButton("sun.max", label: "亮度", tab: "brightness") {
                menuTab = menuTab == "brightness" ? nil : "brightness"
            }
            menuButton("textformat.size", label: "字号", tab: "font") {
                menuTab = menuTab == "font" ? nil : "font"
            }
            menuButton("book.pages", label: "翻页", tab: "page") {
                menuTab = menuTab == "page" ? nil : "page"
            }
            menuButton("headphones", label: "听书", tab: nil) {
                closeMenu()
                showTTSBar = true
                tts.onParagraph = { index in
                    followTTSParagraph(index)
                }
                tts.onChapterFinished = {
                    pendingTTSRestart = true   // B15 正文构建完成回调重启
                    crossChapter(forward: true)
                }
                tts.start(text: processedBody, book: book.title,
                          chapter: chapterTitle)
            }
            menuButton("arrow.triangle.2.circlepath", label: "换源",
                       tab: nil) {
                closeMenu()
                showSwitchSource = true
            }
        }
    }

    private func menuButton(_ icon: String, label: String, tab: String?,
                            action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 2) {
                Image(systemName: icon)
                    .font(.system(size: 16,
                                  weight: menuTab == tab && tab != nil
                                      ? .semibold : .regular))
                    .foregroundStyle(menuTab == tab && tab != nil
                                     ? Color.primary : theme.foreground)
                Text(label)
                    .font(.system(size: 9,
                                  weight: menuTab == tab && tab != nil
                                      ? .semibold : .regular))
                    .foregroundStyle(menuTab == tab && tab != nil
                                     ? Color.primary : theme.foreground)
            }
            .frame(maxWidth: .infinity)
            .frame(height: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(PressableButtonStyle())
        .accessibilityLabel(label)
        .transition(.move(edge: .bottom).combined(with: .opacity))
        .animation(Motion.standard.delay(
            Motion.reduceMotion ? 0
                : Double(["目录","亮度","字号","翻页","听书","换源"]
                    .firstIndex(of: label) ?? 0) * 0.03), value: showMenu)
    }

    @ViewBuilder
    private func expandedPanel(_ tab: String) -> some View {
        VStack(spacing: 12) {
            switch tab {
            case "brightness":
                HStack(spacing: 12) {
                    Image(systemName: "sun.min")
                    Slider(value: brightnessBinding, in: 0.05...1)
                    Image(systemName: "sun.max.fill")
                }
            case "font":
                HStack(spacing: 12) {
                    Text("A").font(.caption)
                    Slider(value: $fontSize, in: 14...30, step: 0.5, onEditingChanged: sliderEditingChanged)
                    Text("A").font(.title3)
                    Text("\(Int(fontSize))").font(.caption).monospacedDigit()
                        .frame(width: 28)
                }
                HStack(spacing: 12) {
                    Text("行距").font(.caption)
                    Slider(value: $lineSpacing, in: 1.3...2.2, step: 0.05, onEditingChanged: sliderEditingChanged)
                    Text(String(format: "%.2f", lineSpacing))
                        .font(.caption).monospacedDigit().frame(width: 36)
                }
                HStack(spacing: 8) {
                    Text("缩进").font(.caption)
                    ForEach([("无", 0.0), ("1 字", 1.0), ("2 字", 2.0)],
                            id: \.1) { item in
                        Button(item.0) { indentChars = item.1 }
                            .font(.caption.weight(
                                indentChars == item.1 ? .semibold : .regular))
                            .foregroundStyle(indentChars == item.1
                                             ? Color.accentColor : Color.secondary)
                            .frame(maxWidth: .infinity, minHeight: 30)
                            .contentShape(Rectangle())
                            .background(
                                RoundedRectangle(cornerRadius: 8,
                                                 style: .continuous)
                                    .stroke(indentChars == item.1
                                            ? Color.accentColor
                                            : Color.primary.opacity(0.15),
                                            lineWidth: 1))
                            .buttonStyle(PressableButtonStyle())
                    }
                }
            default:
                PageModeSegmented(pageMode: $pageMode, isDark: isDark)
            }
            Button("更多设置") { showSettings = true }
                .font(.subheadline.weight(.medium))
                .frame(maxWidth: .infinity, minHeight: 44)
                .contentShape(Rectangle())
        }
        .padding(16)
    }

    // MARK: 目录（卷分组 / 搜索 / 百分比跳转）

    @State private var tocSearch = ""
    @State private var jumpPercent = 0.0

    private var tocSheet: some View {
        NavigationStack {
            VStack(spacing: 0) {
                HStack(spacing: 12) {
                    Text("跳转").font(.caption)
                    Slider(value: $jumpPercent, in: 0...1) { editing in
                        if !editing, !chapters.isEmpty {
                            let target = Int(jumpPercent * Double(chapters.count - 1))
                            chapterIndex = chapters[target].index
                            showTOC = false
                        }
                    }
                    Text("\(Int(jumpPercent * 100))%")
                        .font(.caption).monospacedDigit().frame(width: 40)
                }
                .padding(.horizontal, 16).padding(.vertical, 10)
                List {
                    ForEach(volumeGroups, id: \.volume) { group in
                        Section(group.volume.isEmpty ? "正文" : group.volume) {
                            ForEach(group.chapters) { chapter in
                                Button {
                                    chapterIndex = chapter.index
                                    showTOC = false
                                } label: {
                                    HStack {
                                        Text(applyRules(chapter.title))
                                            .foregroundStyle(
                                                chapter.index == chapterIndex
                                                    ? Color(hex: book.accentHex)
                                                    : .primary)
                                            .fontWeight(chapter.index == chapterIndex
                                                        ? .semibold : .regular)
                                        Spacer()
                                        if chapter.index == chapterIndex {
                                            Image(systemName: "book.fill")
                                                .font(.caption)
                                                .foregroundStyle(Color(hex: book.accentHex))
                                        } else if chapter.isCached {
                                            Image(systemName: "arrow.down.circle.fill")
                                                .font(.caption).foregroundStyle(.green)
                                        }
                                    }
                                }
                            }
                        }
                    }
                    if chapters.isEmpty {
                        Text("这本书还没有目录，回到详情页重新加载")
                            .foregroundStyle(.secondary)
                    }
                }
                .searchable(text: $tocSearch, prompt: "搜索章节")
            }
            .navigationTitle("目录")
            .navigationBarTitleDisplayMode(.inline)
            .onAppear {
                jumpPercent = chapters.isEmpty ? 0
                    : Double(chapterIndex) / Double(max(1, chapters.count - 1))
            }
        }
        .presentationDetents([.medium, .large])
    }

    private var volumeGroups: [(volume: String, chapters: [Chapter])] {
        let filtered = tocSearch.isEmpty ? chapters
            : chapters.filter { $0.title.localizedCaseInsensitiveContains(tocSearch) }
        var groups: [(String, [Chapter])] = []
        for chapter in filtered {
            if groups.last?.0 == chapter.volumeTitle {
                groups[groups.count - 1].1.append(chapter)
            } else {
                groups.append((chapter.volumeTitle, [chapter]))
            }
        }
        return groups.map { (volume: $0.0, chapters: $0.1) }
    }

    // MARK: 设置抽屉（排版 / 主题 / 阅读，实时生效）

    @State private var settingsTab = "排版"
    @State private var showFontImporter = false

    private var settingsSheet: some View {
        NavigationStack {
            VStack(spacing: 0) {
                // 实时预览：与正文同一份排版（缩进/对齐/段距/字体同步）
                ReaderTextView(
                    attributedText: typography.attributedText(
                        title: "",
                        body: "墨海翻波，字里行间都是江湖。The quick brown fox jumps over the lazy dog。\n第二段接着读，段距与缩进都跟着设置走。",
                        foreground: UIColor(theme.foreground)))
                    .frame(height: 104)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 8)
                    .background(theme.background)
                Picker("设置", selection: $settingsTab) {
                    Text("排版").tag("排版")
                    Text("主题").tag("主题")
                    Text("翻页").tag("翻页")
                }
                .pickerStyle(.segmented)
                .padding(.horizontal, 16).padding(.vertical, 10)
                NavigationLink {
                    ReplaceRuleListView(currentBook: book)
                } label: {
                    Label("替换规则（仅本书：\(book.title)）",
                          systemImage: "text.badge.checkmark")
                }
                .padding(.horizontal, 16).padding(.bottom, 8)
                Form {
                    Section("快捷设置") {
                        tomatoPanel
                            .listRowInsets(EdgeInsets())
                            .listRowBackground(Color.clear)
                    }
                    Section("功能") {
                        Button { showSettings = false; DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { showTOC = true } } label: {
                            Label("目录", systemImage: "list.bullet")
                        }
                        Button {
                            showSettings = false; closeMenu()
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                                showTTSBar = true
                                tts.onParagraph = { index in followTTSParagraph(index) }
                                tts.onChapterFinished = { pendingTTSRestart = true; crossChapter(forward: true) }
                                tts.start(text: processedBody, book: book.title, chapter: chapterTitle)
                            }
                        } label: { Label("听书", systemImage: "headphones") }
                        Button { showSettings = false; closeMenu(); DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { showSwitchSource = true } } label: {
                            Label("换源", systemImage: "arrow.triangle.2.circlepath")
                        }
                        Button {
                            withAnimation(Motion.standard) { themeId = theme.isDark ? "xuanzhi" : "moye" }
                        } label: {
                            Label(theme.isDark ? "日间模式" : "夜间模式",
                                  systemImage: theme.isDark ? "sun.max" : "moon")
                        }
                    }
                    switch settingsTab {
                    case "主题":
                        Section("主题") {
                            Button {
                                withAnimation(Motion.standard) {
                                    themeId = ReadingTheme.autoId
                                }
                            } label: {
                                HStack {
                                    Label("跟随系统",
                                          systemImage: "circle.lefthalf.filled")
                                    Spacer()
                                    Text("浅色·\(ReadingTheme.named(ReadingTheme.autoLightId).name) / 深色·\(ReadingTheme.named(ReadingTheme.autoDarkId).name)")
                                        .font(.caption).foregroundStyle(.secondary)
                                    if themeId == ReadingTheme.autoId {
                                        Image(systemName: "checkmark")
                                            .foregroundStyle(Color.accentColor)
                                    }
                                }
                            }
                            .buttonStyle(PressableButtonStyle())
                            if themeId == ReadingTheme.autoId {
                                Picker("日间主题", selection: Binding(
                                    get: { ReadingTheme.autoLightId },
                                    set: { UserDefaults.standard.set($0, forKey: "autoLightThemeId") })) {
                                    ForEach(ReadingTheme.all.filter { !$0.isDark }) {
                                        Text($0.name).tag($0.id)
                                    }
                                }
                                Picker("夜间主题", selection: Binding(
                                    get: { ReadingTheme.autoDarkId },
                                    set: { UserDefaults.standard.set($0, forKey: "autoDarkThemeId") })) {
                                    ForEach(ReadingTheme.all.filter { $0.isDark }) {
                                        Text($0.name).tag($0.id)
                                    }
                                }
                            }
                            LazyVGrid(columns: [GridItem(.adaptive(minimum: 84), spacing: 12)],
                                      spacing: 12) {
                                ForEach(ReadingTheme.all) { item in
                                    Button {
                                        withAnimation(Motion.standard) { themeId = item.id }
                                    } label: {
                                        VStack(spacing: 6) {
                                            RoundedRectangle(cornerRadius: 12)
                                                .fill(item.background)
                                                .frame(height: 52)
                                                .overlay {
                                                    Text("墨")
                                                        .font(.system(size: 22, design: .serif))
                                                        .foregroundStyle(item.foreground)
                                                }
                                                .overlay(
                                                    RoundedRectangle(cornerRadius: 12)
                                                        .strokeBorder(
                                                            themeId == item.id
                                                                ? Color.accentColor
                                                                : .secondary.opacity(0.3),
                                                            lineWidth: themeId == item.id ? 2 : 1))
                                            Text(item.name).font(.caption)
                                                .foregroundStyle(.primary)
                                        }
                                    }
                                    .buttonStyle(PressableButtonStyle())
                                }
                            }
                            .padding(.vertical, 4)
                        }
                        Section("亮度") {
                            Slider(value: brightnessBinding, in: 0.05...1)
                        }
                    case "翻页":
                        Section("阅读方式") {
                            Picker("阅读方式", selection: $pageMode) {
                                Label("仿真翻页", systemImage: "book.pages").tag("curl")
                                Label("覆盖翻页", systemImage: "rectangle.on.rectangle").tag("cover")
                                Label("平移翻页", systemImage: "arrow.left.and.right").tag("slide")
                                Label("淡入翻页", systemImage: "circle.lefthalf.filled").tag("fade")
                                Label("上下滚动", systemImage: "arrow.up.and.down").tag("scroll")
                            }
                            .pickerStyle(.inline)
                            .labelsHidden()
                            Toggle("音量键翻页/滚动", isOn: $volumeKeyPaging)
                            Toggle("自动翻页/滚动", isOn: $autoScroll)
                        }
                    default:
                        Section("状态条位置") {
                            Toggle("阅读状态栏（章节 / 页码 / 时间 / 电量）",
                                   isOn: $showReaderHUD)
                                                        Toggle("暖光护眼（暖色滤镜）", isOn: $warmLight)
                            HStack {
                                Text("顶部")
                                Slider(value: $hudTopOffset,
                                       in: -10...60, step: 1)
                                    .disabled(!showReaderHUD)
                                Text("\(Int(hudTopOffset))")
                                    .monospacedDigit().frame(width: 36)
                            }
                            HStack {
                                Text("底部")
                                Slider(value: $hudBottomOffset,
                                       in: 0...80, step: 1)
                                    .disabled(!showReaderHUD)
                                Text("\(Int(hudBottomOffset))")
                                    .monospacedDigit().frame(width: 36)
                            }
                            HUDPlacementPreview(top: hudTopOffset,
                                                bottom: hudBottomOffset)
                            Text("顶部数值越大，章节行越靠下；底部数值越大，时间电量越靠上。")
                                .font(.caption).foregroundStyle(.secondary)
                            Button("恢复默认位置") {
                                hudTopOffset = 6
                                hudBottomOffset = 0
                            }
                            .disabled(!showReaderHUD)
                        }
                        Section("字号与行距") {
                            HStack {
                                Text("字号")
                                Slider(value: $fontSize, in: 14...30, step: 0.5, onEditingChanged: sliderEditingChanged)
                                Text("\(Int(fontSize))").monospacedDigit().frame(width: 30)
                            }
                            HStack {
                                Text("行距")
                                Slider(value: $lineSpacing, in: 1.3...2.2, step: 0.05, onEditingChanged: sliderEditingChanged)
                                Text(String(format: "%.2f", lineSpacing))
                                    .monospacedDigit().frame(width: 40)
                            }
                            HStack {
                                Text("段间距")
                                Slider(value: $paragraphSpacing, in: 0...16, step: 1, onEditingChanged: sliderEditingChanged)
                                Text("\(Int(paragraphSpacing))").monospacedDigit().frame(width: 30)
                            }
                            HStack {
                                Text("字重")
                                Slider(value: $fontWeight, in: 0...1, step: 0.05, onEditingChanged: sliderEditingChanged)
                            }
                        }
                        Section("段首与对齐") {
                            HStack(spacing: 8) {
                                Text("段首缩进")
                                ForEach([("无", 0.0), ("1 字", 1.0),
                                         ("2 字", 2.0)], id: \.1) { item in
                                    Button(item.0) { indentChars = item.1 }
                                        .font(.caption.weight(
                                            indentChars == item.1
                                                ? .semibold : .regular))
                                        .foregroundStyle(indentChars == item.1
                                                         ? Color.accentColor
                                                         : Color.secondary)
                                        .frame(maxWidth: .infinity,
                                               minHeight: 30)
                                        .contentShape(Rectangle())
                                        .background(
                                            RoundedRectangle(cornerRadius: 8,
                                                             style: .continuous)
                                                .stroke(indentChars == item.1
                                                        ? Color.accentColor
                                                        : Color.primary
                                                            .opacity(0.15),
                                                        lineWidth: 1))
                                        .buttonStyle(PressableButtonStyle())
                                }
                            }
                            Picker("对齐", selection: $textAlignment) {
                                Text("两端对齐").tag("justify")
                                Text("左对齐").tag("left")
                            }
                            .pickerStyle(.segmented)
                        }
                        Section("字体") {
                            Picker("字体", selection: $customFontName) {
                                Text("系统黑体").tag("")
                                if UIFont(name: "SongtiSC-Regular", size: 17) != nil {
                                    Text("宋体")
                                        .font(.custom("SongtiSC-Regular", size: 17))
                                        .tag("SongtiSC-Regular")
                                }
                                if UIFont(name: "KaitiSC-Regular", size: 17) != nil {
                                    Text("楷体")
                                        .font(.custom("KaitiSC-Regular", size: 17))
                                        .tag("KaitiSC-Regular")
                                }
                                if UIFont(name: "LXGWWenKai-Regular", size: 17) != nil {
                                    Text("霞鹜文楷")
                                        .font(.custom("LXGWWenKai-Regular", size: 17))
                                        .tag("LXGWWenKai-Regular")
                                }
                                ForEach(importedFontNames, id: \.self) { name in
                                    Text(name)
                                        .font(.custom(name, size: 17))
                                        .tag(name)
                                }
                            }
                            Button("导入字体") { showFontImporter = true }
                            Text("选项按本机实际可用字体列出，名字即用该字体渲染；标题跟随正文字体。")
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                        Section {
                            Button("恢复默认排版") {
                                fontSize = 19
                                lineSpacing = 1.65
                                paragraphSpacing = 4
                                indentChars = 2
                                fontWeight = 0.3
                                customFontName = ""
                                textAlignment = "justify"
                            }
                        }
                        Section("繁简转换") {
                            Picker("繁简转换", selection: $chineseMode) {
                                Text("不转换").tag("off")
                                Text("转简体").tag("simplified")
                                Text("转繁体").tag("traditional")
                            }
                            .pickerStyle(.segmented)
                        }
                    }
                }
            }
            .navigationTitle("阅读设置")
            .navigationBarTitleDisplayMode(.inline)
            .fileImporter(isPresented: $showFontImporter,
                          allowedContentTypes: [.font]) { result in
                if case .success(let url) = result { importFont(url) }
            }
        }
        .presentationDetents([.height(360), .medium, .large])
        .presentationDragIndicator(.visible)
    }

    /// 已导入字体的 PostScript 名（Documents/Fonts 里收集）。
    /// 必须取 PostScript 名而不是家族名：UIFont(name:) 只认前者，
    /// 旧版取 kCTFontNameAttribute（家族名）导致导入后必然回退系统字体。
    private var importedFontNames: [String] {
        let directory = FileManager.default.urls(
            for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Fonts", isDirectory: true)
        let files = (try? FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: nil)) ?? []
        var names: [String] = []
        for file in files {
            guard let descriptors = CTFontManagerCreateFontDescriptorsFromURL(
                file as CFURL) as? [CTFontDescriptor] else { continue }
            for descriptor in descriptors {
                let ctFont = CTFontCreateWithFontDescriptor(descriptor, 17, nil)
                guard let name = CTFontCopyPostScriptName(ctFont) as String?,
                      UIFont(name: name, size: 17) != nil,
                      !names.contains(name) else { continue }
                names.append(name)
            }
        }
        return names
    }

    /// 启动时重新注册已导入字体（注册是进程级的，重启后要再注册）。
    nonisolated static func registerImportedFonts() {
        let directory = FileManager.default.urls(
            for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Fonts", isDirectory: true)
        let files = (try? FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: nil)) ?? []
        for file in files {
            var error: Unmanaged<CFError>?
            CTFontManagerRegisterFontsForURL(file as CFURL, .process, &error)
        }
    }

    /// 导入自定义字体：复制到 Documents/Fonts 并注册，记 PostScript 名。
    private func importFont(_ url: URL) {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let directory = FileManager.default.urls(
            for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Fonts", isDirectory: true)
        try? FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true)
        let destination = directory.appendingPathComponent(url.lastPathComponent)
        try? FileManager.default.removeItem(at: destination)
        guard (try? FileManager.default.copyItem(at: url, to: destination)) != nil else {
            showToast("字体导入失败")
            return
        }
        var error: Unmanaged<CFError>?
        CTFontManagerRegisterFontsForURL(destination as CFURL, .process, &error)
        if let descriptors = CTFontManagerCreateFontDescriptorsFromURL(destination as CFURL)
            as? [UIFontDescriptor],
           let name = descriptors.first?.postscriptName,
           UIFont(name: name, size: 17) != nil {
            // 中文字形检查：没有汉字的字体照样能选，但必须明说
            let ctFont = CTFontCreateWithName(name as CFString, 17, nil)
            var chars: [UniChar] = Array("墨海阅读".utf16)
            var glyphs = [CGGlyph](repeating: 0, count: chars.count)
            let hasCJK = CTFontGetGlyphsForCharacters(ctFont, &chars, &glyphs, chars.count)
            customFontName = name
            showToast(hasCJK ? "已启用字体 \(name)"
                             : "已启用 \(name)，但它不含中文字形，正文可能显示为方框")
        } else {
            showToast("这个文件不是可用字体（支持 ttf / otf）")
        }
    }
}


struct PageModeSegmented: View {
    @Binding var pageMode: String
    var isDark: Bool
    @State private var dragCenterX: CGFloat?
    @State private var isDragging = false

    private let items = [("仿真", "curl"), ("覆盖", "cover"), ("平移", "slide"), ("淡入", "fade"), ("上下", "scroll")]
    private var selectedIndex: Int {
        items.firstIndex { $0.1 == pageMode } ?? 0
    }

    var body: some View {
        GeometryReader { geo in
            let trackW = geo.size.width
            let segW = (trackW - 6) / CGFloat(items.count)
            let centerX = dragCenterX
                ?? (3 + segW * (CGFloat(selectedIndex) + 0.5))
            ZStack(alignment: .topLeading) {
                Capsule(style: .continuous)
                    .fill(Color.black.opacity(isDark ? 0.22 : 0.055))
                    .frame(width: trackW, height: 36)
                // v2.6 胶囊在文字下层：清玻璃通透，文字压在上面清晰可见
                pill(width: segW)
                    .scaleEffect(x: isDragging ? 1.12 : 1,
                                 y: isDragging ? 1.18 : 1, anchor: .center)
                    .offset(x: centerX - segW / 2, y: 3)
                HStack(spacing: 0) {
                    ForEach(items, id: \.1) { item in
                        Text(item.0)
                            .font(.system(size: 12, weight:
                                pageMode == item.1 ? .semibold : .regular))
                            .foregroundStyle(pageMode == item.1
                                             ? Color.primary : Color.secondary)
                            .frame(width: segW, height: 36)
                    }
                }
                .padding(.horizontal, 3)
                .allowsHitTesting(false)
            }
            .contentShape(Capsule(style: .continuous))
            .gesture(DragGesture(minimumDistance: 0)
                .onChanged { value in
                    if !isDragging {
                        withAnimation(.spring(response: 0.32,
                                              dampingFraction: 0.75)) {
                            isDragging = true
                        }
                    }
                    let x = min(max(value.location.x, 3 + segW / 2),
                                trackW - 3 - segW / 2)
                    withAnimation(.interactiveSpring(
                        response: 0.18, dampingFraction: 0.88)) {
                        dragCenterX = x
                    }
                    let index = min(items.count - 1, max(0, Int((x - 3) / segW)))
                    if pageMode != items[index].1 {
                        pageMode = items[index].1
                    }
                }
                .onEnded { _ in
                    withAnimation(.spring(response: 0.36,
                                          dampingFraction: 0.7)) {
                        dragCenterX = nil
                        isDragging = false
                    }
                })
        }
        .frame(height: 36)
    }
    /// 平时白胶囊，拖动时放大变液态玻璃（同系统标签栏）。
    @ViewBuilder
    private func pill(width: CGFloat) -> some View {
        if isDragging, #available(iOS 26.0, *) {
            GlassEffectContainer(spacing: 0) {
                Color.clear
                    .frame(width: width, height: 28)
                    .glassEffect(.clear.interactive(),
                                 in: Capsule(style: .continuous))
                    .overlay(Capsule(style: .continuous)
                        .strokeBorder(Color.white.opacity(isDark ? 0.35 : 0.8),
                                      lineWidth: 0.75))
            }
        } else {
            Capsule(style: .continuous)
                .fill(Color.white.opacity(isDark ? 0.14 : 0.38))
                .overlay(Capsule(style: .continuous)
                    .strokeBorder(Color.white.opacity(isDark ? 0.28 : 0.65),
                                  lineWidth: 0.5))
                .shadow(color: .black.opacity(0.10), radius: 3, y: 1)
                .frame(width: width, height: 28)
        }
    }
}

/// 唯一退出手势：左边缘 24pt 内起手右滑退出，其余穿透给翻页。
struct HUDPlacementPreview: View {
    let top: Double
    let bottom: Double
    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 10)
                .stroke(.secondary.opacity(0.4), lineWidth: 1)
            VStack {
                Capsule().fill(.secondary.opacity(0.5))
                    .frame(height: 5).padding(.horizontal, 24)
                    .offset(y: 8 + top * 0.5)
                Spacer()
                Capsule().fill(.secondary.opacity(0.5))
                    .frame(height: 5).padding(.horizontal, 24)
                    .offset(y: -8 - bottom * 0.5)
            }
        }
        .frame(height: 90)
    }
}

struct ReaderNavGestureLayer: UIViewRepresentable {
    func makeUIView(context: Context) -> UIView {
        let v = UIView(); v.backgroundColor = .clear
        let pan = UIPanGestureRecognizer(target: context.coordinator,
                                         action: #selector(Coordinator.absorb(_:)))
        pan.cancelsTouchesInView = false
        pan.delegate = context.coordinator
        v.addGestureRecognizer(pan); return v
    }
    func updateUIView(_ v: UIView, context: Context) {}
    func makeCoordinator() -> Coordinator { Coordinator() }
    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        @objc func absorb(_ g: UIGestureRecognizer) {}
        func gestureRecognizer(_ g: UIGestureRecognizer,
                               shouldReceive touch: UITouch) -> Bool {
            guard let v = g.view else { return true }
            return touch.location(in: v).x >= 24
        }
        func gestureRecognizer(_ g: UIGestureRecognizer,
                               shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
            guard let gv = g.view, let ov = other.view else { return true }
            if gv === ov { return true }
            if gv.isDescendant(of: ov) { return false }
            return true
        }
    }
}

/// B18 隐藏 MPVolumeView 压制系统音量 HUD（音量键翻页时）。
struct HiddenVolumeView: UIViewRepresentable {
    func makeUIView(context: Context) -> MPVolumeView {
        let view = MPVolumeView(frame: .zero)
        view.showsRouteButton = false
        view.alpha = 0.01
        return view
    }
    func updateUIView(_ view: MPVolumeView, context: Context) {}
}


/// v2.9 上一章/下一章圆形玻璃：iOS 26 真液态玻璃，低版本毛玻璃。
private struct ChapterNavGlass: ViewModifier {
    func body(content: Content) -> some View {
        if #available(iOS 26.0, *) {
            content.glassEffect(.clear.interactive(), in: Circle())
        } else {
            content.glassSurface(cornerRadius: 22)
        }
    }
}
