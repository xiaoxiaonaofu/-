import SwiftUI
import UIKit

/// v2-1.3.8 修 zoom 没生效+模糊太重：改 UIScreenEdgePanGestureRecognizer(.left) 接管
/// （翻页 pan/swipe 已有对左缘 edge pan 的让位判定，普通 pan 会被翻页手势抢走）；
/// 删除方向反了的 shouldBeRequiredToFailBy（它让 zoom 等翻页失败=恒失败）；
/// 模糊改 systemUltraThinMaterial 且 scrub 上限 0.45、scrim 0.15→0.06，不再糊成一团；
/// 探针 viewDidAppear 再 attach 补标资格（push 中途标记可能标到上一页）。
/// v2-1.3.7 墨海定版侧滑退出（按详细需求六条重写）：
/// 1 触发：落点左缘 24pt 内右滑才接管；落点在 shouldReceive(touchesBegan 时机) 记录，
///   不用 shouldBegin 当前位置（快速滑失效）；资格页关系统 interactivePop，单自定义 pan。
/// 2 跟手：单 p=clamp(tx/屏宽,0,1)；scale 1→0.92、圆角 0→24、右移跟手；tx 钳≥0；
///   .began 记录 baseTranslation 补偿 pan 阈值防起手跳变。
/// 3 底层：上一页 drawHierarchy 快照铺底 + UIVisualEffectView(effect:nil)，
///   UIViewPropertyAnimator scrub nil→systemMaterial，fractionComplete=p，双向真渐变模糊（半径渐变），
///   不用 alpha 淡出灰雾。
/// 4 松手：vX≤-400 无条件取消回弹（哪怕 p>0.5）；vX≥900 或 p≥0.5 退出 pop；其余回弹。
/// 5 清理：completion 看 finished；移除快照/模糊层无残留；pop 后清资格标记；
///   让位只在左缘落点动态施加，不拖慢其他位置滚动/翻页判定。
/// 6 只改本模块；版本 1.3.8。
final class ZoomPopCoordinator: NSObject, UIGestureRecognizerDelegate {
    static let edgeWidth: CGFloat = 24
    static let finishProgress: CGFloat = 0.5
    static let finishVelocity: CGFloat = 900
    static let cancelVelocity: CGFloat = -400
    static let rubber: CGFloat = 0.35
    static let scaleDrop: CGFloat = 0.08   // 1 → 0.92
    static let cornerMax: CGFloat = 24
    static let scrimMaxAlpha: CGFloat = 0.06
    /// 模糊上限：scrub 只走到 0.45，轻渐变不清糊（1.3.7 全程 systemMaterial 太重）。
    static let blurMaxFraction: CGFloat = 0.45

    private enum Keys {
        nonisolated(unsafe) static var eligible: UInt8 = 0
        nonisolated(unsafe) static var coordinator: UInt8 = 0
    }

    private enum Phase { case idle, interactive, settling }

    private weak var nav: UINavigationController?
    private var pan: UIScreenEdgePanGestureRecognizer?
    private var phase: Phase = .idle
    private var p: CGFloat = 0
    /// 落点真源：shouldReceive 记录，shouldBegin/让位判定共用。
    private var startX: CGFloat = .greatestFiniteMagnitude
    /// pan 阈值补偿：.began 时的 translation 基线。
    private var baseTranslation: CGFloat = 0
    private weak var outgoing: UIView?
    private weak var outgoingVC: UIViewController?
    private var snapshot: UIView?
    private var blurOverlay: UIVisualEffectView?
    private var scrub: UIViewPropertyAnimator?
    private var settleAnimator: UIViewPropertyAnimator?
    private var scrim: UIView?
    private var installed = false
    nonisolated(unsafe) private static var readerRecognizers: [WeakRef] = []

    private struct WeakRef { weak var value: UIGestureRecognizer? }

    // MARK: 安装与资格

    static func markEligible(_ vc: UIViewController) {
        objc_setAssociatedObject(vc, &Keys.eligible, true, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
    }

    static func clearEligible(_ vc: UIViewController?) {
        guard let vc else { return }
        objc_setAssociatedObject(vc, &Keys.eligible, nil, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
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

    /// 阅读页翻页 pan/swipe 登记口（保留接线入口；让位改由 delegate 在左缘落点动态施加，
    /// 不再全局 require(toFail:)，避免拖慢非左缘的滚动/翻页判定）。
    static func registerReaderPan(_ recognizer: UIGestureRecognizer) {
        readerRecognizers.removeAll { $0.value == nil }
        guard !readerRecognizers.contains(where: { $0.value === recognizer }) else { return }
        readerRecognizers.append(WeakRef(value: recognizer))
    }

    func install(on nav: UINavigationController) {
        guard !installed else { return }
        installed = true
        self.nav = nav
        let recognizer = UIScreenEdgePanGestureRecognizer(target: self, action: #selector(handlePan(_:)))
        recognizer.edges = .left
        recognizer.name = "ZoomPopEdgePan"
        recognizer.delegate = self
        recognizer.maximumNumberOfTouches = 1
        recognizer.cancelsTouchesInView = true
        nav.view.addGestureRecognizer(recognizer)
        pan = recognizer
        refreshSystemPop()
    }

    /// 资格页在栈顶时关系统 interactivePop（单自定义 pan 路径）。
    /// cleanup 不回调本方法、仅在有转场残留时回收——防互递归（l 版闪退根因教训）。
    func refreshSystemPop() {
        guard let nav, phase == .idle else { return }
        let eligible = nav.viewControllers.count > 1 && Self.isEligible(nav.topViewController)
        if !eligible, snapshot != nil || outgoing != nil { cleanup() }
        nav.interactivePopGestureRecognizer?.isEnabled = !eligible
    }

    // MARK: 落点记录与门控

    /// touchesBegan 时机记录落点：快速滑时 shouldBegin 的当前位置已出 24pt，不能用。
    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        guard gestureRecognizer === pan, let nav, phase == .idle else { return true }
        startX = touch.location(in: nav.view).x
        return true
    }

    func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        guard let nav, let pan, gestureRecognizer === pan, phase == .idle,
              nav.viewControllers.count > 1,
              Self.isEligible(nav.topViewController),
              startX <= Self.edgeWidth else { return false }
        let velocity = pan.velocity(in: nav.view)
        guard velocity.x > 0, abs(velocity.x) > abs(velocity.y) else { return false }
        beginTransition()
        return true
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                           shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
        false
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                           shouldBeRequiredToFailBy otherGestureRecognizer: UIGestureRecognizer) -> Bool {
        // 1.3.8：恒 false。旧版在此返回 true 语义是「zoom 须等对方失败」，
        // 翻页 pan 一成功 zoom 就被判失败——zoom 没生效的根因。
        // 让位由对方 delegate 对左缘 edge pan 的 shouldRequireFailureOf 实现。
        false
    }

    // MARK: 转场生命周期

    private func beginTransition() {
        guard let nav, nav.viewControllers.count > 1,
              let topVC = nav.topViewController, let top = topVC.view else { return }
        guard let below = nav.viewControllers[nav.viewControllers.count - 2].view else { return }
        outgoing = top
        outgoingVC = topVC
        // 只插上一页快照（全新 UIView），不碰 SwiftUI 托管视图本体。
        // 上一页 view 可能已被 UIKit 移出窗口：drawHierarchy 抓 layer 内容成图，不强制同步物化。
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
        // 真渐变模糊：effect nil 起步，scrub animator 的 fractionComplete=p 驱动半径渐变（双向）。
        let blur = UIVisualEffectView(effect: nil)
        blur.frame = snap.bounds
        blur.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        blur.isUserInteractionEnabled = false
        snap.addSubview(blur)
        blurOverlay = blur
        let scrub = UIViewPropertyAnimator(duration: 1, curve: .linear) {
            blur.effect = UIBlurEffect(style: .systemUltraThinMaterial)
        }
        scrub.pauseAnimation()
        scrub.fractionComplete = 0
        self.scrub = scrub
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
        baseTranslation = 0
        apply(progress: 0, translation: 0)
    }

    @objc private func handlePan(_ recognizer: UIPanGestureRecognizer) {
        guard let nav, phase == .interactive else { return }
        let width = max(nav.view.bounds.width, 1)
        switch recognizer.state {
        case .began:
            // 补偿 pan 识别阈值：起手 translation 已含 ~10pt slop，减基线防跳变。
            baseTranslation = recognizer.translation(in: nav.view).x
        case .changed:
            let tx = max(recognizer.translation(in: nav.view).x - baseTranslation, 0)
            p = min(max(tx / width, 0), 1)
            let rubberTx = tx <= width ? tx : width + (tx - width) * Self.rubber
            apply(progress: p, translation: rubberTx)
        case .ended, .cancelled, .failed:
            let velocity = recognizer.velocity(in: nav.view).x
            // vX≤-400 无条件取消（哪怕 p>0.5）；否则 vX≥900 或 p≥0.5 退出；其余回弹。
            let finish = recognizer.state == .ended
                && velocity > Self.cancelVelocity
                && (p >= Self.finishProgress || velocity >= Self.finishVelocity)
            settle(toFinish: finish, width: width)
        default:
            break
        }
    }

    /// 同一 p 驱动 zoom 与模糊半径：scale 1-0.08p、corner 24p、scrub fractionComplete=p。
    private func apply(progress: CGFloat, translation: CGFloat) {
        let scale = 1 - Self.scaleDrop * progress
        outgoing?.transform = CGAffineTransform(a: scale, b: 0, c: 0, d: scale,
                                                tx: translation, ty: 0)
        outgoing?.layer.cornerRadius = Self.cornerMax * progress
        scrub?.fractionComplete = min(max(progress, 0), 1) * Self.blurMaxFraction
        scrim?.alpha = Self.scrimMaxAlpha * (1 - progress)
    }

    /// 弹簧收束：scrub 交棒给 spring animator，blur effect 随半径真渐变到全模糊/nil。
    private func settle(toFinish finish: Bool, width: CGFloat) {
        phase = .settling
        scrub?.stopAnimation(false)
        scrub?.finishAnimation(at: .current)
        scrub = nil
        let target: CGFloat = finish ? 1 : 0
        let animator = UIViewPropertyAnimator(duration: 0.32, dampingRatio: 0.82) {
            self.apply(progress: target, translation: finish ? width : 0)
            self.blurOverlay?.effect = finish ? UIBlurEffect(style: .systemUltraThinMaterial) : nil
        }
        animator.addCompletion { position in
            // completion 看 finished：被打断也清理，快速退出无残留。
            guard self.settleAnimator === animator else { return }
            self.settleAnimator = nil
            if finish, position == .end {
                self.nav?.popViewController(animated: false)
                Self.clearEligible(self.outgoingVC)
            }
            self.cleanup()
            self.refreshSystemPop()
        }
        settleAnimator = animator
        animator.startAnimation()
    }

    private func cleanup() {
        let animator = settleAnimator
        settleAnimator = nil
        animator?.stopAnimation(true)
        scrub?.stopAnimation(true)
        scrub = nil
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
        outgoingVC = nil
        p = 0
        startX = .greatestFiniteMagnitude
        baseTranslation = 0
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
            attach()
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
                    // 资格标在导航栈顶层托管 VC（标探针子 VC 会恒不合格，l 版教训）。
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
    /// 1.3.7 定版：左缘 24pt 落点记录、scale 1→0.92、corner 24、scrub 真渐变模糊、
    /// vX≤-400 无条件取消、vX≥900||p≥0.5 退出、spring 0.32/0.82、finished 清理+清资格。
    func interactiveZoomPopEligible() -> some View {
        background(ZoomPopProbe().allowsHitTesting(false))
    }
}