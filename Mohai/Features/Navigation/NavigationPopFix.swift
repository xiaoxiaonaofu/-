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
        (nav?.viewControllers.count ?? 0) > 1
    }
    func gestureRecognizer(_ g: UIGestureRecognizer,
                           shouldReceive touch: UITouch) -> Bool {
        guard let view = g.view else { return false }
        return touch.location(in: view).x < 24
    }
}

struct NavigationPopFix: UIViewControllerRepresentable {
    func makeUIViewController(context: Context) -> UIViewController { Probe() }
    func updateUIViewController(_ vc: UIViewController, context: Context) {}

    final class Probe: UIViewController {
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
struct ZoomEdgeOnlyLimiter: UIViewControllerRepresentable {
    func makeUIViewController(context: Context) -> UIViewController { Probe() }
    func updateUIViewController(_ vc: UIViewController, context: Context) {}

    final class Probe: UIViewController {
        private var disabledGestures: [UIGestureRecognizer] = []

        override func viewDidAppear(_ animated: Bool) {
            super.viewDidAppear(animated)
            applyLimit()
        }

        override func viewWillDisappear(_ animated: Bool) {
            super.viewWillDisappear(animated)
            restoreGestures()
        }

        private func applyLimit() {
            guard let nav = navigationController else { return }
            let all = nav.view.gestureRecognizers ?? []
            // F-7 取证：打印 nav.view 全部手势类名与禁用项到 reader.log
            readerLog("navGestures=" + all.map {
                String(describing: type(of: $0))
            }.joined(separator: ","))
            for gesture in all
            where gesture is UIPanGestureRecognizer
                && !(gesture is UIScreenEdgePanGestureRecognizer)
                && gesture !== nav.interactivePopGestureRecognizer {
                if gesture.isEnabled {
                    gesture.isEnabled = false
                    disabledGestures.append(gesture)
                    readerLog("navGestureDisabled="
                        + String(describing: type(of: gesture)))
                }
            }
            nav.interactivePopGestureRecognizer?.isEnabled = true
        }

        private func restoreGestures() {
            for gesture in disabledGestures { gesture.isEnabled = true }
            disabledGestures.removeAll()
        }
    }
}
