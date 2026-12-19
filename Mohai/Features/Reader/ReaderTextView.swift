import SwiftUI
import UIKit

/// 选中文本后的动作。
enum ReaderSelectionAction {
    case highlight
    case annotate
    case purify
}

/// 正文视图：UITextView 承载（真选中、两端对齐、首行缩进）。
/// scrollable=true 为上下滚动模式；false 为分页模式的单页。
struct ReaderTextView: UIViewRepresentable {
    let attributedText: NSAttributedString
    var scrollable: Bool = false
    var onSelection: ((ReaderSelectionAction, String) -> Void)? = nil
    var onScrollProgress: ((Double) -> Void)? = nil
    var onEdgeTap: ((Int) -> Void)? = nil   // -1 左 / 0 中 / 1 右，不拦截长按选中
    var initialScrollProgress: Double = 0

    func makeUIView(context: Context) -> UITextView {
        let view = UITextView()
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
        if view.attributedText != attributedText {
            let offset = view.contentOffset
            view.attributedText = attributedText
            if scrollable { view.contentOffset = offset }
        }
        context.coordinator.onSelection = onSelection
        context.coordinator.onScrollProgress = onScrollProgress
        context.coordinator.onEdgeTap = onEdgeTap
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    final class Coordinator: NSObject, UITextViewDelegate,
                             UIGestureRecognizerDelegate {
        var onSelection: ((ReaderSelectionAction, String) -> Void)?
        var onScrollProgress: ((Double) -> Void)?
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

    func makeUIViewController(context: Context) -> UIPageViewController {
        let controller = UIPageViewController(
            transitionStyle: .pageCurl,
            navigationOrientation: .horizontal,
            options: [.spineLocation: UIPageViewController.SpineLocation.min.rawValue])
        controller.dataSource = context.coordinator
        controller.delegate = context.coordinator
        context.coordinator.parent = self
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
                             UIPageViewControllerDelegate {
        var parent: CurlPageView?

        func pageController(at index: Int) -> ReaderPageHostingController? {
            guard let parent, parent.pages.indices.contains(index) else { return nil }
            let view = ReaderPageView(
                attributedText: parent.pages[index],
                background: parent.background,
                onSelection: parent.onSelection,
                onEdgeTap: parent.onEdgeTap)
            let host = ReaderPageHostingController(rootView: view)
            host.pageIndex = index
            host.view.backgroundColor = .clear
            return host
        }

        func pageViewController(_ pageViewController: UIPageViewController,
                                viewControllerBefore viewController: UIViewController)
            -> UIViewController? {
            guard let host = viewController as? ReaderPageHostingController else { return nil }
            if let previous = pageController(at: host.pageIndex - 1) {
                return previous
            }
            DispatchQueue.main.async { [weak self] in
                self?.parent?.onReachStart?()
            }
            return nil
        }

        func pageViewController(_ pageViewController: UIPageViewController,
                                viewControllerAfter viewController: UIViewController)
            -> UIViewController? {
            guard let host = viewController as? ReaderPageHostingController else { return nil }
            if let next = pageController(at: host.pageIndex + 1) {
                return next
            }
            DispatchQueue.main.async { [weak self] in
                self?.parent?.onReachEnd?()
            }
            return nil
        }

        func pageViewController(_ pageViewController: UIPageViewController,
                                didFinishAnimating finished: Bool,
                                previousViewControllers: [UIViewController],
                                transitionCompleted completed: Bool) {
            guard completed,
                  let host = pageViewController.viewControllers?.first
                    as? ReaderPageHostingController else { return }
            parent?.pageIndex = host.pageIndex
        }
    }
}

final class ReaderPageHostingController: UIHostingController<ReaderPageView> {
    var pageIndex = 0
}

/// 单页视图：三种翻页模式共用。
struct ReaderPageView: View {
    let attributedText: NSAttributedString
    var background: Color
    var onSelection: ((ReaderSelectionAction, String) -> Void)? = nil
    var onEdgeTap: ((Int) -> Void)? = nil

    var body: some View {
        ZStack {
            background.ignoresSafeArea()
            ReaderTextView(attributedText: attributedText,
                           onSelection: onSelection, onEdgeTap: onEdgeTap)
                .padding(.horizontal, 22)
                .padding(.vertical, 28)
        }
    }
}
