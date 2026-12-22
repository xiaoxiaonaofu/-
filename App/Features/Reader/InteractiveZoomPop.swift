import SwiftUI
import UIKit

/// v2-1 单一交互 zoom 返回模块（墨海定版参数）。
/// 单一 recognizer、单一几何真源 p、同一 p 驱动 zoom + 模糊渐变；
/// 左边缘 24pt 硬门控、只左缘退出、禁下滑；详情页与阅读页共用。
/// 不依赖 transitionCoordinator.percentComplete；模糊用 UIViewPropertyAnimator scrub 真渐变半径。
final class ZoomPopCoordinator: NSObject, UIGestureRecognizerDelegate {
    static let edgeWidth: CGFloat = 24
    static let finishProgress: CGFloat = 0.5
    static let finishVelocity: CGFloat = 900
    static let cancelVelocity: CGFloat = -400
    static let rubber: CGFloat = 0.35
    static let scaleDrop: CGFloat = 0.10
    static let cornerMax: CGFloat = 22
    static let blurMaxAlpha: CGFloat = 1.0
    static let scrimMaxAlpha: CGFloat = 0.15

    private enum Keys {
        nonisolated(unsafe) static var eligible: UInt8 = 0
        nonisolated(unsafe) static var coordinator: UInt8 = 0
    }

    private enum Phase { case idle, interactive, settling }

    private weak var nav: UINavigationController?
    private var pan: UIPanGestureRecognizer?
    private var phase: Phase = .idle
    private var p: CGFloat = 0
    private weak var outgoing: UIView?
    private var snapshot: UIView?
    private var blurOverlay: UIVisualEffectView?
    private var blurAnimator: UIViewPropertyAnimator?
    private var touchStartX: CGFloat?
    private var beginTx: CGFloat = 0
    private var scrim: UIView?
    private var installed = false
    nonisolated(unsafe) private static var readerPans: [WeakPan] = []
    nonisolated(unsafe) private static var installedPans: [WeakPan] = []

    private struct WeakPan { weak var value: UIGestureRecognizer? }

    // MARK: 安装与资格

    static func markEligible(_ vc: UIViewController) {
        objc_setAssociatedObject(vc, &Keys.eligible, true, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
    }

    static func isEligible(_ vc: UIViewController?) -> Bool {
        guard let vc else { return false }
        return (objc_getAssociatedObject(vc, &Keys.eligible) as? Bool) == true
    }

    static func coordinator(for nav: UINavigationController) -> ZoomPopCoordinator {
        if let existing = objc_getAssociatedObject(nav, &Keys.coordinator) as? ZoomPopCoordinator {
            return existing
        }
        let created = ZoomPopCoordinator()
        objc_setAssociatedObject(nav, &Keys.coordinator, created, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        created.install(on: nav)
        return created
    }

    /// 阅读页把自己的翻页 pan/swipe 登记进来，左缘手势要求其让路（单路径）。
    static func registerReaderPan(_ recognizer: UIGestureRecognizer) {
        readerPans.removeAll { $0.value == nil }
        guard !readerPans.contains(where: { $0.value === recognizer }) else { return }
        readerPans.append(WeakPan(value: recognizer))
        // v2-n：让路要求在登记时就建立（shouldBegin 里再设太晚，翻页 pan 会先抢走手势）。
        installedPans.removeAll { $0.value == nil }
        for installed in installedPans {
            if let pan = installed.value { recognizer.require(toFail: pan) }
        }
    }

    func install(on nav: UINavigationController) {
        guard !installed else { return }
        installed = true
        self.nav = nav
        let recognizer = UIPanGestureRecognizer(target: self, action: #selector(handlePan(_:)))
        recognizer.delegate = self
        recognizer.maximumNumberOfTouches = 1
        recognizer.cancelsTouchesInView = true
        nav.view.addGestureRecognizer(recognizer)
        pan = recognizer
        Self.installedPans.removeAll { $0.value == nil }
        Self.installedPans.append(WeakPan(value: recognizer))
        for weak in Self.readerPans { weak.value?.require(toFail: recognizer) }
        // v2-n：系统侧滑让位本模块（仅在本手势失败时接管），
        // 防 SwiftUI 更新重置 isEnabled 后系统边缘手势抢走左缘。
        nav.interactivePopGestureRecognizer?.require(toFail: recognizer)
        refreshSystemPop()
    }

    /// 资格页在栈顶时关掉系统 interactivePop，保证只有一条返回路径。
    /// v2-l：cleanup 不再回调本方法，且仅在确有转场残留时回收——
    /// 根治 ineligible 时 refreshSystemPop↔cleanup 无限互递归（点书即栈溢出闪退根因）。
    func refreshSystemPop() {
        guard let nav, phase == .idle else { return }
        let eligible = nav.viewControllers.count > 1 && Self.isEligible(nav.topViewController)
        if !eligible, snapshot != nil || outgoing != nil { cleanup() }
        nav.interactivePopGestureRecognizer?.isEnabled = !eligible
    }

    // MARK: 门控（左缘 24pt、水平主导、禁下滑）

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                           shouldReceive touch: UITouch) -> Bool {
        // 落点判定：shouldBegin 时手指可能已滑出 24pt（快速滑失效根因），先记落点。
        if gestureRecognizer === pan, let nav {
            touchStartX = touch.location(in: nav.view).x
        }
        return true
    }

    func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        guard let nav, let pan, gestureRecognizer === pan, phase == .idle,
              nav.viewControllers.count > 1,
              Self.isEligible(nav.topViewController) else { return false }
        let startX = touchStartX ?? pan.location(in: nav.view).x
        let velocity = pan.velocity(in: nav.view)
        guard startX <= Self.edgeWidth, velocity.x > 0,
              abs(velocity.x) > abs(velocity.y) else { return false }
        for weak in Self.readerPans { weak.value?.require(toFail: pan) }
        // 补偿 pan 识别阈值已走的距离，防起手跳变。
        beginTx = pan.translation(in: nav.view).x
        beginTransition()
        return true
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                           shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
        false
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                           shouldBeRequiredToFailBy otherGestureRecognizer: UIGestureRecognizer) -> Bool {
        // v2-n：翻页/滚动 pan 与左右翻页 swipe 动态让位左缘 zoom（不依赖登记顺序）；
        // 本手势在非左缘/竖直滑动时立即 fail，其余手势随即接管，不影响正常翻页滚动。
        gestureRecognizer === pan &&
            (otherGestureRecognizer is UIPanGestureRecognizer || otherGestureRecognizer is UISwipeGestureRecognizer)
    }

    // MARK: 转场生命周期

    private func beginTransition() {
        guard let nav, nav.viewControllers.count > 1,
              let top = nav.topViewController?.view else { return }
        guard let below = nav.viewControllers[nav.viewControllers.count - 2].view else { return }
        outgoing = top
        // v2-j：只插上一页的"快照"（全新 UIView），绝不插/拔 SwiftUI 托管视图本体，
        // 避免与 NavigationStack 转场/布局冲突（g 版卡死闪退疑似根因）。
        // v2-n：上一页 view 可能已被 UIKit 移出窗口，snapshotView 易拿空；
        // 改 drawHierarchy 抓 layer 内容成图（不强制同步物化，避 g 版卡死教训）。
        let snap: UIView
        if below.bounds.width > 0, below.bounds.height > 0 {
            let renderer = UIGraphicsImageRenderer(bounds: below.bounds)
            let image = renderer.image { _ in below.drawHierarchy(in: below.bounds, afterScreenUpdates: false) }
            snap = UIImageView(image: image)
        } else {
            snap = UIView(frame: nav.view.bounds)
        }
        snap.frame = nav.view.bounds
        snap.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        nav.view.insertSubview(snap, belowSubview: top)
        snapshot = snap
        // 真渐变模糊：effect 从 nil 动画到 systemMaterial，animator scrub 驱动半径，
        // 双向跟手（拖出变清、推回变糊），不再是整层 alpha 淡出灰白雾。
        let blur = UIVisualEffectView(effect: nil)
        blur.frame = snap.bounds
        blur.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        blur.isUserInteractionEnabled = false
        snap.addSubview(blur)
        blurOverlay = blur
        let animator = UIViewPropertyAnimator(duration: 1, curve: .linear) {
            blur.effect = UIBlurEffect(style: .systemMaterial)
        }
        animator.pausesOnCompletion = true
        animator.startAnimation()
        animator.pauseAnimation()
        blurAnimator = animator
        let dim = UIView(frame: snap.bounds)
        dim.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        dim.backgroundColor = .black
        dim.alpha = Self.scrimMaxAlpha
        dim.isUserInteractionEnabled = false
        snap.addSubview(dim)
        scrim = dim
        top.layer.masksToBounds = true
        phase = .interactive
        p = 0
        apply(progress: 0, translation: 0)
    }

    @objc private func handlePan(_ recognizer: UIPanGestureRecognizer) {
        guard let nav, phase == .interactive else { return }
        let width = max(nav.view.bounds.width, 1)
        switch recognizer.state {
        case .changed:
            // translation 钳下限 ≥0：回推过头页面不往左跑露边。
            let tx = max(0, recognizer.translation(in: nav.view).x - beginTx)
            p = min(max(tx / width, 0), 1)
            let rubberTx = tx <= width ? tx : width + (tx - width) * Self.rubber
            apply(progress: p, translation: rubberTx)
        case .ended, .cancelled, .failed:
            let velocity = recognizer.velocity(in: nav.view).x
            // 回推取消：左甩速度 ≤cancelVelocity 无条件取消，哪怕已拖过一半。
            let finish = recognizer.state == .ended && velocity > Self.cancelVelocity
                && (p >= Self.finishProgress || velocity >= Self.finishVelocity)
            phase = .settling
            if finish {
                UIView.animate(withDuration: 0.32, delay: 0,
                               usingSpringWithDamping: 0.82, initialSpringVelocity: 0,
                               options: [.curveEaseOut, .allowUserInteraction]) {
                    self.apply(progress: 1, translation: width)
                } completion: { _ in
                    nav.popViewController(animated: false)
                    self.cleanup()
                    self.refreshSystemPop()
                }
            } else {
                UIView.animate(withDuration: 0.32, delay: 0,
                               usingSpringWithDamping: 0.82, initialSpringVelocity: 0,
                               options: [.curveEaseOut, .allowUserInteraction]) {
                    self.apply(progress: 0, translation: 0)
                } completion: { _ in
                    self.cleanup()
                    self.refreshSystemPop()
                }
            }
        default:
            break
        }
    }

    /// 同一 p 驱动 zoom 与模糊渐变：scale 1-0.10p、corner 22p、blur/scrim 随 (1-p) 退场。
    private func apply(progress: CGFloat, translation: CGFloat) {
        let scale = 1 - Self.scaleDrop * progress
        outgoing?.transform = CGAffineTransform(a: scale, b: 0, c: 0, d: scale,
                                                tx: translation, ty: 0)
        outgoing?.layer.cornerRadius = Self.cornerMax * progress
        blurAnimator?.fractionComplete = min(max(1 - progress, 0), 1)
        scrim?.alpha = Self.scrimMaxAlpha * (1 - progress)
    }

    private func cleanup() {
        blurAnimator?.stopAnimation(true)
        blurAnimator = nil
        touchStartX = nil
        beginTx = 0
        blurOverlay?.removeFromSuperview()
        blurOverlay = nil
        scrim?.removeFromSuperview()
        scrim = nil
        snapshot?.removeFromSuperview()
        snapshot = nil
        outgoing?.transform = .identity
        outgoing?.layer.cornerRadius = 0
        outgoing?.layer.masksToBounds = false
        outgoing = nil
        p = 0
        phase = .idle
    }
}

/// 探针：把 SwiftUI 宿主 VC 标记为资格页，并在其所属导航栈上安装单模块。
private struct ZoomPopProbe: UIViewControllerRepresentable {
    func makeUIViewController(context: Context) -> Probe { Probe() }
    func updateUIViewController(_ uiViewController: Probe, context: Context) {}

    final class Probe: UIViewController {
        override func didMove(toParent parent: UIViewController?) {
            super.didMove(toParent: parent)
            attach()
        }

        override func viewWillAppear(_ animated: Bool) {
            super.viewWillAppear(animated)
            attach()
        }

        override func viewDidAppear(_ animated: Bool) {
            super.viewDidAppear(animated)
            // v2-j：转场落定后才切系统 pop 开关，避免 push 中途禁用与系统转场冲突。
            coordinator?.refreshSystemPop()
        }

        override func viewWillDisappear(_ animated: Bool) {
            super.viewWillDisappear(animated)
            coordinator?.refreshSystemPop()
        }

        private var coordinator: ZoomPopCoordinator? {
            navigationController.map { ZoomPopCoordinator.coordinator(for: $0) }
        }

        private func attach() {
            var host: UIViewController? = self
            while let current = host {
                if let nav = current.navigationController {
                    // v2-l：资格标在导航栈顶层托管 VC（此前误标探针子 VC，
                    // 致 isEligible(top) 恒 false 并触发互递归闪退）。
                    ZoomPopCoordinator.markEligible(nav.topViewController ?? current)
                    _ = ZoomPopCoordinator.coordinator(for: nav)
                    return
                }
                host = current.parent
            }
        }
    }
}

extension View {
    /// 详情页 / 阅读页共用：标记资格并安装单一 zoom 返回模块。
    /// v2-j：快照法重做后回加（只插/拔快照 UIView，不碰 SwiftUI 托管视图；
    /// 系统 pop 开关仅在转场落定后切换）。定版参数不变：左缘 24pt、水平主导、禁下滑、
    /// finish p≥0.5||vX≥900、cancel vX≤−400、spring 0.32/0.82、scale 1−0.10p、corner 22p、blur 18*(1−p)。
    func interactiveZoomPopEligible() -> some View {
        background(ZoomPopProbe().allowsHitTesting(false))
    }
}