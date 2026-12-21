import SwiftUI
import UIKit

/// v2.0 仿真翻页（唯一翻页特效）：UIPageViewController 原生 pageCurl。
/// 单效果原则：
/// - 每页是不可滚动的单页文本（pages[index] 子串），不再整章偏移渲染，
///   杜绝「又是滚动又是仿真」的双效果。
/// - 不加任何自定义 pan，跟手完全交给 PVC 自带 pan；只保留一个
///   不拦截触摸的 tap 识别三区（左/右翻页、中呼菜单），与 pan 同时识别。
/// - PVC 与每页 hosting view 全屏铺满（含安全区），卷角覆盖整屏；
///   文字位置由 ReaderPageView 内部 insets 控制。
struct CurlPageView: UIViewControllerRepresentable {
    let pages: [NSAttributedString]
    @Binding var pageIndex: Int
    let chapterIndex: Int
    let contentRevision: Int
    let background: Color
    let insets: EdgeInsets
    var onEdgeTap: ((Int) -> Void)?
    var onSelection: ((ReaderSelectionAction, String) -> Void)?
    var onMeasure: ((CGSize) -> Void)?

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
        pvc.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        // 禁用 PVC 自带 tap（会与三区 tap 双翻）；pan 是唯一跟手通道，必须保留。
        for g in pvc.gestureRecognizers where g is UITapGestureRecognizer {
            g.isEnabled = false
        }
        // 三区 tap：挂在 PVC view 上，不取消触摸、与 pan 同时识别，
        // 拖动时 tap 自然失败，不抢跟手。
        let tap = UITapGestureRecognizer(
            target: context.coordinator,
            action: #selector(Coordinator.handleTap(_:)))
        tap.cancelsTouchesInView = false
        tap.delegate = context.coordinator
        pvc.view.addGestureRecognizer(tap)
        context.coordinator.pvc = pvc
        context.coordinator.reset(to: pageIndex)
        return pvc
    }

    func updateUIViewController(_ pvc: UIPageViewController, context: Context) {
        let c = context.coordinator
        c.owner = self
        pvc.view.backgroundColor = UIColor(background)
        if let parent = pvc.parent {
            pvc.view.frame = parent.view.bounds
        }
        c.sync()
    }

    final class PageHost: UIHostingController<ReaderPageView> {
        var index: Int = 0
    }

    final class Coordinator: NSObject, UIPageViewControllerDataSource,
                             UIPageViewControllerDelegate,
                             UIGestureRecognizerDelegate {
        var owner: CurlPageView
        weak var pvc: UIPageViewController?
        private var currentIndex: Int = 0
        private var signature: String = ""
        private var animating = false
        private var pendingTarget: Int?
        private var pendingReset = false
        private var watchdog: Task<Void, Never>?
        /// 页 hosting 缓存：PVC dataSource 会反复索要邻页，
        /// 每次新建 hosting+UITextView 是跟手失败/卡顿来源之一。
        private var hostCache: [Int: PageHost] = [:]

        init(owner: CurlPageView) { self.owner = owner }

        private func makeSignature() -> String {
            "\(owner.chapterIndex)|\(owner.contentRevision)|\(owner.pages.count)"
        }

        /// 单页子串渲染：续页首段去掉首行缩进与段前距，
        /// 否则子串重排比切片多一行、页尾被裁（上下页对不上）。
        private func pageText(_ index: Int) -> NSAttributedString {
            let raw = owner.pages[index]
            guard index > 0, raw.length > 0 else { return raw }
            let m = NSMutableAttributedString(attributedString: raw)
            let ns = raw.string as NSString
            var firstPara = ns.paragraphRange(
                for: NSRange(location: 0, length: 0))
            if firstPara.length == 0 {
                firstPara = NSRange(location: 0, length: min(1, raw.length))
            }
            m.enumerateAttribute(.paragraphStyle, in: firstPara) { value, range, _ in
                guard let style = value as? NSParagraphStyle,
                      let copy = style.mutableCopy() as? NSMutableParagraphStyle
                else { return }
                copy.firstLineHeadIndent = 0
                copy.paragraphSpacingBefore = 0
                m.addAttribute(.paragraphStyle, value: copy, range: range)
            }
            return m
        }

        private func host(_ index: Int) -> PageHost? {
            guard owner.pages.indices.contains(index) else { return nil }
            if let cached = hostCache[index] { return cached }
            let view = ReaderPageView(
                attributedText: pageText(index),
                background: owner.background,
                onSelection: owner.onSelection,
                onEdgeTap: nil,
                onMeasure: owner.onMeasure,
                contentInsets: owner.insets,
                revision: owner.contentRevision ^ index,
                isPrimary: index == owner.pageIndex)
            let h = PageHost(rootView: view)
            h.index = index
            h.view.backgroundColor = UIColor(owner.background)
            h.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            h.view.insetsLayoutMarginsFromSafeArea = false
            if let pvc { h.view.frame = pvc.view.bounds }
            hostCache[index] = h
            // 只留当前页 ±2，防整章 hosting 常驻。
            for key in hostCache.keys where abs(key - index) > 2 {
                hostCache.removeValue(forKey: key)
            }
            return h
        }

        func reset(to index: Int) {
            guard let pvc, let h = host(index) else { return }
            currentIndex = index
            signature = makeSignature()
            animating = false
            pendingTarget = nil
            pendingReset = false
            h.view.frame = pvc.view.bounds
            pvc.setViewControllers([h], direction: .forward, animated: false)
        }

        /// SwiftUI 侧 pageIndex 变化（单击/音量键/自动翻页）→ PVC 卷角动画；
        /// 章节/内容变化 → 无动画重置。手滑时 PVC 已落页，两边一致不动作。
        func sync() {
            guard let pvc, !owner.pages.isEmpty else { return }
            let target = min(max(0, owner.pageIndex), owner.pages.count - 1)
            if makeSignature() != signature {
                hostCache.removeAll()
                if animating {
                    pendingReset = true
                } else {
                    reset(to: target)
                }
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
            h.view.frame = pvc.view.bounds
            let direction: UIPageViewController.NavigationDirection =
                target > currentIndex ? .forward : .reverse
            pvc.setViewControllers([h], direction: direction, animated: true) { [weak self] _ in
                Task { @MainActor in
                    guard let self else { return }
                    self.animating = false
                    self.watchdog?.cancel()
                    self.currentIndex = target
                    self.drainPending()
                }
            }
        }

        private func drainPending() {
            if pendingReset {
                pendingReset = false
                hostCache.removeAll()
                reset(to: min(max(0, owner.pageIndex),
                              max(0, owner.pages.count - 1)))
                return
            }
            if let pending = pendingTarget {
                pendingTarget = nil
                if pending != currentIndex { sync() }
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
                self.drainPending()
            }
        }

        // MARK: 三区 tap（不抢 pan）
        @objc func handleTap(_ gesture: UITapGestureRecognizer) {
            guard let view = gesture.view, !animating else { return }
            let location = gesture.location(in: view)
            if location.x < 24 { return }   // 左边缘留给系统返回
            let third = view.bounds.width / 3
            owner.onEdgeTap?(location.x < third ? -1
                             : (location.x > third * 2 ? 1 : 0))
        }

        func gestureRecognizer(
            _ g: UIGestureRecognizer,
            shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
            true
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
            drainPending()
        }
    }
}
