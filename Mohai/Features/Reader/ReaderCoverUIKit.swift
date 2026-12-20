import SwiftUI
import UIKit

/// v1.7 覆盖模式单独重构（其余模式不动）：
/// UIKit 容器直接驱动三个 hosting view 的 frame —— 跟手每帧只移动 UIView，
/// 不重算 SwiftUI body（满帧 120Hz 根因）；单击与手滑共用同一条 UIView.animate 通道。
/// 落页通过 onCommit 交给 ReaderView.turnPage；连点在容器内排队快进。
struct CoverUIKitView: UIViewControllerRepresentable {
    let pages: [NSAttributedString]
    let pageIndex: Int
    let contentRevision: Int
    let background: Color
    let insets: EdgeInsets
    let tapMode: String
    var offsetPaging: Bool = false
    var fullAttributed = NSAttributedString()
    var pageSlices: [ReaderPaginator.PageSlice] = []
    var onCommit: (Int) -> Void = { _ in }
    var onMiddleTap: () -> Void = {}
    var onSelection: ((ReaderSelectionAction, String) -> Void)? = nil
    var onMeasure: ((CGSize) -> Void)? = nil

    func makeUIViewController(context: Context) -> CoverHostController {
        let c = CoverHostController()
        c.owner = self
        return c
    }
    func updateUIViewController(_ c: CoverHostController, context: Context) {
        c.owner = self
        c.sync()
    }
}

final class CoverHostController: UIViewController {
    var owner: CoverUIKitView!
    private var cur: UIHostingController<ReaderPageView>?
    private var nxt: UIHostingController<ReaderPageView>?
    private var prv: UIHostingController<ReaderPageView>?
    private var lastRevision = Int.min
    private var lastIndex = Int.min
    private var offset: CGFloat = 0
    private var animating = false
    private var watchdog: Task<Void, Never>?
    private func armWatchdog() {
        watchdog?.cancel()
        watchdog = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            guard let self, self.animating else { return }
            self.animating = false; self.offset = 0; self.layout(offset: 0); self.drain()
        }
    }
    private var queue: [Int] = []

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .clear
        view.clipsToBounds = true
        let pan = UIPanGestureRecognizer(target: self, action: #selector(onPan(_:)))
        pan.delegate = self
        view.addGestureRecognizer(pan)
        let tap = UITapGestureRecognizer(target: self, action: #selector(onTap(_:)))
        tap.delegate = self
        view.addGestureRecognizer(tap)
        sync()
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        layout(offset: offset)
    }

    // MARK: 内容同步（不重建 UITextView：rootView 原位更新）
    func sync() {
        guard let owner else { return }
        let idx = owner.pageIndex
        if cur == nil || owner.contentRevision != lastRevision {
            lastRevision = owner.contentRevision
            rebuild(index: idx)
        } else if idx != lastIndex {
            // 外部跳页（目录/百分比/跨章落页）：无动画重排三槽
            rebuild(index: idx)
        }
        lastIndex = idx
        layout(offset: 0)
    }

    private func newHost() -> UIHostingController<ReaderPageView> {
        let h = UIHostingController(rootView: makePage(0))
        h.view.backgroundColor = .clear
        h.view.insetsLayoutMarginsFromSafeArea = false
        addChild(h)
        view.addSubview(h.view)
        h.didMove(toParent: self)
        return h
    }

    private func rebuild(index: Int) {
        if cur == nil { cur = newHost() }
        if nxt == nil { nxt = newHost() }
        if prv == nil { prv = newHost() }
        setRoot(prv, index - 1)
        setRoot(cur, index)
        setRoot(nxt, index + 1)
    }

    /// 落页后旋转三槽：旧目标页变当前页，复用 hosting/UITextView，不重建。
    private func rotate(_ delta: Int) {
        let idx = owner.pageIndex
        let dropped: UIHostingController<ReaderPageView>?
        if delta > 0 {
            let oldCur = cur
            dropped = prv
            cur = nxt
            prv = oldCur
            nxt = newHost()
        } else {
            let oldCur = cur
            dropped = nxt
            cur = prv
            nxt = oldCur
            prv = newHost()
        }
        // 移除被替换槽的旧 hosting，防子控制器/视图累积泄漏。
        dropped?.willMove(toParent: nil)
        dropped?.view.removeFromSuperview()
        dropped?.removeFromParent()
        setRoot(prv, idx - 1)
        setRoot(cur, idx)
        setRoot(nxt, idx + 1)
        lastIndex = idx
    }

    private func setRoot(_ h: UIHostingController<ReaderPageView>?, _ i: Int) {
        guard let h, let owner else { return }
        h.rootView = makePage(i)
        h.view.isHidden = !owner.pages.indices.contains(i)
    }

    private func makePage(_ i: Int) -> ReaderPageView {
        let o = owner!
        let attr = o.offsetPaging ? o.fullAttributed
            : (o.pages.indices.contains(i) ? o.pages[i] : NSAttributedString())
        return ReaderPageView(
            attributedText: attr,
            background: o.background,
            onSelection: o.onSelection,
            onEdgeTap: nil,                 // 三区 tap 由容器手势统一处理，防双触发
            onMeasure: o.onMeasure,
            contentInsets: o.insets,
            tapMode: o.tapMode,
            onPageDrag: nil,                // 跟手由容器 pan 驱动
            revision: o.contentRevision ^ i,
            isPrimary: i == o.pageIndex,
            offsetPaging: o.offsetPaging,
            pageStartY: o.pageSlices.indices.contains(i) ? o.pageSlices[i].startY : 0,
            pageHeight: o.pageSlices.indices.contains(i) ? o.pageSlices[i].height : nil,
            onSlices: nil)
    }

    // MARK: 帧布局（每帧只动 UIView.frame，满帧）
    private func layout(offset: CGFloat) {
        let b = view.bounds
        guard b.width > 0 else { return }
        cur?.view.frame = b
        nxt?.view.frame = b.offsetBy(dx: b.width + offset, dy: 0)
        prv?.view.frame = b.offsetBy(dx: offset - b.width, dy: 0)
        if offset < 0, let nxt { view.bringSubviewToFront(nxt.view) }
        else if offset > 0, let prv { view.bringSubviewToFront(prv.view) }
        else if let cur { view.bringSubviewToFront(cur.view) }
    }

    // MARK: 手势
    @objc private func onPan(_ g: UIPanGestureRecognizer) {
        guard let owner, !animating else { return }
        let w = view.bounds.width
        switch g.state {
        case .began, .changed:
            offset = max(-w, min(w, g.translation(in: view).x))
            layout(offset: offset)
        case .ended, .cancelled:
            let x = g.translation(in: view).x
            let v = g.velocity(in: view).x
            if x < -70 || (x < -20 && v < -500) { commit(1) }
            else if x > 70 || (x > 20 && v > 500) { commit(-1) }
            else { springBack() }
        default: break
        }
        _ = owner
    }

    @objc private func onTap(_ g: UITapGestureRecognizer) {
        guard let owner else { return }
        let x = g.location(in: view).x
        let w = view.bounds.width
        if x < w * 0.3 { enqueue(-1) }
        else if x > w * 0.7 { enqueue(1) }
        else { owner.onMiddleTap() }
    }

    private func enqueue(_ d: Int) {
        if animating { if queue.count < 6 { queue.append(d) } }
        else { commit(d) }
    }
    private func drain() {
        guard !animating, !queue.isEmpty else { return }
        commit(queue.removeFirst())
    }

    private func springBack() {
        animating = true; armWatchdog()
        UIView.animate(withDuration: 0.32, delay: 0, options: .curveEaseOut) {
            self.layout(offset: 0)
        } completion: { _ in
            self.offset = 0
            self.animating = false
            self.drain()
        }
    }

    /// 单击与手滑共用：目标页 UIView.animate 覆盖到 0 → onCommit 落页 → 旋转三槽。
    private func commit(_ delta: Int) {
        guard let owner else { return }
        let idx = owner.pageIndex
        guard owner.pages.indices.contains(idx + delta) else {
            owner.onCommit(delta)   // 跨章交给 ReaderView
            return
        }
        animating = true; armWatchdog()
        let incoming = delta > 0 ? nxt : prv
        let fast = !queue.isEmpty
        UIView.animate(withDuration: fast ? 0.12 : 0.32, delay: 0,
                       options: .curveEaseOut) {
            incoming?.view.frame = self.view.bounds
        } completion: { _ in
            self.animating = false
            self.offset = 0
            owner.onCommit(delta)
            self.rotate(delta)
            self.layout(offset: 0)
            self.drain()
        }
    }
}

extension CoverHostController: UIGestureRecognizerDelegate {
    func gestureRecognizerShouldBegin(_ g: UIGestureRecognizer) -> Bool { true }
    func gestureRecognizer(_ g: UIGestureRecognizer,
                           shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool { true }
}