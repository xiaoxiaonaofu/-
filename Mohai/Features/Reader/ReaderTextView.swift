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
