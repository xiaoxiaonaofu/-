import SwiftUI
import UIKit

extension Notification.Name {
    /// 交互式侧滑退出开始 / 取消回弹（供阅读页临时恢复状态栏）。
    static let edgeExitBegan =
        Notification.Name("mohai.edgeExitBegan")
    static let edgeExitCancelled =
        Notification.Name("mohai.edgeExitCancelled")
}

/// 系统右滑返回可用，但根页面不响应（不会把栈 pop 空）。
final class PopDelegate: NSObject, UIGestureRecognizerDelegate {
    static let shared = PopDelegate()
    weak var nav: UINavigationController?
    func gestureRecognizerShouldBegin(_ g: UIGestureRecognizer) -> Bool {
        (nav?.viewControllers.count ?? 0) > 1
    }
    func gestureRecognizer(_ g: UIGestureRecognizer,
                           shouldReceive touch: UITouch) -> Bool {
        guard let view = g.view else { return false }
        return touch.location(in: view).x < 32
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
        override func viewWillDisappear(_ animated: Bool) {
            super.viewWillDisappear(animated)
            // 侧滑退出拖动期间，下一层应已带状态栏：
            // 通知栈顶页临时恢复状态栏，取消回弹后再恢复隐藏。
            guard let coordinator = transitionCoordinator,
                  coordinator.isInteractive else { return }
            NotificationCenter.default.post(
                name: .edgeExitBegan, object: nil)
            coordinator.animate(alongsideTransition: nil) { context in
                if context.isCancelled {
                    NotificationCenter.default.post(
                        name: .edgeExitCancelled, object: nil)
                }
            }
        }
        private func apply() {
            guard let nav = navigationController,
                  let gesture = nav.interactivePopGestureRecognizer
            else { return }
            gesture.isEnabled = true
            if gesture.delegate !== PopDelegate.shared {
                gesture.delegate = PopDelegate.shared
            }
            PopDelegate.shared.nav = nav
        }
        deinit {
            if navigationController?.interactivePopGestureRecognizer?
                .delegate === PopDelegate.shared {
                navigationController?.interactivePopGestureRecognizer?
                    .delegate = nil
            }
        }
    }
}
