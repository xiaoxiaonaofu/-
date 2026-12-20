import SwiftUI
import UIKit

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
