import SwiftUI

/// v1.5 跟手位移单独成小 ObservableObject：只让 CoverPager/FadePager 子树每帧重绘，
/// ReaderView 不再因 offset 每帧重算整页 body（菜单/HUD/overlay 全跟着重绘=卡顿根因）。
@MainActor
final class TurnOffsetBox: ObservableObject {
    @Published var offset: CGFloat = 0
}

/// v1.1 翻页统一状态机：idle → dragging → settling → idle。
/// 手动松手与单击/音量/自动滚动走同一条 settle 通道，保证两种输入动画完全一致。
/// 引擎只决定「何时落页」，不持有 View 闭包（避免 retain cycle）：
/// 落页通过 pendingDelta 发布，ReaderView .onChange 消费后调 turnPage 并 drainNext()。
@MainActor
final class ReaderTurnEngine: ObservableObject {
    /// 覆盖/平移/淡入跟手位移（每帧只重算 pager 子树）。
    let offsetBox = TurnOffsetBox()
    /// 兼容读取（非 Published，不触发 ReaderView 重绘）。
    var offset: CGFloat { offsetBox.offset }
    /// settle/淡入/卷角进行中：锁新 drag，tap 入队。
    @Published private(set) var isTurning = false
    /// 待落页增量；ReaderView 消费后清 nil 并 drainNext()。
    @Published var pendingDelta: Int? = nil

    // 非 Published 上下文：body 内同步赋值安全，不触发额外重绘。
    var width: CGFloat = 390
    var mode: String = "cover"
    var pageIndex: Int = 0
    var pageCount: Int = 0

    private var queue: [Int] = []
    private var settleDelta: Int? = nil
    private static let curlDuration: Double = 0.5
    private static let fadeDuration: Double = 0.28
    private static let slideDuration: Double = 0.32

    /// v1.5 统一解锁 watchdog：任何 isTurning=true 都 armed，超时强制解锁，
    /// 杜绝 setBusy/interactive 取消等无 completion 路径造成的永锁卡死。
    private var unlockToken = 0
    private func armUnlock(_ d: Double) {
        unlockToken += 1
        let tok = unlockToken
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(d))
            guard let self, self.unlockToken == tok, self.isTurning else { return }
            self.settleDelta = nil
            self.isTurning = false
            var t = Transaction(); t.animation = nil
            withTransaction(t) { self.offsetBox.offset = 0 }
            self.drainNext()
        }
    }
    private func disarmUnlock() { unlockToken += 1 }

    /// v1.2 外部转场锁（仿真 PVC 动画期）：防交互期 tap 双翻。v1.5 带 watchdog。
    func setBusy(_ b: Bool) {
        isTurning = b
        if b { armUnlock(Self.curlDuration + 0.2) } else { disarmUnlock() }
    }
    func endBusy() { disarmUnlock(); isTurning = false; drainNext() }

    /// 切章/重试复位：清位移、解锁；clearQueue=false 时保留连点队列（v1.3 跨章保连点）。
    func reset(clearQueue: Bool = true) {
        if clearQueue { queue.removeAll() }
        disarmUnlock()
        settleDelta = nil
        isTurning = false
        pendingDelta = nil
        var t = Transaction(); t.animation = nil
        withTransaction(t) { offsetBox.offset = 0 }
    }

    /// 覆盖/平移/淡入跟手拖动；松手过阈值走 settle/timed（与单击同通道）。
    func drag(_ x: CGFloat, velocity: CGFloat, ended: Bool) {
        guard mode == "cover" || mode == "slide" || mode == "fade", !isTurning else { return }
        if !ended {
            var t = Transaction(); t.animation = nil
            withTransaction(t) { offsetBox.offset = x }
            return
        }
        let next = x < -70 || (x < -20 && velocity < -500)
        let prev = x > 70 || (x > 20 && velocity > 500)
        if next || prev {
            if mode == "fade" { timed(next ? 1 : -1) } else { settle(next ? 1 : -1) }
        } else {
            withAnimation(Motion.turn) { offsetBox.offset = 0 }
        }
    }

    /// 单击/音量/自动滚动统一入口。settle 期入队（≤2）顺序播放。
    func request(_ delta: Int) {
        if isTurning {
            if queue.count < 6 { queue.append(delta) }   // v1.5 连点不丢点
            return
        }
        switch mode {
        case "cover", "slide": settle(delta)
        case "fade", "curl": timed(delta)
        default: pendingDelta = delta   // scroll 等直接落页
        }
    }

    /// 落页消费后调用：播放排队中的下一次翻页。
    func drainNext() {
        guard !isTurning, !queue.isEmpty else { return }
        request(queue.removeFirst())
    }

    /// 覆盖/平移：整页滑出到 ±width → 复位 → 发布落页。松手与单击共用。
    private func settle(_ delta: Int) {
        guard pageIndex + delta >= 0, pageIndex + delta < pageCount else {
            pendingDelta = delta   // 跨章交给 ReaderView.turnPage/crossChapter
            return
        }
        isTurning = true
        settleDelta = delta
        // v1.5 连点积压快进：队列非空用短时长，单点仍慢+顺。
        let fast = !queue.isEmpty
        withAnimation(fast ? Motion.fastTurn : Motion.turn) {
            offsetBox.offset = delta > 0 ? -width : width
        } completion: { [weak self] in
            // v1.5 不用 assumeIsolated（非主线程 completion 会 trap 崩溃），
            // 改 Task 回主 actor，安全且语义等价。
            Task { @MainActor [weak self] in
                self?.finishSettle(delta)
            }
        }
        // v1.5 统一 watchdog：completion 被丢弃时超时强制落页兜底。
        armUnlock((fast ? 0.12 : Self.slideDuration) + 0.15)
    }

    private func finishSettle(_ delta: Int) {
        guard settleDelta == delta else { return }
        settleDelta = nil
        disarmUnlock()
        var t = Transaction(); t.animation = nil
        withTransaction(t) { offsetBox.offset = 0 }
        isTurning = false
        pendingDelta = delta
    }

    /// 淡入/仿真：立即发布落页（fade 由 turnPage 交叉淡入、curl 由 PVC 卷角），
    /// 时长到后解锁并播放排队。与拖拽松手同时长。
    private func timed(_ delta: Int) {
        isTurning = true
        pendingDelta = delta
        let d = mode == "fade" ? Self.fadeDuration : Self.curlDuration
        if mode == "fade" {
            withAnimation(Motion.fadeTurn) { offsetBox.offset = 0 }
        }
        armUnlock(d + 0.1)
    }
}