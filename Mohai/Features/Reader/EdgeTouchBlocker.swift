import SwiftUI
import UIKit

/// 最左 24pt 触摸被吃掉：翻页手势收不到，系统导航返回手势仍能收到。
/// 本身不添加任何手势。
struct EdgeTouchBlocker: UIViewRepresentable {
    func makeUIView(context: Context) -> UIView { BlockerView() }
    func updateUIView(_ view: UIView, context: Context) {}

    final class BlockerView: UIView {
        override init(frame: CGRect) {
            super.init(frame: frame)
            backgroundColor = .clear
            isUserInteractionEnabled = true
        }
        required init?(coder: NSCoder) { fatalError("init(coder:)") }
        override func hitTest(_ point: CGPoint,
                              with event: UIEvent?) -> UIView? {
            point.x < 24 ? self : nil
        }
    }
}
