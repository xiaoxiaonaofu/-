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
    let pagesChapterIndex: Int
    @Binding var crossDirection: Int
    let contentRevision: Int
    let background: Color
    var foreground: Color = .primary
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
        // 新挂载无旧页可卷（进阅读/失败重试），残留跨章方向直接清掉防串扰
        if crossDirection != 0 {
            let binding = $crossDirection
            Task { @MainActor in binding.wrappedValue = 0 }
        }
        return pvc
    }

    func updateUIViewController(_ pvc: UIPageViewController, context: Context) {
        let c = context.coordinator
        c.owner = self
        pvc.view.backgroundColor = UIColor(background)
        if let parent = pvc.parent {
            pvc.view.frame = parent.view.bounds
        }
        // v2.3 偶发划不动：PVC 自带 pan 若被系统/限制器误禁，update 时恢复；
        // tap 保持禁用防双翻。当前页 alpha 强制 1 防整页灰字残留。
        for g in pvc.gestureRecognizers where g is UIPanGestureRecognizer {
            if !g.isEnabled { g.isEnabled = true }
        }
        pvc.view.alpha = 1
        pvc.view.tintAdjustmentMode = .normal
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
        /// v2.1 进阅读防误翻：PVC 刚挂载时，点「继续阅读」的那次触摸抬起
        /// 可能落到三区 tap 上；且进度恢复可能在挂载后才改 pageIndex。
        /// 挂载后 0.9s 内忽略 tap、pageIndex 变化只无动画定位，不卷页。
        private let mountedAt = Date.now
        private var gestureTransition = false

        init(owner: CurlPageView) { self.owner = owner }

        private func makeSignature() -> String {
            "\(owner.chapterIndex)|\(owner.contentRevision)|\(owner.pages.count)"
        }

        /// 单页子串渲染：续页首段去掉首行缩进与段前距，
        /// 否则子串重排比切片多一行、页尾被裁（上下页对不上）。
        private func pageText(_ index: Int) -> NSAttributedString {
            let raw0 = owner.pages[index]
            // v2.3 灰字防线：前景色缺失/半透明时整页补满不透明前景
            let raw: NSAttributedString
            if raw0.length > 0,
               raw0.attribute(.foregroundColor, at: 0, effectiveRange: nil) == nil {
                let m = NSMutableAttributedString(attributedString: raw0)
                m.addAttribute(.foregroundColor,
                               value: UIColor(owner.foreground),
                               range: NSRange(location: 0, length: raw0.length))
                raw = m
            } else { raw = raw0 }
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
            h.view.alpha = 1
            h.view.tintAdjustmentMode = .normal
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
        /// v2.2 跨章卷角：旧章页仍在 PVC 上，新章目标页以 pageCurl 卷入
        /// （后退 reverse 落上章末页、前进 forward 落下章首版），不再无动画重置。
        @discardableResult
        private func animateCrossChapter(to target: Int) -> Bool {
            guard let pvc, owner.crossDirection != 0,
                  owner.pagesChapterIndex == owner.chapterIndex,
                  pvc.viewControllers?.first != nil,
                  Date.now.timeIntervalSince(mountedAt) >= 0.9
            else { return false }
            let direction: UIPageViewController.NavigationDirection =
                owner.crossDirection > 0 ? .forward : .reverse
            hostCache.removeAll()   // 旧页 hosting 由 PVC 持有，动画期间不消失
            guard let h = host(target) else { return false }
            signature = makeSignature()
            animating = true
            armWatchdog()
            h.view.frame = pvc.view.bounds
            pvc.setViewControllers([h], direction: direction, animated: true) { [weak self] finished in
                Task { @MainActor in
                    guard let self else { return }
                    self.animating = false
                    self.watchdog?.cancel()
                    if finished {
                        self.currentIndex = target
                    } else if let actual = self.pvc?.viewControllers?.first as? PageHost {
                        self.currentIndex = actual.index
                    }
                    self.owner.crossDirection = 0
                    self.drainPending()
                }
            }
            return true
        }


        /// v2.3 灰字修复-on-sync：alpha/opacity 残留、游离快照层、
        /// rasterize 残留每次 sync 清理（不动 PVC 内部卷角层）。
        private func repairAppearance() {
            if !animating, let overlay = flipOverlay {
                overlay.removeFromSuperview()
                flipOverlay = nil
            }
            guard let pvc else { return }
            pvc.view.alpha = 1
            pvc.view.layer.opacity = 1
            pvc.view.layer.shouldRasterize = false
            if let h = pvc.viewControllers?.first as? PageHost {
                func fix(_ v: UIView) {
                    if v.alpha != 1 { v.alpha = 1 }
                    if v.layer.opacity != 1 { v.layer.opacity = 1 }
                    v.layer.shouldRasterize = false
                    v.tintAdjustmentMode = .normal
                    for sub in v.subviews { fix(sub) }
                }
                fix(h.view)
            }
        }

        func sync() {
            repairAppearance()
            guard let pvc, !owner.pages.isEmpty else { return }
            // v2.2 跨章等待期：pages 还是旧章，什么都不做，旧页保持显示
            if owner.crossDirection != 0,
               owner.pagesChapterIndex != owner.chapterIndex { return }
            let target = min(max(0, owner.pageIndex), owner.pages.count - 1)
            if makeSignature() != signature {
                if animating {
                    // 转场中清缓存会抽走 PVC 正在用的 hosting，手动翻页失效；
                    // 只记 pendingReset，落页后 drainPending 再清（跨章则补卷角）。
                    pendingReset = true
                } else if !animateCrossChapter(to: target) {
                    hostCache.removeAll()
                    reset(to: target)
                    if owner.crossDirection != 0 {
                        Task { @MainActor [weak self] in
                            self?.owner.crossDirection = 0
                        }
                    }
                }
                return
            }
            guard target != currentIndex else { return }
            if Date.now.timeIntervalSince(mountedAt) < 0.9 {
                reset(to: target)   // 进阅读进度恢复：无动画定位，禁止自动卷一页
                return
            }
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
            pvc.setViewControllers([h], direction: direction, animated: true) { [weak self] finished in
                Task { @MainActor in
                    guard let self else { return }
                    self.animating = false
                    self.watchdog?.cancel()
                    if finished {
                        self.currentIndex = target
                    } else if let actual = self.pvc?.viewControllers?.first as? PageHost {
                        // 动画被打断：以 PVC 实际页为准对齐，防两边脱节后翻不动。
                        self.currentIndex = actual.index
                        if self.owner.pageIndex != actual.index,
                           self.pendingTarget == nil {
                            self.owner.pageIndex = actual.index
                        }
                    }
                    self.drainPending()
                }
            }
        }

        private func drainPending() {
            if pendingReset {
                pendingReset = false
                let target = min(max(0, owner.pageIndex),
                                 max(0, owner.pages.count - 1))
                if animateCrossChapter(to: target) { return }
                hostCache.removeAll()
                reset(to: target)
                if owner.crossDirection != 0 { owner.crossDirection = 0 }
                return
            }
            if let pending = pendingTarget {
                pendingTarget = nil
                if pending != currentIndex { sync() }
            }
        }

        /// 锁必须带超时：动画 completion 丢失时强制解锁，不卡死。
        /// v2.3 手拖转场：手指还在拖（pan began/changed）时只续期不解锁，
        /// 旧版 1.2s 中途解锁会在 PVC 卷角中 setViewControllers，
        /// 造成划不动/阴影残留整页灰字。
        private func armWatchdog() {
            watchdog?.cancel()
            watchdog = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(1.2))
                guard let self, !Task.isCancelled, self.animating else { return }
                if self.gestureTransition,
                   let pvc = self.pvc,
                   pvc.gestureRecognizers.contains(where: {
                       $0 is UIPanGestureRecognizer
                           && ($0.state == .began || $0.state == .changed)
                   }) {
                    self.armWatchdog()
                    return
                }
                self.animating = false
                self.flipOverlay?.removeFromSuperview()
                self.flipOverlay = nil
                if let actual = self.pvc?.viewControllers?.first as? PageHost {
                    self.currentIndex = actual.index
                }
                if self.owner.pagesChapterIndex == self.owner.chapterIndex {
                    self.owner.crossDirection = 0
                }
                self.drainPending()
            }
        }

        // MARK: 三区 tap（不抢 pan）
        @objc func handleTap(_ gesture: UITapGestureRecognizer) {
            guard let view = gesture.view else { return }
            // 进阅读 0.9s 内忽略 tap：防「继续阅读」触摸抬起穿透自动翻页。
            guard Date.now.timeIntervalSince(mountedAt) >= 0.9 else { return }
            // 跨章等待期忽略 tap，防旧章页码被改后与落页目标打架
            if owner.crossDirection != 0,
               owner.pagesChapterIndex != owner.chapterIndex { return }
            // 动画中左右 tap 不丢弃：照常回调，sync 会排进 pendingTarget 落页后补翻；
            // 中间呼菜单在动画中忽略，防菜单与卷页叠加。
            let loc0 = gesture.location(in: view)
            if animating, loc0.x >= view.bounds.width / 3,
               loc0.x <= view.bounds.width * 2 / 3 { return }
            let location = gesture.location(in: view)
            if location.x < 24 { return }   // 左边缘留给系统返回
            let third = view.bounds.width / 3
            let delta = location.x < third ? -1
                : (location.x > third * 2 ? 1 : 0)
            guard delta != 0 else { owner.onEdgeTap?(0); return }
            // 九宫格：上/中/下决定卷角起点行（-1 上 / 0 中 / 1 下）
            let rowThird = view.bounds.height / 3
            let row = location.y < rowThird ? -1
                : (location.y > rowThird * 2 ? 1 : 0)
            // 章内单击走九宫格自定义卷角；边界/动画中走原通道（跨章/排队）
            let target = currentIndex + delta
            if !animating, owner.pages.indices.contains(target),
               customFlip(delta: delta, row: row, target: target) {
                return
            }
            owner.onEdgeTap?(delta)
        }


        // MARK: 九宫格单击卷角（近似实现，诚实披露）
        /// PVC pageCurl 不支持指定卷角起点（无公开 API）。
        /// 近似：页面快照绕书脊（左边缘）做带透视的 rotateY 翻转，
        /// anchorPoint.y 按九宫格行取 0/0.5/1，上下行附加 rotationZ 倾斜，
        /// 视觉上从所点角/中间起翻；手拖仍是 PVC 原生真卷角。
        private var flipOverlay: UIImageView?
        private func snapshot(_ host: PageHost) -> UIImage? {
            guard let pvc else { return nil }
            host.view.frame = pvc.view.bounds
            host.view.alpha = 1
            // 未挂载的 hosting 直接 drawHierarchy 可能空白：临时入层级渲染
            let wasInHierarchy = host.view.superview != nil
            if !wasInHierarchy { pvc.view.addSubview(host.view) }
            host.view.layoutIfNeeded()
            defer { if !wasInHierarchy { host.view.removeFromSuperview() } }
            let renderer = UIGraphicsImageRenderer(bounds: pvc.view.bounds)
            return renderer.image { _ in
                host.view.drawHierarchy(in: pvc.view.bounds,
                                        afterScreenUpdates: true)
            }
        }
        private func customFlip(delta: Int, row: Int, target: Int) -> Bool {
            guard let pvc, let targetHost = host(target) else { return false }
            // +1 翻走当前页快照；-1 上一页快照从书脊翻入覆盖当前页
            let snapHost = delta > 0
                ? (pvc.viewControllers?.first as? PageHost) : targetHost
            guard let snapHost, let image = snapshot(snapHost) else { return false }
            let overlay = UIImageView(image: image)
            overlay.frame = pvc.view.bounds
            overlay.isUserInteractionEnabled = false
            overlay.backgroundColor = UIColor(owner.background)
            let anchorY: CGFloat = row < 0 ? 0 : (row > 0 ? 1 : 0.5)
            overlay.layer.anchorPoint = CGPoint(x: 0, y: anchorY)
            overlay.layer.position = CGPoint(x: 0,
                                             y: pvc.view.bounds.height * anchorY)
            // 阴影渐变模拟卷角明暗
            let shade = CAGradientLayer()
            shade.frame = overlay.bounds
            shade.colors = [UIColor.black.withAlphaComponent(0.28).cgColor,
                            UIColor.clear.cgColor]
            shade.startPoint = CGPoint(x: 1, y: 0.5)
            shade.endPoint = CGPoint(x: 0, y: 0.5)
            shade.opacity = delta > 0 ? 0 : 1
            overlay.layer.addSublayer(shade)
            pvc.view.addSubview(overlay)
            flipOverlay = overlay
            animating = true
            armWatchdog()
            let from = currentIndex
            currentIndex = target
            owner.pageIndex = target
            if delta > 0 {
                targetHost.view.frame = pvc.view.bounds
                pvc.setViewControllers([targetHost], direction: .forward,
                                       animated: false)
            }
            func transform(_ angle: CGFloat, _ tilt: CGFloat) -> CATransform3D {
                var t = CATransform3DIdentity
                t.m34 = -1.0 / 900.0
                t = CATransform3DRotate(t, angle, 0, 1, 0)
                t = CATransform3DRotate(t, tilt, 0, 0, 1)
                return t
            }
            let tilt = CGFloat(row) * 0.07
            let start = delta > 0 ? transform(0, 0) : transform(-1.45, -tilt)
            let end = delta > 0 ? transform(-1.45, tilt) : transform(0, 0)
            overlay.layer.transform = start
            CATransaction.begin()
            CATransaction.setAnimationDuration(0.45)
            CATransaction.setAnimationTimingFunction(
                CAMediaTimingFunction(name: .easeOut))
            CATransaction.setCompletionBlock { [weak self] in
                Task { @MainActor in
                    guard let self else { return }
                    if delta < 0 {
                        targetHost.view.frame = pvc.view.bounds
                        self.pvc?.setViewControllers(
                            [targetHost], direction: .reverse, animated: false)
                    }
                    overlay.removeFromSuperview()
                    if self.flipOverlay === overlay { self.flipOverlay = nil }
                    self.animating = false
                    self.watchdog?.cancel()
                    _ = from
                    self.drainPending()
                }
            }
            overlay.layer.transform = end
            shade.opacity = delta > 0 ? 1 : 0
            CATransaction.commit()
            readerLog("nineGridFlip delta=\(delta) row=\(row) target=\(target)")
            return true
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
            gestureTransition = true
            armWatchdog()
        }

        func pageViewController(
            _ pvc: UIPageViewController, didFinishAnimating finished: Bool,
            previousViewControllers: [UIViewController], transitionCompleted completed: Bool) {
            animating = false
            gestureTransition = false
            watchdog?.cancel()
            // 无论完成还是取消，都以 PVC 实际显示页对齐两边，
            // 防取消后 currentIndex/pageIndex 与实际页脱节、之后翻不动。
            for g in pvc.gestureRecognizers where g is UIPanGestureRecognizer {
                if !g.isEnabled { g.isEnabled = true }
            }
            if let h = pvc.viewControllers?.first as? PageHost {
                h.view.alpha = 1
                h.view.tintAdjustmentMode = .normal
                currentIndex = h.index
                if owner.pageIndex != h.index, pendingTarget == nil, !pendingReset {
                    owner.pageIndex = h.index
                }
            }
            drainPending()
        }
    }
}
