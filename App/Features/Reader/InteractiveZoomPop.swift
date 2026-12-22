import SwiftUI
import UIKit

/// v2-1 单一交互 zoom 返回模块（墨海定版参数）。
/// 单一 recognizer、单一几何真源 p、同一 p 驱动 zoom + 模糊渐变；
/// 左边缘 24pt 硬门控、只左缘退出、禁下滑；详情页与阅读页共用。
/// 不依赖 transitionCoordinator.percentComplete，不用 UIViewPropertyAnimator scrub。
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
    private var scrim: UIView?
    private var installed = false
    nonisolated(unsafe) private static var readerPans: [WeakPan] = []

    private struct WeakPan { weak var value: UIPanGestureRecognizer? }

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

    /// 阅读页把自己的翻页 pan 登记进来，左缘手势要求其让路（单路径）。
    static func registerReaderPan(_ recognizer: UIPanGestureRecognizer) {
        readerPans.removeAll { $0.value == nil }
        guard !readerPans.contains(where: { $0.value === recognizer }) else { return }
        readerPans.append(WeakPan(value: recognizer))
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

    func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        guard let nav, let pan, gestureRecognizer === pan, phase == .idle,
              nav.viewControllers.count > 1,
              Self.isEligible(nav.topViewController) else { return false }
        let location = pan.location(in: nav.view)
        let velocity = pan.velocity(in: nav.view)
        guard location.x <= Self.edgeWidth, velocity.x > 0,
              abs(velocity.x) > abs(velocity.y) else { return false }
        for weak in Self.readerPans { weak.value?.require(toFail: pan) }
        beginTransition()
        return true
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                           shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
        false
    }

    // MARK: 转场生命周期

    private func beginTransition() {
        guard let nav, nav.viewControllers.count > 1,
              let top = nav.topViewController?.view else { return }
        guard let below = nav.viewControllers[nav.viewControllers.count - 2].view else { return }
        outgoing = top
        // v2-j：只插上一页的"快照"（全新 UIView），绝不插/拔 SwiftUI 托管视图本体，
        // 避免与 NavigationStack 转场/布局冲突（g 版卡死闪退疑似根因）。
        // v2-l：afterScreenUpdates=false，不在手势期间强制同步物化下一页（g 版卡死教训）。
        let snap = below.snapshotView(afterScreenUpdates: false) ?? UIView(frame: nav.view.bounds)
        snap.frame = nav.view.bounds
        snap.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        nav.view.insertSubview(snap, belowSubview: top)
        snapshot = snap
        let blur = UIVisualEffectView(effect: UIBlurEffect(style: .systemMaterial))
        blur.frame = snap.bounds
        blur.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        blur.isUserInteractionEnabled = false
        snap.addSubview(blur)
        blurOverlay = blur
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
            let tx = recognizer.translation(in: nav.view).x
            p = min(max(tx / width, 0), 1)
            let rubberTx = tx <= width ? tx : width + (tx - width) * Self.rubber
            apply(progress: p, translation: rubberTx)
        case .ended, .cancelled, .failed:
            let velocity = recognizer.velocity(in: nav.view).x
            let finish = recognizer.state == .ended && (p >= Self.finishProgress || velocity >= Self.finishVelocity)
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
        blurOverlay?.alpha = Self.blurMaxAlpha * (1 - progress)
        scrim?.alpha = Self.scrimMaxAlpha * (1 - progress)
    }

    private func cleanup() {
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