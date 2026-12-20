import SwiftUI
import UIKit

/// 选中文本后的动作。
enum ReaderSelectionAction {
    case highlight
    case annotate
    case purify
}

/// 滚动指标：用越界量（pt）判断跨章，不用比例阈值。
struct ReaderScrollMetrics {
    let contentOffsetY: CGFloat
    let contentSizeH: CGFloat
    let boundsH: CGFloat
}

/// 正文视图：UITextView 承载（真选中、两端对齐、首行缩进）。
/// scrollable=true 为上下滚动模式；false 为分页模式的单页。
/// TTS 高亮精确几何：用当前正文 UITextView 的 layoutManager 取段落 rect。
enum TTSHighlight {
    nonisolated(unsafe) static weak var textView: UITextView?
    static func rect(characterRange: NSRange,
                     scrollToUpperThird: Bool) -> CGRect? {
        guard let view = textView else { return nil }
        let layout = view.layoutManager
        let glyphRange = layout.glyphRange(
            forCharacterRange: characterRange, actualCharacterRange: nil)
        var rect = layout.boundingRect(
            forGlyphRange: glyphRange, in: view.textContainer)
        rect.origin.x += view.textContainerInset.left
            + view.textContainer.lineFragmentPadding
        rect.origin.y += view.textContainerInset.top
        if scrollToUpperThird, view.isScrollEnabled {
            let targetY = max(0, rect.minY - view.bounds.height / 3)
            view.setContentOffset(
                CGPoint(x: 0, y: targetY), animated: true)
            rect.origin.y -= targetY
        } else if view.isScrollEnabled {
            rect.origin.y -= view.contentOffset.y
        }
        // 换算到 window 坐标供覆盖层定位
        let inWindow = view.convert(rect, to: nil)
        return inWindow
    }
}

/// B3 去双击选词：双击 tap 不开始，长按选中菜单保留。
final class ReaderUITextView: UITextView {
    override func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        if let tap = gestureRecognizer as? UITapGestureRecognizer,
           tap.numberOfTapsRequired == 2 { return false }
        return super.gestureRecognizerShouldBegin(gestureRecognizer)
    }
}

struct ReaderTextView: UIViewRepresentable {
    let attributedText: NSAttributedString
    var scrollable: Bool = false
    var onSelection: ((ReaderSelectionAction, String) -> Void)? = nil
    var onScrollProgress: ((Double) -> Void)? = nil
    var onScrollMetrics: ((ReaderScrollMetrics) -> Void)? = nil
    var onEdgeTap: ((Int) -> Void)? = nil   // -1 左 / 0 中 / 1 右，不拦截长按选中
    var tapMode: String = "zones"           // zones 三区 / full 全屏下一页
    var initialScrollProgress: Double = 0
    /// 分页模式横拖（位移，是否结束）：UITextView 会吞 SwiftUI 手势，
    /// 必须用 UIKit pan 才能跟手。
    var onPageDrag: ((CGFloat, CGFloat, Bool) -> Void)? = nil
    var revision: Int = 0
    var isPrimary: Bool = true   // B22 仅当前页/滚动正文注册 TTS 高亮
    /// v1.3 淡入：pan 让位长按选词 + minimumDistance  emulation，防选词误翻。
    var deferPanToSelection: Bool = false
    /// v1.4 偏移渲染：整章单一排版 + contentOffset 定位 + 按内容高裁剪。
    var offsetPaging: Bool = false
    var pageStartY: CGFloat = 0
    var pageAvailableHeight: CGFloat = 0
    var onSlices: (([ReaderPaginator.PageSlice]) -> Void)? = nil

    /// v1.6 主线程「与渲染同配置」的测量 UITextView 切页：
    /// 独立 NSLayoutManager 与 UITextView 排版不同源（实测每页差一行），
    /// 改用同类同配置的 UITextView 测量，首帧即与渲染同源，不再靠 liveSlices 纠偏。
    @MainActor private static var measureView: UITextView?
    @MainActor static func measureSlices(full: NSAttributedString,
                                         size: CGSize) -> [ReaderPaginator.PageSlice] {
        guard size.width > 40, size.height > 40, full.length > 0 else { return [] }
        let view: UITextView
        if let v = measureView { view = v } else {
            let v = UITextView(frame: CGRect(origin: .zero, size: size))
            v.textContainerInset = .zero
            v.textContainer.lineFragmentPadding = 0
            v.isScrollEnabled = true
            v.panGestureRecognizer.isEnabled = false
            v.showsVerticalScrollIndicator = false
            v.bounces = false
            v.backgroundColor = .clear
            measureView = v
            view = v
        }
        view.frame = CGRect(origin: .zero, size: size)
        view.textContainer.size = CGSize(width: size.width,
                                         height: .greatestFiniteMagnitude)
        view.attributedText = full
        return liveSlices(view: view, h: size.height)
    }

    /// v1.4 从渲染 UITextView 自身 layoutManager 切页（测量==渲染同源）。
    static func liveSlices(view: UITextView, h: CGFloat) -> [ReaderPaginator.PageSlice] {
        let layout = view.layoutManager
        let container = view.textContainer
        layout.ensureLayout(for: container)
        let all = NSRange(location: 0, length: layout.numberOfGlyphs)
        var slices: [ReaderPaginator.PageSlice] = []
        var pageStartY: CGFloat = 0
        var pageStartGlyph = 0
        var lastMaxY: CGFloat = 0
        var lastEndGlyph = 0
        layout.enumerateLineFragments(forGlyphRange: all) { _, used, _, glyphRange, _ in
            if used.maxY - pageStartY > h, lastEndGlyph > pageStartGlyph {
                let cr = layout.characterRange(
                    forGlyphRange: NSRange(location: pageStartGlyph,
                                           length: lastEndGlyph - pageStartGlyph),
                    actualGlyphRange: nil)
                slices.append(.init(startY: pageStartY, height: lastMaxY - pageStartY,
                                    charRange: cr))
                pageStartY = used.minY
                pageStartGlyph = glyphRange.location
            }
            lastMaxY = used.maxY
            lastEndGlyph = glyphRange.location + glyphRange.length
        }
        let cr = layout.characterRange(
            forGlyphRange: NSRange(location: pageStartGlyph,
                                   length: lastEndGlyph - pageStartGlyph),
            actualGlyphRange: nil)
        slices.append(.init(startY: pageStartY, height: max(lastMaxY - pageStartY, 1),
                            charRange: cr))
        return slices
    }

    func makeUIView(context: Context) -> UITextView {
        let view = ReaderUITextView()
        _ = view.layoutManager   // 强制 TextKit 1，与分页器 NSLayoutManager 一致
        view.isScrollEnabled = scrollable   // makeUIView 里就要设，不能只在 updateUIView
        if offsetPaging {
            view.isScrollEnabled = true
            view.panGestureRecognizer.isEnabled = false   // 禁用户滚动，仅程序定位
            view.showsVerticalScrollIndicator = false
            view.bounces = false
        }
        view.textContainer.widthTracksTextView = true
        view.textContainer.heightTracksTextView = false
        view.textContainer.lineBreakMode = .byWordWrapping
        view.setContentHuggingPriority(.defaultLow, for: .horizontal)
        view.setContentHuggingPriority(.defaultLow, for: .vertical)
        view.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        view.setContentCompressionResistancePriority(.defaultLow, for: .vertical)
        view.isEditable = false
        view.isSelectable = true
        view.backgroundColor = .clear
        view.textContainerInset = .zero
        view.textContainer.lineFragmentPadding = 0
        view.showsVerticalScrollIndicator = false
        view.delegate = context.coordinator
        view.attributedText = attributedText
        if isPrimary { TTSHighlight.textView = view }
        context.coordinator.onSelection = onSelection
        context.coordinator.onScrollProgress = onScrollProgress
        context.coordinator.onScrollMetrics = onScrollMetrics
        context.coordinator.onEdgeTap = onEdgeTap
        context.coordinator.tapMode = tapMode
        let tap = UITapGestureRecognizer(
            target: context.coordinator,
            action: #selector(Coordinator.handleTap(_:)))
        tap.cancelsTouchesInView = false
        tap.delegate = context.coordinator
        view.addGestureRecognizer(tap)
        if !scrollable {
            let pan = UIPanGestureRecognizer(
                target: context.coordinator,
                action: #selector(Coordinator.handlePagePan(_:)))
            pan.delegate = context.coordinator
            pan.cancelsTouchesInView = false
            context.coordinator.deferPan = deferPanToSelection
            if deferPanToSelection,
               let lp = view.gestureRecognizers?.first(where: { $0 is UILongPressGestureRecognizer }) {
                pan.require(toFail: lp)   // v1.3 淡入：选词优先
            }
            view.addGestureRecognizer(pan)
        }
        context.coordinator.onPageDrag = onPageDrag
        if scrollable, initialScrollProgress > 0 {
            DispatchQueue.main.async {
                let maxOffset = max(0, view.contentSize.height - view.bounds.height)
                view.contentOffset.y = maxOffset * initialScrollProgress
            }
        }
        return view
    }

    func updateUIView(_ view: UITextView, context: Context) {
        view.isScrollEnabled = scrollable || offsetPaging
        if offsetPaging {
            view.panGestureRecognizer.isEnabled = false
            view.showsVerticalScrollIndicator = false
            view.bounces = false
            let target = CGSize(width: view.bounds.width,
                                height: .greatestFiniteMagnitude)
            if view.textContainer.size != target { view.textContainer.size = target }
        } else if !scrollable {
            let target = CGSize(width: view.bounds.width,
                                height: .greatestFiniteMagnitude)
            if view.textContainer.size != target {
                view.textContainer.size = target
            }
            if view.contentOffset != .zero { view.contentOffset = .zero }
        }
        if isPrimary, TTSHighlight.textView !== view {
            TTSHighlight.textView = view
        }
        context.coordinator.deferPan = deferPanToSelection
        if !scrollable {
            // v1.3 灰字取证：闸门是否漏更新 / 文本色 / 内容长度是否对齐
            let oldRev: Int = context.coordinator.lastRevision
            let skipped: Bool = (oldRev == revision)
            let colorDesc: String = String(describing: view.textColor)
            let attrLen: Int = view.attributedText?.length ?? -1
            let expectLen: Int = attributedText.length
            let probe: String = "gray-probe rev=\(revision) oldRev=\(oldRev) gateSkipped=\(skipped) textColor=\(colorDesc) attrLen=\(attrLen) expectLen=\(expectLen) isPrimary=\(isPrimary)"
            readerLog(probe)
        }
        if context.coordinator.lastRevision != revision {
            context.coordinator.lastRevision = revision
            let offset = view.contentOffset
            view.attributedText = attributedText
            if scrollable { view.contentOffset = offset }
        }
        // v1.4 偏移渲染：同源切片复核 + contentOffset 定位（测量==渲染）。
        // v1.5 每帧闸门：拖拽只改 transform，不重排/不复核/不重定位。
        if offsetPaging {
            let c = context.coordinator
            let changed = c.lastOffRevision != revision
                || abs(c.lastStartY - pageStartY) > 0.5
                || abs(c.lastH - pageAvailableHeight) > 0.5
            if changed {
                c.lastOffRevision = revision
                c.lastStartY = pageStartY
                c.lastH = pageAvailableHeight
                view.layoutManager.ensureLayout(for: view.textContainer)
                if isPrimary, let onSlices, pageAvailableHeight > 40 {
                    onSlices(Self.liveSlices(view: view, h: pageAvailableHeight))
                }
                let y = pageStartY
                DispatchQueue.main.async {
                    if abs(view.contentOffset.y - y) > 0.5 {
                        view.contentOffset = CGPoint(x: 0, y: y)
                    }
                }
            }
        }
        context.coordinator.onSelection = onSelection
        context.coordinator.onScrollProgress = onScrollProgress
        context.coordinator.onScrollMetrics = onScrollMetrics
        context.coordinator.onEdgeTap = onEdgeTap
        context.coordinator.tapMode = tapMode
        context.coordinator.onPageDrag = onPageDrag
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    final class Coordinator: NSObject, UITextViewDelegate,
                             UIGestureRecognizerDelegate {
        var onSelection: ((ReaderSelectionAction, String) -> Void)?
        var onScrollProgress: ((Double) -> Void)?
        var onScrollMetrics: ((ReaderScrollMetrics) -> Void)?
        var onEdgeTap: ((Int) -> Void)?
        var tapMode: String = "zones"
        var onPageDrag: ((CGFloat, CGFloat, Bool) -> Void)?
        var lastRevision: Int = Int.min
        /// v1.5 偏移渲染每帧闸门：仅 revision/startY/可用高变化才重排/复核/定位，
        /// 跟手拖拽每帧不再 ensureLayout+enumerate（满帧根因之一）。
        var lastOffRevision: Int = Int.min
        var lastStartY: CGFloat = -1
        var lastH: CGFloat = -1
        var deferPan = false   // v1.3 淡入 minimumDistance emulation
        var lastPanEndAt = Date.distantPast
        var lastPanX: CGFloat = 0

        @objc func handlePagePan(_ gesture: UIPanGestureRecognizer) {
            guard let view = gesture.view else { return }
            let x = gesture.translation(in: view).x
            // v1.3 淡入：位移<12 不跟手（minimumDistance emulation），防选词误触
            if deferPan, abs(x) < 12, gesture.state != .ended { return }
            switch gesture.state {
            case .began, .changed: onPageDrag?(x, gesture.velocity(in: view).x, false)
            case .ended:
                lastPanEndAt = .now; lastPanX = x
                onPageDrag?(x, gesture.velocity(in: view).x, true)
            case .cancelled, .failed:
                // B2 来电/控制中心打断：只弹回不判翻页
                lastPanEndAt = .now; lastPanX = 0
                onPageDrag?(0, 0, true)
            default: break
            }
        }

        @objc func handleTap(_ gesture: UITapGestureRecognizer) {
            // 滑动结束紧接着的 tap 回调丢弃，防一次手势翻两页
            if Date.now.timeIntervalSince(lastPanEndAt) < 0.35,
               abs(lastPanX) > 10 { return }
            guard let view = gesture.view else { return }
            let location = gesture.location(in: view)
            if location.x < 24 { return }
            let x = location.x, w = view.bounds.width
            if tapMode == "full" {
                if x < w * 0.10 { onEdgeTap?(-1); return }
                if x > w * 0.35 && x < w * 0.65 { onEdgeTap?(0); return }
                onEdgeTap?(1); return
            }
            let third = w / 3
            onEdgeTap?(x < third ? -1 : (x > third * 2 ? 1 : 0))
        }

        func gestureRecognizer(_ g: UIGestureRecognizer,
                               shouldReceive touch: UITouch) -> Bool {
            guard let view = g.view else { return false }
            return touch.location(in: view).x >= 24
        }

        func gestureRecognizer(_ g: UIGestureRecognizer,
                               shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
            guard let gv = g.view, let ov = other.view else { return true }
            if gv === ov { return true }
            if gv.isDescendant(of: ov) { return false }
            return true
        }

        func scrollViewDidScroll(_ scrollView: UIScrollView) {
            onScrollMetrics?(ReaderScrollMetrics(
                contentOffsetY: scrollView.contentOffset.y,
                contentSizeH: scrollView.contentSize.height,
                boundsH: scrollView.bounds.height))
            let maxOffset = scrollView.contentSize.height - scrollView.bounds.height
            guard maxOffset > 0 else { return }
            onScrollProgress?(min(1, max(0, scrollView.contentOffset.y / maxOffset)))
        }

        /// 长按选中菜单：高亮划线 / 写批注 / 生成净化规则 + 系统复制。
        func textView(_ textView: UITextView,
                      editMenuForTextIn range: NSRange,
                      suggestedActions: [UIMenuElement]) -> UIMenu? {
            let selected = (textView.text as NSString).substring(with: range)
            guard !selected.isEmpty else { return UIMenu(children: suggestedActions) }
            let actions: [UIMenuElement] = [
                UIAction(title: "高亮划线", image: UIImage(systemName: "highlighter")) { [weak self] _ in
                    self?.onSelection?(.highlight, selected)
                },
                UIAction(title: "写批注", image: UIImage(systemName: "note.text")) { [weak self] _ in
                    self?.onSelection?(.annotate, selected)
                },
                UIAction(title: "生成净化规则", image: UIImage(systemName: "wand.and.stars")) { [weak self] _ in
                    self?.onSelection?(.purify, selected)
                },
            ]
            return UIMenu(children: actions + suggestedActions)
        }
    }
}

/// 仿真翻页：UIPageViewController pageCurl 包装。
struct CurlPageView: UIViewControllerRepresentable {
    let pages: [NSAttributedString]
    @Binding var pageIndex: Int
    var background: Color
    var onSelection: ((ReaderSelectionAction, String) -> Void)? = nil
    var onEdgeTap: ((Int) -> Void)? = nil   // -1 左 / 0 中 / 1 右
    var onReachEnd: (() -> Void)? = nil     // 末页再往后翻
    var onReachStart: (() -> Void)? = nil   // 首页再往前翻
    var onMeasure: ((CGSize) -> Void)? = nil
    var contentInsets: EdgeInsets = EdgeInsets()
    var tapMode: String = "zones"
    var onPageDrag: ((CGFloat, CGFloat, Bool) -> Void)? = nil
    // v1.2 手滑松手触发与单击同一条卷角动画；转场开始/结束供外部锁 tap。
    var onSwipeTurn: ((Int) -> Void)? = nil
    var onTransitionBegin: (() -> Void)? = nil
    var onTransitionEnd: (() -> Void)? = nil
    /// v1.4 偏移渲染透传。
    var offsetPaging: Bool = false
    var fullAttributed = NSAttributedString()
    var pageSlices: [ReaderPaginator.PageSlice] = []
    var onSlices: (([ReaderPaginator.PageSlice]) -> Void)? = nil

    func makeUIViewController(context: Context) -> UIPageViewController {
        let controller = UIPageViewController(
            transitionStyle: .pageCurl,
            navigationOrientation: .horizontal,
            options: [.spineLocation: UIPageViewController.SpineLocation.min.rawValue])
        controller.view.backgroundColor = .clear
        controller.view.clipsToBounds = true
        controller.dataSource = context.coordinator
        controller.delegate = context.coordinator
        // B1 禁用 PVC 内置全页 tap，三区全走 handleEdgeTap。
        // v1.4 保留 PVC 原生 interactive pan：真跟手卷角、UIKit 满帧；
        // 自录 pan 仅作 simultaneous 观察者记录位移供边界判定，不抢手势。
        for gesture in controller.view.gestureRecognizers ?? []
        where gesture is UITapGestureRecognizer {
            gesture.isEnabled = false
        }
        context.coordinator.parent = self
        // 记录翻页手势位移：边界处没有下一页，didFinishAnimating 的
        // completed 恒为 false，只能用位移区分「轻拖回弹」和「真翻过」。
        let pan = UIPanGestureRecognizer(
            target: context.coordinator,
            action: #selector(Coordinator.handlePan(_:)))
        pan.cancelsTouchesInView = false
        pan.delegate = context.coordinator
        controller.view.addGestureRecognizer(pan)
        // 必须始终有子控制器：pages 为空时给占位页，否则 UIKit 抛
        // "No view controllers" 崩溃。
        let first = context.coordinator.pageController(at: pageIndex)
            ?? context.coordinator.placeholderController()
        controller.setViewControllers([first], direction: .forward, animated: false)
        context.coordinator.lastPages = pages
        context.coordinator.controller = controller
        return controller
    }

    func updateUIViewController(_ controller: UIPageViewController, context: Context) {
        context.coordinator.parent = self
        let coordinator = context.coordinator
        coordinator.controller = controller
        // v1.5 转场进行中不同步页（防 UIKit transition-in-progress 崩溃），积压到 didFinish 补。
        if coordinator.isAnimating {
            coordinator.pendingJump = pageIndex
            return
        }
        let current = controller.viewControllers?.first
            as? ReaderPageHostingController
        if pages != coordinator.lastPages {
            // pages 变了但 pageIndex 没变：无动画刷新当前页，避免旧页残留
            coordinator.lastPages = pages
            if current?.pageIndex == pageIndex,
               let target = coordinator.pageController(at: pageIndex) {
                controller.setViewControllers([target], direction: .forward,
                                              animated: false)
                return
            }
        }
        // 外部跳页（目录/百分比）时同步到当前页
        if let current, current.pageIndex != pageIndex,
           let target = coordinator.pageController(at: pageIndex) {
            let direction: UIPageViewController.NavigationDirection =
                pageIndex > current.pageIndex ? .forward : .reverse
            controller.setViewControllers([target], direction: direction, animated: abs(pageIndex - current.pageIndex) == 1 && !coordinator.justLoaded) // v1.2 首载不动画
        } else if current == nil,
                  let target = coordinator.pageController(at: pageIndex) {
            controller.setViewControllers([target], direction: .forward,
                                          animated: false)
        }
        coordinator.justLoaded = false   // v1.2 首次同步完成后才允许卷角动画
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    final class Coordinator: NSObject, UIPageViewControllerDataSource,
                             UIPageViewControllerDelegate,
                             UIGestureRecognizerDelegate {
        var parent: CurlPageView?
        var lastPages: [NSAttributedString] = []
        var justLoaded = true   // v1.2 首载/恢复进度不走卷角动画，防进书自动翻
        /// v1.5 转场进行中禁止再 setViewControllers（UIKit transition-in-progress 崩溃根因）。
        var isAnimating = false
        var pendingJump: Int? = nil
        weak var controller: UIPageViewController?
        private var pendingReachEnd = false
        private var pendingReachStart = false
        private var panTranslationX: CGFloat = 0

        @objc func handlePan(_ gesture: UIPanGestureRecognizer) {
            switch gesture.state {
            case .began:
                panTranslationX = 0
                parent?.onTransitionBegin?()
            case .changed:
                panTranslationX = gesture.translation(in: gesture.view).x
            case .ended:
                let x = gesture.translation(in: gesture.view).x
                panTranslationX = x
                let v = gesture.velocity(in: gesture.view).x
                // v1.4 原生 interactive 负责卷角跟手与翻页；观察者只判边界跨章
                // 与轻拖回弹解锁，不再自触发动画（避免双翻）。
                if x < -70 || (x < -20 && v < -500) {
                    if parent?.pageIndex == (parent?.pages.count ?? 0) - 1 {
                        parent?.onReachEnd?()
                    }
                } else if x > 70 || (x > 20 && v > 500) {
                    if parent?.pageIndex == 0 { parent?.onReachStart?() }
                } else {
                    parent?.onTransitionEnd?()   // 轻拖回弹，解锁
                }
            case .cancelled, .failed:
                // v1.5 手势被取消也要解锁，防 isTurning 永锁卡死。
                parent?.onTransitionEnd?()
            default:
                break
            }
        }

        func gestureRecognizer(_ g: UIGestureRecognizer,
                               shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
            guard let gv = g.view, let ov = other.view else { return true }
            if gv === ov { return true }
            if gv.isDescendant(of: ov) { return false }
            return true
        }

        func pageController(at index: Int) -> ReaderPageHostingController? {
            guard let parent, parent.pages.indices.contains(index) else { return nil }
            let view = ReaderPageView(
                attributedText: parent.offsetPaging ? parent.fullAttributed : parent.pages[index],
                background: parent.background,
                onSelection: parent.onSelection,
                onEdgeTap: parent.onEdgeTap,
                onMeasure: parent.onMeasure,
                contentInsets: parent.contentInsets,
                tapMode: parent.tapMode,
                revision: index, isPrimary: index == parent.pageIndex,
                offsetPaging: parent.offsetPaging,
                pageStartY: parent.pageSlices.indices.contains(index)
                    ? parent.pageSlices[index].startY : 0,
                pageHeight: parent.pageSlices.indices.contains(index)
                    ? parent.pageSlices[index].height : nil,
                onSlices: index == parent.pageIndex ? parent.onSlices : nil)
            let host = ReaderPageHostingController(rootView: view)
            host.pageIndex = index
            host.view.backgroundColor = .clear
            host.view.insetsLayoutMarginsFromSafeArea = false
            host.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            return host
        }

        /// pages 为空时的占位页，保证 UIPageViewController 始终有子控制器。
        func placeholderController() -> ReaderPageHostingController {
            let view = ReaderPageView(
                attributedText: NSAttributedString(string: ""),
                background: parent?.background ?? .clear,
                contentInsets: parent?.contentInsets ?? EdgeInsets(),
                tapMode: parent?.tapMode ?? "zones")
            let host = ReaderPageHostingController(rootView: view)
            host.pageIndex = 0
            host.view.backgroundColor = .clear
            host.view.insetsLayoutMarginsFromSafeArea = false
            host.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            return host
        }

        func pageViewController(_ pageViewController: UIPageViewController,
                                viewControllerBefore viewController: UIViewController)
            -> UIViewController? {
            guard let host = viewController as? ReaderPageHostingController else { return nil }
            if let previous = pageController(at: host.pageIndex - 1) {
                return previous
            }
            // 只置 flag，不立刻回调：dataSource 会被预取误触发
            if host.pageIndex == 0 { pendingReachStart = true }
            return nil
        }

        func pageViewController(_ pageViewController: UIPageViewController,
                                viewControllerAfter viewController: UIViewController)
            -> UIViewController? {
            guard let host = viewController as? ReaderPageHostingController else { return nil }
            if let next = pageController(at: host.pageIndex + 1) {
                return next
            }
            if let parent, host.pageIndex == parent.pages.count - 1 {
                pendingReachEnd = true
            }
            return nil
        }

        func pageViewController(_ pageViewController: UIPageViewController,
                                willBeginAnimating animated: Bool) {
            isAnimating = true
            parent?.onTransitionBegin?()
        }

        func pageViewController(_ pageViewController: UIPageViewController,
                                didFinishAnimating finished: Bool,
                                previousViewControllers: [UIViewController],
                                transitionCompleted completed: Bool) {
            let host = pageViewController.viewControllers?.first
                as? ReaderPageHostingController
            if completed, let host {
                parent?.pageIndex = host.pageIndex
            }
            // 边界跨章：确实在首/末页且手势位移足够（真翻过，非轻拖回弹）
            let reachEnd = pendingReachEnd
            let reachStart = pendingReachStart
            pendingReachEnd = false
            pendingReachStart = false
            // v1.5 转场结束解锁；积压的外部跳页在此补应用（转场中禁止 setViewControllers）。
            isAnimating = false
            if let j = pendingJump {
                pendingJump = nil
                if let c = controller,
                   let target = pageController(at: j),
                   (c.viewControllers?.first as? ReaderPageHostingController)?.pageIndex != j {
                    c.setViewControllers([target],
                                         direction: j > (parent?.pageIndex ?? 0) ? .forward : .reverse,
                                         animated: false)
                }
            }
            guard let host, let parent else { return }
            if reachEnd, host.pageIndex == parent.pages.count - 1,
               panTranslationX < -80 {
                parent.onReachEnd?()
            } else if reachStart, host.pageIndex == 0,
                      panTranslationX > 80 {
                parent.onReachStart?()
            }
            panTranslationX = 0
            parent.onTransitionEnd?()
        }
    }
}

final class ReaderPageHostingController: UIHostingController<ReaderPageView> {
    var pageIndex = 0
}

/// 单页视图：三种翻页模式共用。
/// 必须用 GeometryReader 给出确定尺寸再 frame 锁死：UITextView 在
/// UIHostingController 里测量时拿到不受限宽度，会按自然宽度撑开被裁。
/// 全屏铺满（含灵动岛区域）让翻页特效覆盖整屏，文字按 contentInsets
/// 回到安全区内。
struct ReaderPageView: View {
    let attributedText: NSAttributedString
    var background: Color
    var onSelection: ((ReaderSelectionAction, String) -> Void)? = nil
    var onEdgeTap: ((Int) -> Void)? = nil
    /// 实测文字框尺寸（已扣 padding 与安全区），供分页器对齐真实渲染框。
    var onMeasure: ((CGSize) -> Void)? = nil
    var contentInsets: EdgeInsets = EdgeInsets()
    var tapMode: String = "zones"
    var onPageDrag: ((CGFloat, CGFloat, Bool) -> Void)? = nil
    var revision: Int = 0
    var isPrimary: Bool = true
    var deferPanToSelection: Bool = false
    /// v1.4 偏移渲染参数。
    var offsetPaging: Bool = false
    var pageStartY: CGFloat = 0
    var pageHeight: CGFloat? = nil
    var onSlices: (([ReaderPaginator.PageSlice]) -> Void)? = nil

    private var hardwareTopInset: CGFloat {
        (UIApplication.shared.connectedScenes.first as? UIWindowScene)?
            .keyWindow?.safeAreaInsets.top ?? 0
    }

    var body: some View {
        GeometryReader { geo in
            let topInset = max(contentInsets.top, hardwareTopInset)
            let w = max(80, geo.size.width - contentInsets.leading
                        - contentInsets.trailing - 44)
            let h = max(80, geo.size.height - topInset
                        - contentInsets.bottom - 56)
            ZStack(alignment: .topLeading) {
                background.ignoresSafeArea()
                ReaderTextView(attributedText: attributedText,
                               onSelection: onSelection,
                               onEdgeTap: onEdgeTap, tapMode: tapMode,
                               onPageDrag: onPageDrag,
                               revision: revision, isPrimary: isPrimary,
                               deferPanToSelection: deferPanToSelection,
                               offsetPaging: offsetPaging,
                               pageStartY: pageStartY,
                               pageAvailableHeight: h,
                               onSlices: onSlices)
                    .frame(width: w, height: offsetPaging ? (pageHeight ?? h) : h,
                           alignment: .topLeading)
                    .clipped()
                    .offset(x: contentInsets.leading + 22,
                            y: topInset + 28)
                    .onAppear { onMeasure?(CGSize(width: w, height: h)) }
                    .onChange(of: w) { _, _ in
                        onMeasure?(CGSize(width: w, height: h))
                    }
                    .onChange(of: h) { _, _ in
                        onMeasure?(CGSize(width: w, height: h))
                    }
            }
        }
        .ignoresSafeArea()
    }
}
