import SwiftUI
import UIKit
import ObjectiveC

/// 系统右滑返回可用，但根页面不响应（不会把栈 pop 空）。
/// B38：每个 UINavigationController 一个 PopDelegate，用关联对象
/// 挂在 nav 上保活（gesture.delegate 是 weak）。旧版全局单例
/// shared.nav 被最后出现的 tab 覆盖，其他 tab 的根页面判断
/// 用的就是别人的栈深。
final class PopDelegate: NSObject, UIGestureRecognizerDelegate {
    weak var nav: UINavigationController?
    private var lastTouchX: CGFloat = .greatestFiniteMagnitude

    private nonisolated(unsafe) static var associationKey: UInt8 = 0

    /// 取（或建）该 nav 专属的 delegate。
    static func forNav(_ nav: UINavigationController) -> PopDelegate {
        if let existing = objc_getAssociatedObject(
            nav, &associationKey) as? PopDelegate {
            existing.nav = nav
            return existing
        }
        let delegate = PopDelegate()
        delegate.nav = nav
        objc_setAssociatedObject(nav, &associationKey, delegate,
                                 .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        return delegate
    }

    func gestureRecognizerShouldBegin(_ g: UIGestureRecognizer) -> Bool {
        // v2.3 双保险：shouldReceive 已限 x<24，shouldBegin 再验触摸起点，
        // 防 delegate 被系统换掉/竞态时非边缘右滑误退出阅读。
        (nav?.viewControllers.count ?? 0) > 1 && lastTouchX < 24
    }
    func gestureRecognizer(_ g: UIGestureRecognizer,
                           shouldReceive touch: UITouch) -> Bool {
        guard let view = g.view else { return false }
        lastTouchX = touch.location(in: view).x
        return lastTouchX < 24
    }
}

struct NavigationPopFix: UIViewControllerRepresentable {
    func makeUIViewController(context: Context) -> UIViewController { Probe() }
    func updateUIViewController(_ vc: UIViewController, context: Context) {}

    final class Probe: UIViewController, UIGestureRecognizerDelegate {
        override func didMove(toParent parent: UIViewController?) {
            super.didMove(toParent: parent); apply()
        }
        override func viewDidAppear(_ animated: Bool) {
            super.viewDidAppear(animated); apply()
        }
        private func apply() {
            guard let nav = navigationController,
                  let gesture = nav.interactivePopGestureRecognizer
            else { return }
            gesture.isEnabled = true
            let delegate = PopDelegate.forNav(nav)
            if gesture.delegate !== delegate {
                gesture.delegate = delegate
            }
        }
        deinit {
            // 只清自己 nav 的 delegate，不动其他 tab 的
            if let nav = navigationController,
               let gesture = nav.interactivePopGestureRecognizer,
               gesture.delegate === PopDelegate.forNav(nav) {
                gesture.delegate = nil
            }
        }
    }
}

/// A-2 zoom 转场交互手势限制器：zoom 的全屏 pan 返回手势挂在
/// navigationController.view 上，会绕过 PopDelegate 的 x<24。
/// 阅读页出现时禁用 nav.view 上「是 UIPan 但不是 ScreenEdgePan」
/// 的手势，只保留 interactivePopGestureRecognizer（左边缘 24pt）；
/// 离开时恢复，详情页全屏右滑返回不受影响。
extension Notification.Name {
    static let mohaiChapterChanged = Notification.Name("mohaiChapterChanged")
    static let mohaiPageChanged = Notification.Name("mohaiPageChanged")
}

struct ZoomEdgeOnlyLimiter: UIViewControllerRepresentable {
    func makeUIViewController(context: Context) -> UIViewController { Probe() }
    func updateUIViewController(_ vc: UIViewController, context: Context) {
        (vc as? Probe)?.applyLimit()
    }
    /// v3.3 重做：单驱动。旧版 interactivePop + zoom pan 双手势
    /// 同时启用抢手势=时好时坏，0.3s定时器反复改delegate、
    /// viewWillDisappear清delegate更乱。现：只留zoom pan一个
    /// 驱动（跟手缩放），pop禁用；找不到zoom pan才启用pop兜底。
    /// delegate常驻不清除、不定时。
    final class Probe: UIViewController, UIGestureRecognizerDelegate {
        private var touchStartX: CGFloat = .greatestFiniteMagnitude
        override func viewDidAppear(_ animated: Bool) {
            super.viewDidAppear(animated); applyLimit()
        }
        override func viewDidLayoutSubviews() {
            super.viewDidLayoutSubviews(); applyLimit()
        }
        func applyLimit() {
            guard let nav = navigationController, isViewLoaded,
                  view.window != nil,
                  nav.topViewController === parent ?? self
                      || nav.viewControllers.count > 1 else { return }
            var hosts: [UIView] = [nav.view]
            hosts.append(contentsOf: nav.view.subviews)
            let pans = hosts.flatMap { $0.gestureRecognizers ?? [] }
                .filter { $0 is UIPanGestureRecognizer
                    && !($0 is UIScreenEdgePanGestureRecognizer)
                    && $0 !== nav.interactivePopGestureRecognizer }
            for g in pans {
                if g.delegate !== self { g.delegate = self }
                if !g.isEnabled { g.isEnabled = true }
            }
            if let pop = nav.interactivePopGestureRecognizer {
                if pans.isEmpty {
                    pop.isEnabled = true
                    let d = PopDelegate.forNav(nav)
                    if pop.delegate !== d { pop.delegate = d }
                } else {
                    pop.isEnabled = false  // 单驱动，防抢手势
                }
            }
        }
        func gestureRecognizer(_ g: UIGestureRecognizer,
                               shouldReceive touch: UITouch) -> Bool {
            guard let view = g.view else { return false }
            touchStartX = touch.location(in: view).x
            return touchStartX < 24
        }
        func gestureRecognizerShouldBegin(_ g: UIGestureRecognizer) -> Bool {
            guard let view = g.view, touchStartX < 24 else { return false }
            if let pan = g as? UIPanGestureRecognizer {
                let t = pan.translation(in: view)
                if abs(t.y) > abs(t.x) || t.x <= 0 { return false }
            }
            return true
        }
        func gestureRecognizer(_ g: UIGestureRecognizer,
            shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool { false }
    }
}
