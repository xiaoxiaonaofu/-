import SwiftUI
import UIKit

/// v1.9 全新仿真翻页：UIPageViewController 原生 pageCurl。
/// 只做仿真一种特效；手滑跟手卷角，单击左右区由 PVC 动画翻页，
/// 中间区呼菜单。覆盖/平移/淡入已从源码与功能上彻底删除。
struct CurlPageView: UIViewControllerRepresentable {
    let pages: [NSAttributedString]
    @Binding var pageIndex: Int
    let chapterIndex: Int
    let contentRevision: Int
    let background: Color
    let insets: EdgeInsets
    let fullAttributed: NSAttributedString
    let pageSlices: [ReaderPaginator.PageSlice]
    var onEdgeTap: ((Int) -> Void)?
    var onSelection: ((ReaderSelectionAction, String) -> Void)?
    var onMeasure: ((CGSize) -> Void)?
    var onSlices: (([ReaderPaginator.PageSlice]) -> Void)?

    func makeCoordinator() -> Coordinator { Coordinator(owner: self) }

    func makeUIViewController(context: Context) -> UIPageViewController {
        let pvc = UIPageViewController(
            transitionStyle: .pageCurl,
            navigationOrientation: .horizontal,
            options: [.spineLocation: UIPageViewController.SpineLocation.min.rawValue])
        pvc.isDoubleSided = false
        pvc.dataSource = context.coordinator
        pvc.delegate = context.coordinator
        pvc.view.backgroundColor = UIColor(background)
        // 单击走正文三区手势，禁用 PVC 自带 tap 防双翻；pan 保留跟手卷角。
        for g in pvc.gestureRecognizers where g is UITapGestureRecognizer {
            g.isEnabled = false
        }
        context.coordinator.pvc = pvc
        context.coordinator.reset(to: pageIndex)
        return pvc
    }

    func updateUIViewController(_ pvc: UIPageViewController, context: Context) {
        let c = context.coordinator
        c.owner = self
        pvc.view.backgroundColor = UIColor(background)
        c.sync()
    }

    final class PageHost: UIHostingController<ReaderPageView> {
        var index: Int = 0
    }

    final class Coordinator: NSObject, UIPageViewControllerDataSource,
                             UIPageViewControllerDelegate {
        var owner: CurlPageView
        weak var pvc: UIPageViewController?
        private var currentIndex: Int = 0
        private var signature: String = ""
        private var animating = false
        private var pendingTarget: Int?
        private var watchdog: Task<Void, Never>?

        init(owner: CurlPageView) { self.owner = owner }

        private func makeSignature() -> String {
            "\(owner.chapterIndex)|\(owner.contentRevision)|\(owner.pages.count)|\(owner.fullAttributed.length)"
        }

        private func host(_ index: Int) -> PageHost? {
            guard owner.pages.indices.contains(index) else { return nil }
            let slice = owner.pageSlices.indices.contains(index)
                ? owner.pageSlices[index] : nil
            let useOffset = slice != nil && owner.fullAttributed.length > 0
            let view = ReaderPageView(
                attributedText: useOffset ? owner.fullAttributed : owner.pages[index],
                background: owner.background,
                onSelection: owner.onSelection,
                onEdgeTap: owner.onEdgeTap,
                onMeasure: owner.onMeasure,
                contentInsets: owner.insets,
                revision: owner.contentRevision ^ index,
                isPrimary: index == owner.pageIndex,
                offsetPaging: useOffset,
                pageStartY: slice?.startY ?? 0,
                pageHeight: slice?.height,
                onSlices: owner.onSlices)
            let h = PageHost(rootView: view)
            h.index = index
            h.view.backgroundColor = UIColor(owner.background)
            return h
        }

        func reset(to index: Int) {
            guard let pvc, let h = host(index) else { return }
            currentIndex = index
            signature = makeSignature()
            animating = false
            pendingTarget = nil
            pvc.setViewControllers([h], direction: .forward, animated: false)
        }

        /// SwiftUI 侧 pageIndex 变化（单击/音量键/自动翻页）→ PVC 卷角动画；
        /// 章节/内容变化 → 无动画重置。手滑时 PVC 已落页，两边一致不动作。
        func sync() {
            guard let pvc, !owner.pages.isEmpty else { return }
            let target = min(max(0, owner.pageIndex), owner.pages.count - 1)
            if makeSignature() != signature {
                if !animating { reset(to: target) }
                return
            }
            guard target != currentIndex else { return }
            if animating {
                pendingTarget = target
                return
            }
            guard let h = host(target) else { return }
            animating = true
            armWatchdog()
            let direction: UIPageViewController.NavigationDirection =
                target > currentIndex ? .forward : .reverse
            pvc.setViewControllers([h], direction: direction, animated: true) { [weak self] _ in
                Task { @MainActor in
                    guard let self else { return }
                    self.animating = false
                    self.currentIndex = target
                    if let pending = self.pendingTarget, pending != target {
                        self.pendingTarget = nil
                        self.sync()
                    } else {
                        self.pendingTarget = nil
                    }
                }
            }
        }

        /// 锁必须带超时：动画 completion 丢失时强制解锁，不卡死。
        private func armWatchdog() {
            watchdog?.cancel()
            watchdog = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(1.2))
                guard let self, !Task.isCancelled, self.animating else { return }
                self.animating = false
                self.currentIndex = self.owner.pageIndex
                self.pendingTarget = nil
            }
        }

        // MARK: DataSource（手滑跟手卷角；边界返回 nil，跨章走单击/音量键）
        func pageViewController(
            _ pvc: UIPageViewController,
            viewControllerBefore vc: UIViewController) -> UIViewController? {
            guard let h = vc as? PageHost, h.index > 0 else { return nil }
            return host(h.index - 1)
        }

        func pageViewController(
            _ pvc: UIPageViewController,
            viewControllerAfter vc: UIViewController) -> UIViewController? {
            guard let h = vc as? PageHost,
                  h.index + 1 < owner.pages.count else { return nil }
            return host(h.index + 1)
        }

        // MARK: Delegate
        func pageViewController(
            _ pvc: UIPageViewController, willTransitionTo pending: [UIViewController]) {
            animating = true
            armWatchdog()
        }

        func pageViewController(
            _ pvc: UIPageViewController, didFinishAnimating finished: Bool,
            previousViewControllers: [UIViewController], transitionCompleted completed: Bool) {
            animating = false
            watchdog?.cancel()
            if completed,
               let h = pvc.viewControllers?.first as? PageHost {
                currentIndex = h.index
                if owner.pageIndex != h.index {
                    owner.pageIndex = h.index
                }
            }
            if let pending = pendingTarget {
                pendingTarget = nil
                if pending != currentIndex { sync() }
            }
        }
    }
}
