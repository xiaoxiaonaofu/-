import SwiftUI
import UIKit

/// v2.7 覆盖 / 平移 / 淡入翻页驱动（与仿真同一套逻辑）：
/// - 单击三区与手拖走同一 commit 通道，效果只由 mode 决定，不串模式；
/// - 手拖全程跟手（transform/alpha 直写，无隐式动画），松手按位移/速度
///   决定落页或回弹；动画中连点合并净 delta，落页后单次直达；
/// - 边界手拖/单击走 onEdgeTap 跨章，新章页以同模式动画入场；
/// - 菜单打开 gesturesEnabled=false 时 pan+tap 全禁（设置隔离）。
struct PagedPageView: UIViewControllerRepresentable {
    let pages: [NSAttributedString]
    @Binding var pageIndex: Int
    let chapterIndex: Int
    let pagesChapterIndex: Int
    @Binding var crossDirection: Int
    let contentRevision: Int
    let mode: String   // cover / slide / fade
    let background: Color
    var foreground: Color = .primary
    let insets: EdgeInsets
    var onEdgeTap: ((Int) -> Void)?
    var onSelection: ((ReaderSelectionAction, String) -> Void)?
    var onMeasure: ((CGSize) -> Void)?
    var gesturesEnabled: Bool = true

    func makeCoordinator() -> Coordinator { Coordinator(owner: self) }

    func makeUIViewController(context: Context) -> UIViewController {
        let vc = UIViewController()
        vc.view.backgroundColor = UIColor(background)
        vc.view.clipsToBounds = true
        let pan = UIPanGestureRecognizer(
            target: context.coordinator,
            action: #selector(Coordinator.handlePan(_:)))
        pan.cancelsTouchesInView = false
        pan.delegate = context.coordinator
        pan.isEnabled = gesturesEnabled
        let tap = UITapGestureRecognizer(
            target: context.coordinator,
            action: #selector(Coordinator.handleTap(_:)))
        tap.cancelsTouchesInView = false
        tap.delegate = context.coordinator
        tap.isEnabled = gesturesEnabled
        vc.view.addGestureRecognizer(pan)
        vc.view.addGestureRecognizer(tap)
        context.coordinator.container = vc
        context.coordinator.panRecognizer = pan
        context.coordinator.tapRecognizer = tap
        context.coordinator.reset(to: pageIndex)
        if crossDirection != 0 {
            let binding = $crossDirection
            Task { @MainActor in binding.wrappedValue = 0 }
        }
        return vc
    }

    func updateUIViewController(_ vc: UIViewController, context: Context) {
        let c = context.coordinator
        c.owner = self
        vc.view.backgroundColor = UIColor(background)
        c.panRecognizer?.isEnabled = gesturesEnabled
        c.tapRecognizer?.isEnabled = gesturesEnabled
        c.sync()
    }

    final class PageHost: UIHostingController<ReaderPageView> {
        var index: Int = 0
    }

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        var owner: PagedPageView
        weak var container: UIViewController?
        var panRecognizer: UIPanGestureRecognizer?
        var tapRecognizer: UITapGestureRecognizer?
        private var current: PageHost?
        private var neighbor: PageHost?
        private var currentIndex = 0
        private var signature = ""
        private var animating = false
        private var dragging = false
        private var dragDirection = 0
        private var burstNetDelta = 0
        private var hostCache: [Int: PageHost] = [:]
        private let mountedAt = Date.now
        private var crossTriggered = false

        init(owner: PagedPageView) { self.owner = owner }

        private var bounds: CGRect { container?.view.bounds ?? .zero }
        private func makeSignature() -> String {
            "\(owner.chapterIndex)|\(owner.contentRevision)|\(owner.pages.count)|\(owner.mode)"
        }

        private func pageText(_ index: Int) -> NSAttributedString {
            let raw0 = owner.pages[index]
            let raw: NSAttributedString
            if raw0.length > 0,
               raw0.attribute(.foregroundColor, at: 0, effectiveRange: nil) == nil {
                let m = NSMutableAttributedString(attributedString: raw0)
                m.addAttribute(.foregroundColor, value: UIColor(owner.foreground),
                               range: NSRange(location: 0, length: raw0.length))
                raw = m
            } else { raw = raw0 }
            guard index > 0, raw.length > 0 else { return raw }
            let m = NSMutableAttributedString(attributedString: raw)
            let ns = raw.string as NSString
            var firstPara = ns.paragraphRange(for: NSRange(location: 0, length: 0))
            if firstPara.length == 0 {
                firstPara = NSRange(location: 0, length: min(1, raw.length))
            }
            m.enumerateAttribute(.paragraphStyle, in: firstPara) { value, range, _ in
                guard let style = value as? NSParagraphStyle,
                      let copy = style.mutableCopy() as? NSMutableParagraphStyle
                else { return }
                copy.firstLineHeadIndent = 0
                copy.paragraphSpacingBefore = 0
                m.addAttribute(.paragraphStyle, value: copy, range: range)
            }
            return m
        }

        private func host(_ index: Int) -> PageHost? {
            guard owner.pages.indices.contains(index) else { return nil }
            if let cached = hostCache[index] { return cached }
            let view = ReaderPageView(
                attributedText: pageText(index),
                background: owner.background,
                onSelection: owner.onSelection,
                onEdgeTap: nil,
                onMeasure: owner.onMeasure,
                contentInsets: owner.insets,
                revision: owner.contentRevision ^ index,
                isPrimary: index == owner.pageIndex)
            let h = PageHost(rootView: view)
            h.index = index
            h.view.backgroundColor = UIColor(owner.background)
            h.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            h.view.insetsLayoutMarginsFromSafeArea = false
            h.view.alpha = 1
            h.view.tintAdjustmentMode = .normal
            h.view.frame = bounds
            hostCache[index] = h
            for key in hostCache.keys where abs(key - index) > 2 {
                hostCache.removeValue(forKey: key)
            }
            return h
        }

        private func attach(_ h: PageHost) {
            guard let container else { return }
            if h.parent !== container {
                container.addChild(h)
                container.view.addSubview(h.view)
                h.didMove(toParent: container)
            }
            h.view.frame = bounds
        }

        private func detach(_ h: PageHost?) {
            guard let h, h !== current else { return }
            h.willMove(toParent: nil)
            h.view.removeFromSuperview()
            h.removeFromParent()
            h.view.transform = .identity
            h.view.alpha = 1
            h.view.layer.shadowOpacity = 0
        }

        func reset(to index: Int) {
            guard let h = host(index) else { return }
            detach(neighbor); neighbor = nil
            if let old = current, old !== h {
                old.willMove(toParent: nil)
                old.view.removeFromSuperview()
                old.removeFromParent()
            }
            current = h
            currentIndex = index
            signature = makeSignature()
            animating = false; dragging = false; burstNetDelta = 0
            attach(h)
            h.view.transform = .identity
            h.view.alpha = 1
            container?.view.bringSubviewToFront(h.view)
            prewarm()
        }

        private func prewarm() {
            // 落页后预热邻页 hosting，下一次单击/手拖零创建延迟
            DispatchQueue.main.async { [weak self] in
                guard let self, !self.animating, !self.dragging else { return }
                _ = self.host(self.currentIndex + 1)
                _ = self.host(self.currentIndex - 1)
            }
        }

        func sync() {
            guard !owner.pages.isEmpty, container != nil else { return }
            if owner.crossDirection != 0,
               owner.pagesChapterIndex != owner.chapterIndex { return }
            let target = min(max(0, owner.pageIndex), owner.pages.count - 1)
            if makeSignature() != signature {
                if animating || dragging { return }
                if owner.crossDirection != 0,
                   owner.pagesChapterIndex == owner.chapterIndex,
                   current != nil,
                   Date.now.timeIntervalSince(mountedAt) >= 0.45 {
                    hostCache.removeAll()
                    signature = makeSignature()
                    animateCommit(to: target,
                                  direction: owner.crossDirection) {
                        self.owner.crossDirection = 0
                    }
                } else {
                    hostCache.removeAll()
                    reset(to: target)
                    if owner.crossDirection != 0 { owner.crossDirection = 0 }
                }
                return
            }
            guard target != currentIndex, !animating, !dragging else { return }
            if !owner.gesturesEnabled
                || Date.now.timeIntervalSince(mountedAt) < 0.45 {
                reset(to: target); return
            }
            animateCommit(to: target,
                          direction: target > currentIndex ? 1 : -1)
        }

        /// 布局一帧：progress 0=当前页，1=邻页完全落定。
        private func layout(progress: CGFloat, direction: Int) {
            guard let current, let neighbor else { return }
            let w = bounds.width
            let p = min(1, max(0, progress))
            switch owner.mode {
            case "slide":
                // 平移：两页同速同向一起移动
                current.view.transform = CGAffineTransform(
                    translationX: -CGFloat(direction) * w * p, y: 0)
                neighbor.view.transform = CGAffineTransform(
                    translationX: CGFloat(direction) * w * (1 - p), y: 0)
                container?.view.bringSubviewToFront(neighbor.view)
            case "fade":
                // 淡入：邻页渐显、当前页渐隐，无位移
                current.view.transform = .identity
                neighbor.view.transform = .identity
                neighbor.view.alpha = p
                current.view.alpha = 1 - p * 0.85
                container?.view.bringSubviewToFront(neighbor.view)
            default:
                // 覆盖：前进邻页从右盖入、当前页不动；
                // 后退当前页右滑露出底下上一页
                if direction > 0 {
                    current.view.transform = .identity
                    neighbor.view.transform = CGAffineTransform(
                        translationX: w * (1 - p), y: 0)
                    neighbor.view.layer.shadowColor = UIColor.black.cgColor
                    neighbor.view.layer.shadowOpacity = 0.18
                    neighbor.view.layer.shadowRadius = 12
                    neighbor.view.layer.shadowOffset = CGSize(width: -4, height: 0)
                    container?.view.bringSubviewToFront(neighbor.view)
                } else {
                    neighbor.view.transform = .identity
                    current.view.transform = CGAffineTransform(
                        translationX: w * p, y: 0)
                    current.view.layer.shadowColor = UIColor.black.cgColor
                    current.view.layer.shadowOpacity = 0.18
                    current.view.layer.shadowRadius = 12
                    current.view.layer.shadowOffset = CGSize(width: -4, height: 0)
                    container?.view.bringSubviewToFront(current.view)
                }
            }
        }

        private func animateCommit(to target: Int, direction: Int,
                                   done: (() -> Void)? = nil) {
            guard let next = host(target), next !== current else {
                reset(to: target); done?(); return
            }
            neighbor = next
            attach(next)
            next.view.alpha = owner.mode == "fade" ? 0 : 1
            layout(progress: 0, direction: direction)
            animating = true
            let duration = owner.mode == "fade" ? 0.28 : 0.30
            UIView.animate(withDuration: duration, delay: 0,
                           options: [.curveEaseOut, .allowUserInteraction]) {
                self.layout(progress: 1, direction: direction)
            } completion: { [weak self] _ in
                guard let self else { return }
                self.finishCommit(to: target)
                done?()
            }
        }

        private func finishCommit(to target: Int) {
            let old = current
            current = neighbor
            neighbor = nil
            currentIndex = target
            animating = false
            current?.view.transform = .identity
            current?.view.alpha = 1
            current?.view.layer.shadowOpacity = 0
            if let old, old !== current {
                old.willMove(toParent: nil)
                old.view.removeFromSuperview()
                old.removeFromParent()
                old.view.transform = .identity
                old.view.alpha = 1
                old.view.layer.shadowOpacity = 0
            }
            if owner.pageIndex != target, burstNetDelta == 0 {
                owner.pageIndex = target
            }
            prewarm()
            drainBurst()
        }

        private func drainBurst() {
            guard burstNetDelta != 0, !animating else { return }
            let net = burstNetDelta; burstNetDelta = 0
            let target = currentIndex + net
            if owner.pages.indices.contains(target) {
                if target != currentIndex {
                    owner.pageIndex = target
                    animateCommit(to: target,
                                  direction: net > 0 ? 1 : -1)
                }
            } else if currentIndex == (net > 0 ? owner.pages.count - 1 : 0) {
                owner.onEdgeTap?(net > 0 ? 1 : -1)
            } else {
                burstNetDelta = net > 0 ? 1 : -1
                let boundary = net > 0 ? owner.pages.count - 1 : 0
                owner.pageIndex = boundary
                animateCommit(to: boundary,
                              direction: net > 0 ? 1 : -1)
            }
        }

        private func rollback(direction: Int) {
            animating = true
            UIView.animate(withDuration: 0.22, delay: 0,
                           options: [.curveEaseOut, .allowUserInteraction]) {
                self.layout(progress: 0, direction: direction)
            } completion: { [weak self] _ in
                guard let self else { return }
                self.detach(self.neighbor); self.neighbor = nil
                self.current?.view.transform = .identity
                self.current?.view.alpha = 1
                self.current?.view.layer.shadowOpacity = 0
                self.animating = false
                self.drainBurst()
            }
        }

        @objc func handleTap(_ g: UITapGestureRecognizer) {
            guard let view = g.view,
                  Date.now.timeIntervalSince(mountedAt) >= 0.45 else { return }
            if owner.crossDirection != 0,
               owner.pagesChapterIndex != owner.chapterIndex { return }
            let loc = g.location(in: view)
            if loc.x < 24 { return }
            let third = view.bounds.width / 3
            let delta = loc.x < third ? -1 : (loc.x > third * 2 ? 1 : 0)
            guard delta != 0 else {
                if !animating { owner.onEdgeTap?(0) }
                return
            }
            if animating || dragging {
                burstNetDelta = min(12, max(-12, burstNetDelta + delta))
                return
            }
            owner.onEdgeTap?(delta)
        }

        @objc func handlePan(_ g: UIPanGestureRecognizer) {
            guard let view = g.view, bounds.width > 0 else { return }
            if owner.crossDirection != 0,
               owner.pagesChapterIndex != owner.chapterIndex { return }
            let t = g.translation(in: view)
            switch g.state {
            case .began:
                crossTriggered = false
                dragging = false; dragDirection = 0
            case .changed:
                if animating { return }
                if !dragging {
                    guard abs(t.x) > 8, abs(t.x) > abs(t.y) else { return }
                    let dir = t.x < 0 ? 1 : -1
                    // 左边缘 24pt 起手留给系统返回，不抢
                    if dir < 0, g.location(in: view).x - t.x < 24 { return }
                    dragDirection = dir
                    let target = currentIndex + dir
                    if owner.pages.indices.contains(target),
                       let next = host(target) {
                        neighbor = next
                        attach(next)
                        next.view.alpha = owner.mode == "fade" ? 0 : 1
                        dragging = true
                    } else {
                        // 边界手拖跨章：拖过 56pt 触发一次跨章动画
                        if abs(t.x) > 56, !crossTriggered {
                            crossTriggered = true
                            owner.onEdgeTap?(dir)
                        }
                        return
                    }
                }
                let progress = -CGFloat(dragDirection) * t.x / bounds.width
                if progress < -0.02 {
                    // 反向拖回过头：回弹收尾，不串方向
                    dragging = false
                    rollback(direction: dragDirection)
                    return
                }
                layout(progress: progress, direction: dragDirection)
            case .ended, .cancelled, .failed:
                guard dragging else { return }
                dragging = false
                let velocity = g.velocity(in: view).x
                let progress = -CGFloat(dragDirection) * t.x / bounds.width
                let commit = g.state == .ended
                    && (progress > 0.22
                        || velocity * CGFloat(-dragDirection) > 320)
                if commit {
                    animating = true
                    let target = currentIndex + dragDirection
                    UIView.animate(withDuration: 0.22, delay: 0,
                                   options: [.curveEaseOut,
                                             .allowUserInteraction]) {
                        self.layout(progress: 1,
                                    direction: self.dragDirection)
                    } completion: { [weak self] _ in
                        self?.finishCommit(to: target)
                    }
                } else {
                    rollback(direction: dragDirection)
                }
            default:
                break
            }
        }

        func gestureRecognizer(
            _ g: UIGestureRecognizer,
            shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
            // 与正文长按选中共存；与祖先导航返回互斥（左边缘归系统）
            guard let gv = g.view, let ov = other.view else { return true }
            if gv === ov { return true }
            if gv.isDescendant(of: ov) { return false }
            return true
        }
    }
}
