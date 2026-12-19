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
struct ReaderTextView: UIViewRepresentable {
    let attributedText: NSAttributedString
    var scrollable: Bool = false
    var onSelection: ((ReaderSelectionAction, String) -> Void)? = nil
    var onScrollProgress: ((Double) -> Void)? = nil
    var onScrollMetrics: ((ReaderScrollMetrics) -> Void)? = nil
    var onEdgeTap: ((Int) -> Void)? = nil   // -1 左 / 0 中 / 1 右，不拦截长按选中
    var initialScrollProgress: Double = 0

    func makeUIView(context: Context) -> UITextView {
        let view = UITextView()
        _ = view.layoutManager   // 强制 TextKit 1，与分页器 NSLayoutManager 一致
        view.isScrollEnabled = scrollable   // makeUIView 里就要设，不能只在 updateUIView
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
        context.coordinator.onSelection = onSelection
        context.coordinator.onScrollProgress = onScrollProgress
        context.coordinator.onScrollMetrics = onScrollMetrics
        context.coordinator.onEdgeTap = onEdgeTap
        let tap = UITapGestureRecognizer(
            target: context.coordinator,
            action: #selector(Coordinator.handleTap(_:)))
        tap.cancelsTouchesInView = false
        tap.delegate = context.coordinator
        view.addGestureRecognizer(tap)
        if scrollable, initialScrollProgress > 0 {
            DispatchQueue.main.async {
                let maxOffset = max(0, view.contentSize.height - view.bounds.height)
                view.contentOffset.y = maxOffset * initialScrollProgress
            }
        }
        return view
    }

    func updateUIView(_ view: UITextView, context: Context) {
        view.isScrollEnabled = scrollable
        if !scrollable {
            view.textContainer.size = CGSize(
                width: view.bounds.width, height: .greatestFiniteMagnitude)
            view.contentOffset = .zero
        }
        if view.attributedText != attributedText {
            let offset = view.contentOffset
            view.attributedText = attributedText
            if scrollable { view.contentOffset = offset }
        }
        context.coordinator.onSelection = onSelection
        context.coordinator.onScrollProgress = onScrollProgress
        context.coordinator.onScrollMetrics = onScrollMetrics
        context.coordinator.onEdgeTap = onEdgeTap
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    final class Coordinator: NSObject, UITextViewDelegate,
                             UIGestureRecognizerDelegate {
        var onSelection: ((ReaderSelectionAction, String) -> Void)?
        var onScrollProgress: ((Double) -> Void)?
        var onScrollMetrics: ((ReaderScrollMetrics) -> Void)?
        var onEdgeTap: ((Int) -> Void)?

        @objc func handleTap(_ gesture: UITapGestureRecognizer) {
            guard let view = gesture.view else { return }
            let x = gesture.location(in: view).x
            let third = view.bounds.width / 3
            onEdgeTap?(x < third ? -1 : (x > third * 2 ? 1 : 0))
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                               shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer)
            -> Bool { true }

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

    func makeUIViewController(context: Context) -> UIPageViewController {
        let controller = UIPageViewController(
            transitionStyle: .pageCurl,
            navigationOrientation: .horizontal,
            options: [.spineLocation: UIPageViewController.SpineLocation.min.rawValue])
        controller.view.backgroundColor = .clear
        controller.dataSource = context.coordinator
        controller.delegate = context.coordinator
        context.coordinator.parent = self
        // 记录翻页手势位移：边界处没有下一页，didFinishAnimating 的
        // completed 恒为 false，只能用位移区分「轻拖回弹」和「真翻过」。
        let pan = UIPanGestureRecognizer(
            target: context.coordinator,
            action: #selector(Coordinator.handlePan(_:)))
        pan.cancelsTouchesInView = false
        pan.delegate = context.coordinator
        controller.view.addGestureRecognizer(pan)
        if let first = context.coordinator.pageController(at: pageIndex) {
            controller.setViewControllers([first], direction: .forward, animated: false)
        }
        return controller
    }

    func updateUIViewController(_ controller: UIPageViewController, context: Context) {
        context.coordinator.parent = self
        // 外部跳页（目录/百分比）时同步到当前页
        if let current = controller.viewControllers?.first as? ReaderPageHostingController,
           current.pageIndex != pageIndex,
           let target = context.coordinator.pageController(at: pageIndex) {
            let direction: UIPageViewController.NavigationDirection =
                pageIndex > current.pageIndex ? .forward : .reverse
            controller.setViewControllers([target], direction: direction, animated: true)
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    final class Coordinator: NSObject, UIPageViewControllerDataSource,
                             UIPageViewControllerDelegate,
                             UIGestureRecognizerDelegate {
        var parent: CurlPageView?
        private var pendingReachEnd = false
        private var pendingReachStart = false
        private var panTranslationX: CGFloat = 0

        @objc func handlePan(_ gesture: UIPanGestureRecognizer) {
            switch gesture.state {
            case .began:
                panTranslationX = 0
            case .changed, .ended:
                panTranslationX = gesture.translation(in: gesture.view).x
            default:
                break
            }
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                               shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer)
            -> Bool { true }

        func pageController(at index: Int) -> ReaderPageHostingController? {
            guard let parent, parent.pages.indices.contains(index) else { return nil }
            let view = ReaderPageView(
                attributedText: parent.pages[index],
                background: parent.background,
                onSelection: parent.onSelection,
                onEdgeTap: parent.onEdgeTap,
                onMeasure: parent.onMeasure)
            let host = ReaderPageHostingController(rootView: view)
            host.pageIndex = index
            host.view.backgroundColor = .clear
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
            guard let host, let parent else { return }
            if reachEnd, host.pageIndex == parent.pages.count - 1,
               panTranslationX < -80 {
                parent.onReachEnd?()
            } else if reachStart, host.pageIndex == 0,
                      panTranslationX > 80 {
                parent.onReachStart?()
            }
            panTranslationX = 0
        }
    }
}

final class ReaderPageHostingController: UIHostingController<ReaderPageView> {
    var pageIndex = 0
}

/// 单页视图：三种翻页模式共用。
/// 必须用 GeometryReader 给出确定尺寸再 frame 锁死：UITextView 在
/// UIHostingController 里测量时拿到不受限宽度，会按自然宽度撑开被裁。
struct ReaderPageView: View {
    let attributedText: NSAttributedString
    var background: Color
    var onSelection: ((ReaderSelectionAction, String) -> Void)? = nil
    var onEdgeTap: ((Int) -> Void)? = nil
    /// 实测文字框尺寸（已扣 padding），供分页器对齐真实渲染框。
    var onMeasure: ((CGSize) -> Void)? = nil

    var body: some View {
        GeometryReader { geo in
            let w = max(80, geo.size.width - 44)
            let h = max(80, geo.size.height - 56)
            ZStack(alignment: .topLeading) {
                background.ignoresSafeArea()
                ReaderTextView(attributedText: attributedText,
                               onSelection: onSelection,
                               onEdgeTap: onEdgeTap)
                    .frame(width: w, height: h, alignment: .topLeading)
                    .clipped()
                    .padding(.horizontal, 22)
                    .padding(.vertical, 28)
                    .frame(maxWidth: .infinity, maxHeight: .infinity,
                           alignment: .topLeading)
                    .onAppear { onMeasure?(CGSize(width: w, height: h)) }
                    .onChange(of: w) { _, _ in
                        onMeasure?(CGSize(width: w, height: h))
                    }
                    .onChange(of: h) { _, _ in
                        onMeasure?(CGSize(width: w, height: h))
                    }
            }
        }
    }
}
