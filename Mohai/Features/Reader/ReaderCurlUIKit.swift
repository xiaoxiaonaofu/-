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
            if !animating, let overlay = meshOverlay {
                overlay.removeFromSuperview()
                meshOverlay = nil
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
                self.meshOverlay?.removeFromSuperview()
                self.meshOverlay = nil
                if let pvc = self.pvc {
                    for g in pvc.gestureRecognizers
                    where g is UIPanGestureRecognizer { g.isEnabled = true }
                }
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
            // 六位置：左上/左中/左下上一页，右上/右中/右下下一页，
            // 上/下行从对应角起卷、中行平翻（网格卷页，单击专用）。
            let rowThird = view.bounds.height / 3
            let row = location.y < rowThird ? -1
                : (location.y > rowThird * 2 ? 1 : 0)
            let target = currentIndex + delta
            if !animating, owner.pages.indices.contains(target),
               meshFlip(delta: delta, row: row, target: target) {
                return
            }
            owner.onEdgeTap?(delta)
        }


        // MARK: 六位置网格卷页（单击专用；手拖仍 PVC 原生）
        /// 条带网格：整页快照切 40 条竖片，每片按圆柱弯折积分定位+
        /// rotateY，拼成真卷曲面。row=-1/0/1（上/中/下）决定起卷角：
        /// 上行顶角领先（片层上倾）、中行平翻、下行底角领先。
        /// 隔离：overlay 挂 window（不挂 PVC.view，setViewControllers
        /// 不会清掉它——v2.3 无效果根因）；动画期禁 PVC pan，落页恢复；
        /// 边界跨章/动画中连点仍走 PVC 通道排队。
        private var meshOverlay: UIView?
        private func pageSnapshot(_ host: PageHost) -> UIImage? {
            guard let pvc, let window = pvc.view.window else { return nil }
            let frame = pvc.view.convert(pvc.view.bounds, to: window)
            let wasIn = host.view.superview != nil
            if !wasIn {
                host.view.frame = frame
                window.addSubview(host.view)
            }
            host.view.alpha = 1
            host.view.layoutIfNeeded()
            defer { if !wasIn { host.view.removeFromSuperview() } }
            let renderer = UIGraphicsImageRenderer(bounds: pvc.view.bounds)
            return renderer.image { _ in
                host.view.drawHierarchy(in: pvc.view.bounds,
                                        afterScreenUpdates: true)
            }
        }
        private func meshFlip(delta: Int, row: Int, target: Int) -> Bool {
            guard let pvc, let window = pvc.view.window,
                  let targetHost = host(target) else { return false }
            let snapHost = delta > 0
                ? (pvc.viewControllers?.first as? PageHost) : targetHost
            guard let snapHost, let image = pageSnapshot(snapHost),
                  let cg = image.cgImage else { return false }
            let bounds = pvc.view.bounds
            let W = bounds.width, H = bounds.height
            let container = UIView(frame: pvc.view.convert(bounds, to: window))
            container.isUserInteractionEnabled = false
            container.backgroundColor = .clear
            var persp = CATransform3DIdentity
            persp.m34 = -1.0 / 1100.0
            container.layer.sublayerTransform = persp
            window.addSubview(container)
            meshOverlay = container
            // 仲裁隔离：动画期 PVC pan 禁用，tap 连点走 pendingTarget
            for g in pvc.gestureRecognizers where g is UIPanGestureRecognizer {
                g.isEnabled = false
            }
            animating = true
            armWatchdog()
            currentIndex = target
            owner.pageIndex = target
            if delta > 0 {
                targetHost.view.frame = bounds
                pvc.setViewControllers([targetHost], direction: .forward,
                                       animated: false)
            }
            let slices = 40
            let sw = W / CGFloat(slices)
            let scale = image.scale
            // 进度采样：next 0→1，prev 1→0
            let steps = 16
            let progresses: [CGFloat] = (0...steps).map {
                let t = CGFloat($0) / CGFloat(steps)
                let eased = 1 - pow(1 - t, 2.2)
                return delta > 0 ? eased : 1 - eased
            }
            // 弯折模型：phi(u)=p*pi*u^0.72，位置沿弧长积分
            func sliceTransform(_ i: Int, _ p: CGFloat) -> (CATransform3D, CGFloat) {
                let u0 = CGFloat(i) / CGFloat(slices)
                var x: CGFloat = 0, z: CGFloat = 0
                let seg = 24
                for k in 0..<seg {
                    let u = u0 * CGFloat(k) / CGFloat(seg)
                    let phi = p * .pi * pow(u, 0.72)
                    let ds = (u0 * W) / CGFloat(seg)
                    x += cos(phi) * ds
                    z += sin(phi) * ds
                }
                let uMid = (CGFloat(i) + 0.5) / CGFloat(slices)
                let phiMid = p * .pi * pow(uMid, 0.72)
                let lead = sin(min(1, p) * .pi)  // 中途最明显，落页归零
                let yOff = CGFloat(row) * lead * uMid * H * 0.10
                let tilt = CGFloat(row) * lead * uMid * 0.16
                var t = CATransform3DIdentity
                t = CATransform3DTranslate(t, x, yOff, z)
                t = CATransform3DRotate(t, -phiMid, 0, 1, 0)
                t = CATransform3DRotate(t, tilt, 0, 0, 1)
                return (t, sin(phiMid) * 0.30)
            }
            CATransaction.begin()
            CATransaction.setCompletionBlock { [weak self] in
                Task { @MainActor in
                    guard let self else { return }
                    if delta < 0 {
                        targetHost.view.frame = bounds
                        self.pvc?.setViewControllers(
                            [targetHost], direction: .reverse, animated: false)
                    }
                    container.removeFromSuperview()
                    if self.meshOverlay === container { self.meshOverlay = nil }
                    if let pvc = self.pvc {
                        for g in pvc.gestureRecognizers
                        where g is UIPanGestureRecognizer { g.isEnabled = true }
                    }
                    self.animating = false
                    self.watchdog?.cancel()
                    self.drainPending()
                }
            }
            for i in 0..<slices {
                let crop = CGRect(x: CGFloat(i) * sw * scale, y: 0,
                                  width: (sw + 1) * scale,
                                  height: H * scale)
                guard let part = cg.cropping(to: crop) else { continue }
                let layer = CALayer()
                layer.contents = part
                layer.contentsScale = scale
                layer.isDoubleSided = true
                layer.anchorPoint = CGPoint(x: 0, y: 0.5)
                layer.bounds = CGRect(x: 0, y: 0, width: sw + 1, height: H)
                layer.position = CGPoint(x: 0, y: H / 2)
                let shade = CALayer()
                shade.frame = layer.bounds
                shade.backgroundColor = UIColor.black.cgColor
                shade.opacity = 0
                layer.addSublayer(shade)
                container.layer.addSublayer(layer)
                var transforms: [CATransform3D] = []
                var shades: [Float] = []
                for p in progresses {
                    let (t, s) = sliceTransform(i, p)
                    transforms.append(t)
                    shades.append(Float(s))
                }
                layer.transform = transforms.last ?? CATransform3DIdentity
                let anim = CAKeyframeAnimation(keyPath: "transform")
                anim.values = transforms.map { NSValue(caTransform3D: $0) }
                anim.duration = 0.55
                anim.fillMode = .forwards
                anim.isRemovedOnCompletion = false
                layer.add(anim, forKey: "meshFlip")
                shade.opacity = shades.last ?? 0
                let sAnim = CAKeyframeAnimation(keyPath: "opacity")
                sAnim.values = shades
                sAnim.duration = 0.55
                sAnim.fillMode = .forwards
                sAnim.isRemovedOnCompletion = false
                shade.add(sAnim, forKey: "meshShade")
            }
            CATransaction.commit()
            readerLog("meshFlip delta=\(delta) row=\(row) target=\(target)")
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
