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
    /// v2.6 菜单/设置打开时禁用 PVC pan+三区 tap：SwiftUI 菜单盖在上面
    /// 并不能挡 UIKit 手势，拖字号滑杆会同时被 PVC pan 识别翻页。
    var gesturesEnabled: Bool = true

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
        tap.isEnabled = gesturesEnabled
        context.coordinator.tapRecognizer = tap
        pvc.view.addGestureRecognizer(tap)
        // v2.7 边界手拖跨章观察者：PVC dataSource 边界返回 nil，
        // 手拖到章首/章末原本拖不动；观察 pan 位移，边界拖过阈值
        // 触发 onEdgeTap 跨章（新章以 pageCurl 卷入）。不取消触摸、
        // 与 PVC pan 同时识别，不抢跟手。
        let boundaryPan = UIPanGestureRecognizer(
            target: context.coordinator,
            action: #selector(Coordinator.handleBoundaryPan(_:)))
        boundaryPan.cancelsTouchesInView = false
        boundaryPan.delegate = context.coordinator
        boundaryPan.isEnabled = gesturesEnabled
        context.coordinator.boundaryPan = boundaryPan
        pvc.view.addGestureRecognizer(boundaryPan)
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
        // v2.6 手势隔离：菜单开时 PVC pan+三区 tap 全禁（滑杆/开关/Picker
        // 拖动不再翻页）；菜单关时恢复 pan 防偶发划不动，PVC 自带 tap
        // 保持禁用防双翻。当前页 alpha 强制 1 防整页灰字残留。
        for g in pvc.gestureRecognizers where g is UIPanGestureRecognizer {
            g.isEnabled = gesturesEnabled
        }
        c.tapRecognizer?.isEnabled = gesturesEnabled
        c.boundaryPan?.isEnabled = gesturesEnabled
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
        /// v2.6 连点合并：动画中单击只累积净 delta，不逐次改 pageIndex
        /// （逐次改会连环触发 SwiftUI 更新/存进度/统计，快速连点卡顿主因）；
        /// 落页后净 delta 一次应用、单次卷角直达目标页。
        private var burstNetDelta = 0
        /// 动画代次：setViewControllers completion 与 didFinish 双路都会到，
        /// 只有当前代次的第一路能收尾+drain，迟到的一路不得误解锁新动画。
        private var animationGeneration = 0
        private var pendingTarget: Int?
        private var pendingReset = false
        private var watchdog: Task<Void, Never>?
        /// 页 hosting 缓存：PVC dataSource 会反复索要邻页，
        /// 每次新建 hosting+UITextView 是跟手失败/卡顿来源之一。
        private var hostCache: [Int: PageHost] = [:]
        /// v2.1 进阅读防误翻：PVC 刚挂载时，点「继续阅读」的那次触摸抬起
        /// 可能落到三区 tap 上；且进度恢复可能在挂载后才改 pageIndex。
        /// 挂载后 0.45s 内忽略 tap、pageIndex 变化只无动画定位，不卷页。
        private let mountedAt = Date.now
        private var gestureTransition = false
        var tapRecognizer: UITapGestureRecognizer?
        var boundaryPan: UIPanGestureRecognizer?
        private var boundaryCrossTriggered = false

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
            burstNetDelta = 0
            animationGeneration += 1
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
                  Date.now.timeIntervalSince(mountedAt) >= 0.45
            else { return false }
            let direction: UIPageViewController.NavigationDirection =
                owner.crossDirection > 0 ? .forward : .reverse
            hostCache.removeAll()   // 旧页 hosting 由 PVC 持有，动画期间不消失
            guard let h = host(target) else { return false }
            signature = makeSignature()
            animating = true
            animationGeneration += 1
            let generation = animationGeneration
            armWatchdog()
            h.view.frame = pvc.view.bounds
            pvc.setViewControllers([h], direction: direction, animated: true) { [weak self] finished in
                Task { @MainActor in
                    guard let self, generation == self.animationGeneration else { return }
                    self.animationGeneration += 1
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
            // v2.7 延迟优化：旧版每次 sync 递归遍历整棵视图树清 alpha，
            // 单击/手拖每帧都付这个成本；只清 PVC 与当前页两层，
            // 深层修复在 didFinish 落页时做一次。
            guard let pvc else { return }
            if pvc.view.alpha != 1 { pvc.view.alpha = 1 }
            if let h = pvc.viewControllers?.first as? PageHost,
               h.view.alpha != 1 {
                h.view.alpha = 1
                h.view.tintAdjustmentMode = .normal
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
            // v2.6 提交守卫：菜单/设置打开时页码变化（重排等）只无动画
            // 定位，绝不卷页；连点残留一并清掉。
            if !owner.gesturesEnabled {
                burstNetDelta = 0
                pendingTarget = nil
                reset(to: target)
                return
            }
            if Date.now.timeIntervalSince(mountedAt) < 0.45 {
                reset(to: target)   // 进阅读进度恢复：无动画定位，禁止自动卷一页
                return
            }
            if animating {
                pendingTarget = target
                return
            }
            guard let h = host(target) else { return }
            animating = true
            animationGeneration += 1
            let generation = animationGeneration
            armWatchdog()
            h.view.frame = pvc.view.bounds
            let direction: UIPageViewController.NavigationDirection =
                target > currentIndex ? .forward : .reverse
            pvc.setViewControllers([h], direction: direction, animated: true) { [weak self] finished in
                Task { @MainActor in
                    guard let self, generation == self.animationGeneration else { return }
                    self.animationGeneration += 1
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
            // v2.6 连点净 delta 一次应用：单次卷角直达，越界只跨一章。
            if burstNetDelta != 0, !pendingReset {
                let net = burstNetDelta
                burstNetDelta = 0
                let base = pendingTarget ?? currentIndex
                pendingTarget = nil
                let target = base + net
                if owner.pages.indices.contains(target) {
                    if target != currentIndex {
                        owner.pageIndex = target
                        sync()
                    }
                } else if base == (net > 0 ? owner.pages.count - 1 : 0) {
                    owner.onEdgeTap?(net > 0 ? 1 : -1)
                } else {
                    // 先单次卷到边界页，落页后再跨章，不丢连点方向
                    burstNetDelta = net > 0 ? 1 : -1
                    let boundary = net > 0 ? owner.pages.count - 1 : 0
                    owner.pageIndex = boundary
                    sync()
                }
                return
            }
            if pendingReset {
                pendingReset = false
                burstNetDelta = 0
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
        /// v2.6 程序卷角约 0.45s，watchdog 缩到 0.65s：旧版 1.2s 让
        /// 连点卡住时要等一秒多才恢复。手拖转场手指还在拖
        /// （pan began/changed）时只续期不解锁，防卷角中途
        /// setViewControllers 造成划不动/阴影残留。
        private func armWatchdog() {
            watchdog?.cancel()
            watchdog = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(0.65))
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
                self.animationGeneration += 1
                self.animating = false
                self.gestureTransition = false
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
            // 进阅读 0.45s 内忽略 tap：防「继续阅读」触摸抬起穿透自动翻页。
            guard Date.now.timeIntervalSince(mountedAt) >= 0.45 else { return }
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
            // v2.6 动画中连点合并净 delta，落页单次卷角直达；
            // 首点立即走 PVC 原生 pageCurl，保证响应不延迟。
            if animating {
                burstNetDelta = min(12, max(-12, burstNetDelta + delta))
                return
            }
            owner.onEdgeTap?(delta)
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
            // v2.6 双路收尾：didFinish 与 setViewControllers completion
            // 谁先到谁 drain，代次+1 使迟到一路直接 no-op，
            // 不再误解锁已启动的下一次卷角（连点卡住主因之一）。
            animationGeneration += 1
            animating = false
            gestureTransition = false
            watchdog?.cancel()
            // 无论完成还是取消，都以 PVC 实际显示页对齐两边，
            // 防取消后 currentIndex/pageIndex 与实际页脱节、之后翻不动。
            for g in pvc.gestureRecognizers where g is UIPanGestureRecognizer {
                g.isEnabled = owner.gesturesEnabled
            }
            if let h = pvc.viewControllers?.first as? PageHost {
                h.view.alpha = 1
                h.view.tintAdjustmentMode = .normal
                currentIndex = h.index
                if owner.pageIndex != h.index, pendingTarget == nil, !pendingReset, burstNetDelta == 0 {
                    owner.pageIndex = h.index
                }
            }
            // 落页后预热邻页 hosting，下一次单击/手拖零创建延迟
            DispatchQueue.main.async { [weak self] in
                guard let self, !self.animating else { return }
                _ = self.host(self.currentIndex + 1)
                _ = self.host(self.currentIndex - 1)
            }
            drainPending()
        }

        /// v2.7 边界手拖跨章：章末左拖 / 章首右拖（起点 x>=24，
        /// 左边缘留系统返回）位移过 56pt 触发一次跨章；非边界不动作，
        /// PVC 原生跟手卷角不受影响。
        @objc func handleBoundaryPan(_ g: UIPanGestureRecognizer) {
            guard let view = g.view, owner.gesturesEnabled else { return }
            switch g.state {
            case .began:
                boundaryCrossTriggered = false
            case .changed:
                guard !boundaryCrossTriggered, !animating,
                      owner.crossDirection == 0,
                      owner.pagesChapterIndex == owner.chapterIndex,
                      Date.now.timeIntervalSince(mountedAt) >= 0.45
                else { return }
                let t = g.translation(in: view)
                guard abs(t.x) > 56, abs(t.x) > abs(t.y) else { return }
                if t.x < 0, currentIndex >= owner.pages.count - 1 {
                    boundaryCrossTriggered = true
                    owner.onEdgeTap?(1)
                } else if t.x > 0, currentIndex <= 0,
                          g.location(in: view).x - t.x >= 24 {
                    boundaryCrossTriggered = true
                    owner.onEdgeTap?(-1)
                }
            default:
                break
            }
        }
    }
}
