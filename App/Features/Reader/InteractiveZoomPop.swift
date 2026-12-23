import QuartzCore
import SwiftUI
import UIKit

/// v2-1.3.11 普通侧滑退出。用户决定取消 zoom：无缩放、无渐变模糊、
/// 无压暗、无圆角，页面纯平移跟手右移露出上一页，松手判定退出或回弹。
///
/// 不直接用系统 interactivePop 的原因：系统边缘触发宽度不可配置，
/// 无法保证「仅左缘 24pt 退出、其他右滑上一页」硬规则，且阅读页
/// 翻页 pan/swipe 与系统手势竞争。沿用此前已验证能跟手的左缘
/// edge pan plumbing（资格页关系统 pop 防双驱动、翻页手势对左缘
/// edge pan 让位），只删视觉特效，行为即普通跟手侧滑退出。
///
/// 硬规则：仅左缘 24pt 内起手右滑退出；其他位置右滑不接收触摸，
/// 原样交给翻页（上一页）；可回推取消（vX≤-400 无条件取消）。
final class ZoomPopCoordinator: NSObject, UIGestureRecognizerDelegate {
    static let edgeWidth: CGFloat = 24          // 左缘触发区
    static let finishDistance: CGFloat = 120    // 拖过 120pt 退出
    static let finishVelocity: CGFloat = 800    // 甩速 >800 退出
    static let cancelVelocity: CGFloat = -400   // 回推甩速 ≤-400 无条件取消

    private enum Keys {
        nonisolated(unsafe) static var eligible: UInt8 = 0
        nonisolated(unsafe) static var coordinator: UInt8 = 0
    }

    private weak var nav: UINavigationController?
    private var edgePan: UIScreenEdgePanGestureRecognizer?
    private var dragging = false
    private var settling = false
    private weak var outgoing: UIView?
    private var backdrop: UIView?               // 纸色底板（真实下一层之下，防露白）
    private weak var belowView: UIView?         // 真实下一层 view（非快照）
    private var savedNavBackground: UIColor??   // 拖动期间导航容器底色，结束恢复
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
    /// 对左缘 edge pan 的 shouldRequireFailureOf 实现。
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

    // MARK: 跟手（普通平移，无缩放/模糊/圆角）

    @objc private func handleEdgePan(_ pan: UIScreenEdgePanGestureRecognizer) {
        guard let nav else { return }
        let width = max(nav.view.bounds.width, 1)
        switch pan.state {
        case .began:
            beginDrag()
            apply(translation: max(pan.translation(in: nav.view).x, 0))
        case .changed:
            guard dragging else { return }
            apply(translation: max(pan.translation(in: nav.view).x, 0))
        case .ended, .cancelled, .failed:
            guard dragging else { return }
            let dx = max(pan.translation(in: nav.view).x, 0)
            let vx = pan.velocity(in: nav.view).x
            // 回推取消：甩回（vX≤-400）无条件取消，哪怕已拖过阈值。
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
        belowView = below

        // 1.3.12 修白底：旧版 snapshotView(afterScreenUpdates:false) 对被盖住、
        // 未在窗口渲染的下一层取快照，大概率拿到空白/白图。改露真实下一层
        // view（与系统 interactivePop 同做法），其原背景/内容原样露出。
        // 底板+容器底色用纸色（日 #F6F1E7 / 夜 #101214，与 MohaiShelfStyle
        // paper 一致），真实层任何一帧没盖满也不露导航白底。
        let paper = UIColor { traits in
            traits.userInterfaceStyle == .dark
                ? UIColor(red: 0x10 / 255.0, green: 0x12 / 255.0, blue: 0x14 / 255.0, alpha: 1)
                : UIColor(red: 0xF6 / 255.0, green: 0xF1 / 255.0, blue: 0xE7 / 255.0, alpha: 1)
        }
        savedNavBackground = nav.view.backgroundColor
        nav.view.backgroundColor = paper

        // 1.3.15 修退出弹白页：1.3.13 把真实下一层塞进 top 所在的转场
        // 容器，pop 时 UIKit 又把它从容器搬回 nav.view，SwiftUI hosting
        // view 两次搬动触发内容重建，中间露一帧只有导航栏/Tab 的白页。
        // 改为下一层直接放 nav.view 最底层（转场容器之下）：拖动时 top
        // 在容器里平移露出它；pop 时它已在正确父视图，UIKit 不再搬动，
        // 内容不重建、无白帧。底板同放最底层、下一层之下。
        let plate = UIView(frame: nav.view.bounds)
        plate.backgroundColor = paper
        plate.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        plate.isUserInteractionEnabled = false
        nav.view.insertSubview(plate, at: 0)
        backdrop = plate

        below.transform = .identity
        below.frame = nav.view.bounds
        below.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        below.isHidden = false
        below.alpha = 1
        if below.backgroundColor == nil { below.backgroundColor = paper }
        nav.view.insertSubview(below, at: 1)
        below.setNeedsLayout()
        below.layoutIfNeeded()
        below.layer.displayIfNeeded()

        apply(translation: 0)
    }

    private func apply(translation tx: CGFloat) {
        outgoing?.transform = CGAffineTransform(translationX: tx, y: 0)
    }

    // MARK: 松手收束（飞出 0.25s easeOut / 回弹 spring 0.35/0.85）

    private func settle(finish: Bool, width: CGFloat) {
        dragging = false
        settling = true

        let animator: UIViewPropertyAnimator
        if finish {
            animator = UIViewPropertyAnimator(duration: 0.25, curve: .easeOut) {
                self.apply(translation: width)
            }
        } else {
            animator = UIViewPropertyAnimator(duration: 0.35, dampingRatio: 0.85) {
                self.apply(translation: 0)
            }
        }
        animator.addCompletion { _ in
            guard self.settleAnimator === animator else { return }
            self.settleAnimator = nil
            self.settling = false
            if finish {
                // 1.3.15：同一帧内同步收尾——先拆底板、恢复容器底色，
                // 再 pop。下一层已在 nav.view 最底层，pop 后 UIKit 原地
                // 提升它，不搬动不重建；旧版底板延后一帧拆 + 下一层被
                // 二次搬动，是白页来源。outgoing 已移出屏外，pop 后复位。
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                self.backdrop?.removeFromSuperview()
                self.backdrop = nil
                if let saved = self.savedNavBackground {
                    self.nav?.view.backgroundColor = saved
                    self.savedNavBackground = nil
                }
                if let below = self.belowView, let navView = self.nav?.view {
                    below.frame = navView.bounds
                }
                self.nav?.popViewController(animated: false)
                self.outgoing?.transform = .identity
                CATransaction.commit()
                self.outgoing = nil
                self.belowView = nil
                self.dragging = false
            } else {
                self.cleanup()
            }
            self.refreshSystemPop()
        }
        settleAnimator = animator
        animator.startAnimation()
    }

    private func cleanup() {
        // 仅回弹取消走这里：真实下一层撤回（其 VC 仍在栈中，pop 时 UIKit
        // 会重新装回），当前页 transform 复位。
        settleAnimator?.stopAnimation(true)
        settleAnimator = nil
        belowView?.removeFromSuperview()
        belowView = nil
        backdrop?.removeFromSuperview()
        backdrop = nil
        if let saved = savedNavBackground {
            nav?.view.backgroundColor = saved
            savedNavBackground = nil
        }
        outgoing?.transform = .identity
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
    /// 详情页 / 阅读页共用：标记资格并安装左缘普通侧滑退出（1.3.11 无 zoom/模糊）。
    func interactiveZoomPopEligible() -> some View {
        background(ZoomPopProbe().allowsHitTesting(false))
    }
}
