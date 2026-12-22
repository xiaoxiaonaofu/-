import SwiftUI
import UIKit

/// v2-1.3.10 真zoom侧滑退出。1.3.9问题:scaleDrop仅0.06且p=tx/全屏宽,拖120pt只缩到0.982,视觉=平移;底层静止、ultraThin模糊0.4几乎看不见。
///
/// 蓝本 = 自有墨海第一版侧滑转场（git 6f22bfd「左边缘跟手飞出退出」+
/// 系统 zoom 时期被认可的跟手感）：逻辑极简——左缘起手、页面直接跟手
/// 右移飞出、松手 dx>120 或速度>800 退出、否则 spring 回弹。没有多层
/// 状态机、没有资格标记竞态、没有 animator 交棒。
///
/// 1.3.6–1.3.8 的旧实现问题（真机反馈：zoom 没生效/转场没做好/模糊太重很怪）：
/// 模糊方向反了——旧版 scrub 随退出进度 p 增大而加深模糊，退出完成瞬间
/// 底层是全糊的，pop 清理后又突然变清，必然怪且残留。正确双向模糊：
/// 刚露出时最糊（轻量上限），随 p 增大逐渐变清，p=1 时完全清晰，
/// pop 无跳变；回推时反向重新变糊。双向跟手、轻量。
///
/// 硬规则保留：仅左缘 24pt 内起手右滑退出；其他位置右滑不接收触摸，
/// 原样交给翻页（上一页）；跟手缩放露底层；可回推取消（vX≤-400 无条件取消）。
final class ZoomPopCoordinator: NSObject, UIGestureRecognizerDelegate {
    // 参数集中一处，真机反馈后只调这里。
    static let edgeWidth: CGFloat = 24          // 左缘触发区
    static let finishDistance: CGFloat = 120    // 第一版阈值：拖过 120pt 退出
    static let finishVelocity: CGFloat = 800    // 第一版阈值：甩速 >800 退出
    static let cancelVelocity: CGFloat = -400   // 回推甩速 ≤-400 无条件取消
    static let scaleDrop: CGFloat = 0.14        // 真zoom:1→0.86,明显缩小推出
    static let zoomSpan: CGFloat = 0.55         // 拖到55%屏宽即完成zoom进度,前段就看得见缩小
    static let backdropScaleFrom: CGFloat = 0.94 // 底层0.94→1同步放大
    static let cornerMax: CGFloat = 28          // 跟手圆角 0 → 20
    /// 模糊上限（刚露出时）：ultraThin 只 scrub 到 0.4，轻，不糊成一团；
    /// 随退出进度线性降到 0。比 1.3.8 的 0.45 更轻且方向正确。
    static let blurMaxFraction: CGFloat = 0.6
    static let scrimMaxAlpha: CGFloat = 0.12    // 底层压暗上限，随进度降到 0

    private enum Keys {
        nonisolated(unsafe) static var eligible: UInt8 = 0
        nonisolated(unsafe) static var coordinator: UInt8 = 0
    }

    private weak var nav: UINavigationController?
    private var edgePan: UIScreenEdgePanGestureRecognizer?
    private var dragging = false
    private var settling = false
    private weak var outgoing: UIView?
    private var backdrop: UIView?               // 上一页快照容器
    private var blurView: UIVisualEffectView?
    private var blurScrub: UIViewPropertyAnimator?
    private var scrim: UIView?
    private var settleAnimator: UIViewPropertyAnimator?

    // MARK: 资格与安装（API 与旧版一致，其他文件零改动）

    static func markEligible(_ vc: UIViewController?) {
        guard let vc else { return }
        objc_setAssociatedObject(vc, &Keys.eligible, true, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
    }

    static func isEligible(_ vc: UIViewController?) -> Bool {
        guard let vc else { return false }
        return (objc_getAssociatedObject(vc, &Keys.eligible) as? Bool) == true
    }

    /// 翻页手势登记口保留（ReaderTextView 在用）。让位由翻页侧 delegate
    /// 对左缘 edge pan 的 shouldRequireFailureOf 实现，本模块不再全局 require，
    /// 不拖慢非左缘翻页判定。
    static func registerReaderPan(_ recognizer: UIGestureRecognizer) {}

    static func coordinator(for nav: UINavigationController) -> ZoomPopCoordinator {
        if let existing = objc_getAssociatedObject(nav, &Keys.coordinator) as? ZoomPopCoordinator {
            return existing
        }
        let created = ZoomPopCoordinator()
        objc_setAssociatedObject(nav, &Keys.coordinator, created, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        created.install(on: nav)
        return created
    }

    private func install(on nav: UINavigationController) {
        self.nav = nav
        let pan = UIScreenEdgePanGestureRecognizer(target: self, action: #selector(handleEdgePan(_:)))
        pan.edges = .left
        pan.name = "MohaiEdgeExit"
        pan.delegate = self
        pan.maximumNumberOfTouches = 1
        nav.view.addGestureRecognizer(pan)
        edgePan = pan
    }

    /// 资格页在栈顶时关系统 interactivePop，避免双驱动；非资格页恢复系统返回。
    func refreshSystemPop() {
        guard let nav, !dragging, !settling else { return }
        let eligible = nav.viewControllers.count > 1 && Self.isEligible(nav.topViewController)
        nav.interactivePopGestureRecognizer?.isEnabled = !eligible
    }

    // MARK: 门控：只有左缘 24pt + 资格页才接收触摸，其余全部放行给翻页

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        guard gestureRecognizer === edgePan, let nav, !dragging, !settling,
              nav.viewControllers.count > 1,
              Self.isEligible(nav.topViewController) else { return false }
        return touch.location(in: nav.view).x <= Self.edgeWidth
    }

    func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        guard let nav, let edgePan, gestureRecognizer === edgePan else { return false }
        let v = edgePan.velocity(in: nav.view)
        // 必须以向右为主方向起手；纵向滑动放行给滚动。
        return v.x > 0 && abs(v.x) > abs(v.y)
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                           shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
        false
    }

    // MARK: 跟手（第一版逻辑：页面直接跟手飞出）

    @objc private func handleEdgePan(_ pan: UIScreenEdgePanGestureRecognizer) {
        guard let nav else { return }
        let width = max(nav.view.bounds.width, 1)
        switch pan.state {
        case .began:
            beginDrag()
            apply(translation: max(pan.translation(in: nav.view).x, 0), width: width)
        case .changed:
            guard dragging else { return }
            apply(translation: max(pan.translation(in: nav.view).x, 0), width: width)
        case .ended, .cancelled, .failed:
            guard dragging else { return }
            let dx = max(pan.translation(in: nav.view).x, 0)
            let vx = pan.velocity(in: nav.view).x
            // 第一版判定 + 回推取消：甩回（vX≤-400）无条件取消，哪怕已拖过阈值。
            let finish = pan.state == .ended
                && vx > Self.cancelVelocity
                && (dx > Self.finishDistance || vx > Self.finishVelocity)
            settle(finish: finish, width: width)
        default:
            break
        }
    }

    private func beginDrag() {
        guard let nav, nav.viewControllers.count > 1,
              let top = nav.topViewController?.view,
              let below = nav.viewControllers[nav.viewControllers.count - 2].view else { return }
        dragging = true
        outgoing = top

        // 底层：上一页快照（snapshotView 取当前 layer，不强制重绘整页）。
        let snap = below.snapshotView(afterScreenUpdates: false)
            ?? UIView(frame: nav.view.bounds)
        snap.frame = nav.view.bounds
        snap.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        snap.isUserInteractionEnabled = false
        nav.view.insertSubview(snap, belowSubview: top)
        backdrop = snap

        // 双向轻模糊：scrub 驱动半径，fraction 随进度从上限降到 0（见 apply）。
        let blur = UIVisualEffectView(effect: nil)
        blur.frame = snap.bounds
        blur.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        blur.isUserInteractionEnabled = false
        snap.addSubview(blur)
        blurView = blur
        let scrub = UIViewPropertyAnimator(duration: 1, curve: .linear) {
            blur.effect = UIBlurEffect(style: .systemThinMaterial)
        }
        scrub.pauseAnimation()
        blurScrub = scrub

        let dim = UIView(frame: snap.bounds)
        dim.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        dim.backgroundColor = .black
        dim.isUserInteractionEnabled = false
        snap.addSubview(dim)
        scrim = dim

        top.layer.masksToBounds = true
        apply(translation: 0, width: max(nav.view.bounds.width, 1))
    }

    /// 单一进度 p 驱动全部：右移跟手 + 轻缩放 + 圆角 + 模糊变清 + 压暗消退。
    /// 回推时 p 减小，模糊反向加深——双向跟手。
    private func apply(translation tx: CGFloat, width: CGFloat) {
        // zoom进度按55%屏宽算满,不是全屏宽:拖120pt时p≈0.55、scale≈0.92,
        // 上下各露出约35pt底层,肉眼明确是缩小推出而非平移。
        let p = min(max(tx / (width * Self.zoomSpan), 0), 1)
        let scale = 1 - Self.scaleDrop * p
        outgoing?.transform = CGAffineTransform(a: scale, b: 0, c: 0, d: scale, tx: tx, ty: 0)
        outgoing?.layer.cornerRadius = Self.cornerMax * p
        // 底层同步放大0.94→1 + 模糊由糊变清,回推反向。
        let bs = Self.backdropScaleFrom + (1 - Self.backdropScaleFrom) * p
        backdrop?.transform = CGAffineTransform(scaleX: bs, y: bs)
        blurScrub?.fractionComplete = Self.blurMaxFraction * (1 - p)
        scrim?.alpha = Self.scrimMaxAlpha * (1 - p)
    }

    // MARK: 松手收束（第一版：飞出 0.25s easeOut / 回弹 spring 0.35/0.85）

    private func settle(finish: Bool, width: CGFloat) {
        dragging = false
        settling = true
        // scrub 交棒：先停在当前半径，再由收束动画把 effect 渐变到终态，
        // 避免 fraction 与 effect 双写跳变。
        blurScrub?.stopAnimation(false)
        blurScrub?.finishAnimation(at: .current)
        blurScrub = nil

        let animator: UIViewPropertyAnimator
        if finish {
            animator = UIViewPropertyAnimator(duration: 0.25, curve: .easeOut) {
                self.apply(translation: width, width: width)
                self.blurView?.effect = nil          // 底层完全变清再 pop，无残留跳变
                self.scrim?.alpha = 0
            }
        } else {
            animator = UIViewPropertyAnimator(duration: 0.35, dampingRatio: 0.85) {
                self.apply(translation: 0, width: width)
                self.blurView?.effect = UIBlurEffect(style: .systemThinMaterial)
                self.scrim?.alpha = Self.scrimMaxAlpha
            }
        }
        animator.addCompletion { _ in
            guard self.settleAnimator === animator else { return }
            self.settleAnimator = nil
            self.settling = false
            if finish {
                self.nav?.popViewController(animated: false)
            }
            self.cleanup()
            self.refreshSystemPop()
        }
        settleAnimator = animator
        animator.startAnimation()
    }

    private func cleanup() {
        settleAnimator?.stopAnimation(true)
        settleAnimator = nil
        blurScrub?.stopAnimation(true)
        blurScrub = nil
        backdrop?.removeFromSuperview()
        backdrop = nil
        blurView = nil
        scrim = nil
        outgoing?.transform = .identity
        outgoing?.layer.cornerRadius = 0
        outgoing?.layer.masksToBounds = false
        outgoing = nil
        dragging = false
        settling = false
    }
}

/// 探针：把所在导航栈的栈顶托管 VC 标记为资格页并安装协调器。
/// 资格标在 nav.viewControllers 里的那个 VC 上（标探针子 VC 会恒不合格）。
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
            attach()
            coordinator?.refreshSystemPop()
        }

        override func viewWillDisappear(_ animated: Bool) {
            super.viewWillDisappear(animated)
            // 离开资格页后恢复系统返回（下一页若也是资格页，其探针会再关）。
            navigationController?.interactivePopGestureRecognizer?.isEnabled = true
        }

        private var coordinator: ZoomPopCoordinator? {
            navigationController.map { ZoomPopCoordinator.coordinator(for: $0) }
        }

        private func attach() {
            // 沿父链找到真正挂在导航栈上的 VC，标它；找不到则标栈顶。
            var host: UIViewController? = self
            while let current = host {
                if let nav = current.navigationController {
                    let stackVC = nav.viewControllers.first { $0 === current }
                        ?? nav.topViewController
                    ZoomPopCoordinator.markEligible(stackVC)
                    _ = ZoomPopCoordinator.coordinator(for: nav)
                    return
                }
                host = current.parent
            }
        }
    }
}

extension View {
    /// 详情页 / 阅读页共用：标记资格并安装左缘跟手退出（1.3.10 真zoom版）。
    func interactiveZoomPopEligible() -> some View {
        background(ZoomPopProbe().allowsHitTesting(false))
    }
}
