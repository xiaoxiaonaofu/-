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
    // v3.1 切滚动继承位置：初始偏移等真正布局后（bounds/contentSize
    // 就绪）再落位。旧版 makeUIView 里 async 设偏移时 bounds 可能为 0，
    // maxOffset=0 把 y 钳回 0 → 跳章首/第一章开头。
    var pendingCharOffset: Int?
    var pendingProgress: Double = 0
    override func layoutSubviews() {
        super.layoutSubviews()
        guard pendingCharOffset != nil || pendingProgress > 0,
              bounds.height > 0, bounds.width > 0,
              attributedText.length > 0 else { return }
        layoutManager.ensureLayout(for: textContainer)
        let maxOffset = max(0, contentSize.height - bounds.height)
        guard maxOffset > 0 else { return }
        var y = maxOffset * pendingProgress
        if let charOffset = pendingCharOffset, charOffset > 0,
           charOffset < attributedText.length {
            let glyph = layoutManager.glyphIndexForCharacter(at: charOffset)
            y = layoutManager.lineFragmentRect(
                forGlyphAt: glyph, effectiveRange: nil).minY
        }
        // 半行微调整行：落到所在行行首
        let glyphs = NSRange(location: 0, length: layoutManager.numberOfGlyphs)
        layoutManager.enumerateLineFragments(
            forGlyphRange: glyphs) { rect, _, _, _, stop in
            if rect.minY <= y, y < rect.maxY {
                y = rect.minY; stop.pointee = true
            } else if rect.minY > y { stop.pointee = true }
        }
        pendingCharOffset = nil; pendingProgress = 0
        contentOffset.y = min(maxOffset, max(0, y))
    }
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
    var gesturesEnabled: Bool = true   // v2.6 菜单开时禁滚动+三区 tap
    var initialScrollProgress: Double = 0
    var initialCharOffset: Int? = nil   // v2.6 字符偏移精确定位（优先）
    var revision: Int = 0
    var isPrimary: Bool = true   // B22 仅当前页/滚动正文注册 TTS 高亮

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
        // v2.0 单效果：分页单页不可滚动（isScrollEnabled=false），
        // 跟手只归 PVC pan；只有上下滚动模式才可滚动。
        view.showsHorizontalScrollIndicator = false
        view.showsVerticalScrollIndicator = false
        view.isScrollEnabled = scrollable
        view.bounces = scrollable
        if !scrollable { view.panGestureRecognizer.isEnabled = false }
        view.textContainer.widthTracksTextView = true
        view.textContainer.heightTracksTextView = false
        view.textContainer.lineBreakMode = .byWordWrapping
        view.setContentHuggingPriority(.defaultLow, for: .horizontal)
        view.setContentHuggingPriority(.defaultLow, for: .vertical)
        view.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        view.setContentCompressionResistancePriority(.defaultLow, for: .vertical)
        view.alpha = 1
        view.tintAdjustmentMode = .normal
        view.isEditable = false
        view.isSelectable = true
        view.backgroundColor = .clear
        view.textContainerInset = .zero
        view.textContainer.lineFragmentPadding = 0
        view.showsVerticalScrollIndicator = false
        view.showsHorizontalScrollIndicator = false  // v2.4 底部多余横条=横向滚动指示器
        view.delegate = context.coordinator
        view.attributedText = Self.opaqueText(attributedText)
        if isPrimary { TTSHighlight.textView = view }
        context.coordinator.onSelection = onSelection
        context.coordinator.onScrollProgress = onScrollProgress
        context.coordinator.onScrollMetrics = onScrollMetrics
        context.coordinator.onEdgeTap = onEdgeTap
        if scrollable {
        let tap = UITapGestureRecognizer(
            target: context.coordinator,
            action: #selector(Coordinator.handleTap(_:)))
        tap.cancelsTouchesInView = false
        tap.delegate = context.coordinator
        tap.isEnabled = gesturesEnabled
        context.coordinator.tapRecognizer = tap
        view.addGestureRecognizer(tap)
        }
        if scrollable, initialScrollProgress > 0 || (initialCharOffset ?? 0) > 0 {
            (view as? ReaderUITextView)?.pendingCharOffset = initialCharOffset
            (view as? ReaderUITextView)?.pendingProgress = initialScrollProgress
        }
        return view
    }

    /// v3.1 灰白字根治：前景色 alpha<1 一律拉满不透明（保留色相），
    /// 缺前景色的段补系统 label 色。旧版只查首字是否缺色，
    /// 半透明灰字漏网。
    static func opaqueText(_ text: NSAttributedString) -> NSAttributedString {
        guard text.length > 0 else { return text }
        var needsFix = false
        text.enumerateAttribute(.foregroundColor,
                                in: NSRange(location: 0, length: text.length)) { v, _, stop in
            if let c = v as? UIColor {
                var a: CGFloat = 1
                c.getRed(nil, green: nil, blue: nil, alpha: &a)
                if a < 0.999 { needsFix = true; stop.pointee = true }
            } else { needsFix = true; stop.pointee = true }
        }
        guard needsFix else { return text }
        let m = NSMutableAttributedString(attributedString: text)
        m.enumerateAttribute(.foregroundColor,
                             in: NSRange(location: 0, length: m.length)) { v, r, _ in
            if let c = v as? UIColor {
                m.addAttribute(.foregroundColor,
                               value: c.withAlphaComponent(1), range: r)
            } else {
                m.addAttribute(.foregroundColor,
                               value: UIColor.label, range: r)
            }
        }
        return m
    }

    func updateUIView(_ view: UITextView, context: Context) {
        // v2.3 整页灰字防线：alpha/tint 任何残留都强制恢复
        if view.alpha != 1 { view.alpha = 1 }
        if view.tintAdjustmentMode != .normal { view.tintAdjustmentMode = .normal }
        // v3.1 祖先层 alpha 残留（卷页/转场中断留半透明）同样拉满；
        // 正在动画的层不动，不打断翻页效果。
        var ancestor = view.superview
        while let a = ancestor {
            if a.alpha < 1, a.layer.animationKeys()?.isEmpty ?? true {
                a.alpha = 1
            }
            if a.layer.opacity < 1, a.layer.animationKeys()?.isEmpty ?? true {
                a.layer.opacity = 1
            }
            ancestor = a.superview
        }
        view.showsHorizontalScrollIndicator = false
        view.showsVerticalScrollIndicator = false
        view.isScrollEnabled = scrollable && gesturesEnabled
        view.bounces = scrollable && gesturesEnabled
        context.coordinator.tapRecognizer?.isEnabled = gesturesEnabled
        if scrollable {
            view.panGestureRecognizer.isEnabled = gesturesEnabled
        }
        if !scrollable {
            view.panGestureRecognizer.isEnabled = false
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
        // v3.1 revision 闸门漏更新也是灰字来源：长度对不上强制刷新
        if context.coordinator.lastRevision != revision
            || (view.attributedText?.length ?? -1) != attributedText.length {
            context.coordinator.lastRevision = revision
            let offset = view.contentOffset
            view.attributedText = Self.opaqueText(attributedText)
            if scrollable { view.contentOffset = offset }
        }
        context.coordinator.onSelection = onSelection
        context.coordinator.onScrollProgress = onScrollProgress
        context.coordinator.onScrollMetrics = onScrollMetrics
        context.coordinator.onEdgeTap = onEdgeTap
        // v3.3 模式互切：initial在make后才变（onChange晚于重建），
        // update里补应用charAnchor，否则滚动跳章首。
        if scrollable, let tv = view as? ReaderUITextView,
           context.coordinator.lastAppliedCharOffset != initialCharOffset {
            context.coordinator.lastAppliedCharOffset = initialCharOffset
            tv.pendingCharOffset = initialCharOffset
            tv.pendingProgress = initialScrollProgress
            tv.setNeedsLayout()
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    final class Coordinator: NSObject, UITextViewDelegate,
                             UIGestureRecognizerDelegate {
        var onSelection: ((ReaderSelectionAction, String) -> Void)?
        var onScrollProgress: ((Double) -> Void)?
        var onScrollMetrics: ((ReaderScrollMetrics) -> Void)?
        var onEdgeTap: ((Int) -> Void)?
        var lastRevision: Int = Int.min
        var tapRecognizer: UITapGestureRecognizer?
        var lastAppliedCharOffset: Int? = nil

        @objc func handleTap(_ gesture: UITapGestureRecognizer) {
            guard let view = gesture.view else { return }
            let location = gesture.location(in: view)
            if location.x < 24 { return }
            let x = location.x, w = view.bounds.width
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
/// 全屏铺满（含灵动岛区域）让仿真卷角覆盖整屏，文字按 contentInsets
/// 回到安全区内。
struct ReaderPageView: View {
    let attributedText: NSAttributedString
    var background: Color
    var onSelection: ((ReaderSelectionAction, String) -> Void)? = nil
    var onEdgeTap: ((Int) -> Void)? = nil
    /// 实测文字框尺寸（已扣 padding 与安全区），供分页器对齐真实渲染框。
    var onMeasure: ((CGSize) -> Void)? = nil
    var contentInsets: EdgeInsets = EdgeInsets()
    var revision: Int = 0
    var isPrimary: Bool = true

    private var hardwareTopInset: CGFloat {
        (UIApplication.shared.connectedScenes.first as? UIWindowScene)?
            .keyWindow?.safeAreaInsets.top ?? 0
    }

    var body: some View {
        GeometryReader { geo in
            // v2.3 与滚动模式同布局最大化：滚动为 top+20/bottom+16/横22，
            // 旧仿真 top+54 起排、顶部少约一行。contentInsets 为原始安全区。
            let topInset = max(contentInsets.top, hardwareTopInset)
            let w = max(80, geo.size.width - contentInsets.leading
                        - contentInsets.trailing - 44)
            let h = max(80, geo.size.height - topInset - 20
                        - contentInsets.bottom - 16)
            ZStack(alignment: .topLeading) {
                background.ignoresSafeArea()
                ReaderTextView(attributedText: attributedText,
                               onSelection: onSelection,
                               onEdgeTap: onEdgeTap,
                               revision: revision, isPrimary: isPrimary)
                    .frame(width: w, height: h,
                           alignment: .topLeading)
                    .clipped()
                    .offset(x: contentInsets.leading + 22,
                            y: topInset + 20)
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
