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

    final class Probe: UIViewController, UIGestureRecognizerDelegate {
        private var disabledGestures: [UIGestureRecognizer] = []
        private var timer: Timer?
        private var logFrames = 0

        override func viewDidAppear(_ animated: Bool) {
            super.viewDidAppear(animated)
            applyLimit(logFrame: true)
            timer?.invalidate()
            timer = Timer.scheduledTimer(withTimeInterval: 0.3, repeats: true) { [weak self] _ in
                self?.applyLimit()
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                self?.applyLimit(logFrame: true)
            }
            NotificationCenter.default.addObserver(
                self, selector: #selector(chapterChanged),
                name: .mohaiChapterChanged, object: nil)
            NotificationCenter.default.addObserver(
                self, selector: #selector(pageChanged),
                name: .mohaiPageChanged, object: nil)
        }

        override func viewDidLayoutSubviews() {
            super.viewDidLayoutSubviews()
            applyLimit()
        }

        override func viewWillDisappear(_ animated: Bool) {
            super.viewWillDisappear(animated)
            timer?.invalidate(); timer = nil
            NotificationCenter.default.removeObserver(self)
            restoreGestures()
        }

        @objc private func chapterChanged() { applyLimit(logFrame: true) }
        @objc private func pageChanged() { /* v2.7 翻页不跑手势树检查，降单击/手拖延迟；定时器兜底 */ }

        func applyLimit(logFrame: Bool = false) {
            guard let nav = navigationController, isViewLoaded, view.window != nil else { return }
            if logFrame { logGestureTree(nav: nav) }
            // v3.1 阅读页偶发下滑退出：zoom pan 不只挂 nav.view，
            // 还可能挂转场容器/顶层 VC view 本身。扫 nav.view +
            // 全部直接子视图自身的手势（不深入子孙，PVC/滚动 pan 不受影响），
            // 非 interactivePop 的 pan 一律禁用+delegate 限左边缘。
            var hosts: [UIView] = [nav.view]
            hosts.append(contentsOf: nav.view.subviews)
            if let top = nav.topViewController?.view,
               !hosts.contains(where: { $0 === top }) { hosts.append(top) }
            for gesture in hosts.flatMap({ $0.gestureRecognizers ?? [] })
            where gesture is UIPanGestureRecognizer
                && gesture !== nav.interactivePopGestureRecognizer {
                // v2.3 竞态双保险：除禁用外再挂 delegate 限 x<24，
                // 系统在两次定时检查间重新启用 zoom pan 时，
                // 非边缘右滑仍被 shouldReceive 挡下，不误退出。
                if gesture.delegate !== self { gesture.delegate = self }
                if gesture.isEnabled {
                    gesture.isEnabled = false
                    if !disabledGestures.contains(where: { $0 === gesture }) {
                        disabledGestures.append(gesture)
                    }
                    readerLog("navGestureDisabled=" + String(describing: type(of: gesture)))
                }
            }
            if let pop = nav.interactivePopGestureRecognizer {
                pop.isEnabled = true
                let delegate = PopDelegate.forNav(nav)
                if pop.delegate !== delegate { pop.delegate = delegate }
            }
        }

        private func logGestureTree(nav: UINavigationController) {
            logFrames += 1
            var entries: [String] = []
            func collect(_ v: UIView, depth: Int) {
                for g in v.gestureRecognizers ?? [] {
                    entries.append("\(String(describing: type(of: g)))@\(String(describing: type(of: v))):\(g.isEnabled)")
                }
                guard depth < 2 else { return }
                for sub in v.subviews { collect(sub, depth: depth + 1) }
            }
            collect(nav.view, depth: 0)
            readerLog("navGestureTree[\(logFrames)]=" + entries.joined(separator: ","))
        }

        func gestureRecognizer(_ g: UIGestureRecognizer,
                               shouldReceive touch: UITouch) -> Bool {
            guard let view = g.view else { return false }
            return touch.location(in: view).x < 24
        }
        func gestureRecognizerShouldBegin(_ g: UIGestureRecognizer) -> Bool {
            guard let view = g.view else { return false }
            // v3.1 下滑绝不退出：只许左边缘横向右滑
            if let pan = g as? UIPanGestureRecognizer {
                let v = pan.velocity(in: view)
                if abs(v.y) > abs(v.x) { return false }
            }
            return g.location(in: view).x < 24
        }

        private func restoreGestures() {
            for gesture in disabledGestures {
                gesture.isEnabled = true
                if gesture.delegate === self { gesture.delegate = nil }
            }
            disabledGestures.removeAll()
        }
    }
}
