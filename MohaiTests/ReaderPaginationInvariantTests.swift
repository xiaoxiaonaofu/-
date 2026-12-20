import XCTest
import UIKit
@testable import Mohai

/// v1.4 分页不变式测试（CI macos 真 TextKit 跑，实证连续性）。
/// 任一失败即打印具体页/高度/字符区间，供定位根因，不再靠猜。
final class ReaderPaginationInvariantTests: XCTestCase {

    private var typo: ReaderTypography { ReaderTypography() }
    private var size: CGSize { CGSize(width: 350, height: 600) }
    private var body: String {
        let para = "这是一段用于分页不变式测试的中文正文，包含足够多的字符以跨越多个页面与多个段落。"
            + "我们要求每一页的结尾与下一页的开头严格衔接，不跳字、不重叠、不半行下沉。"
        return Array(repeating: para, count: 40).joined(separator: "\n")
    }

    private func full() -> NSAttributedString {
        typo.attributedText(title: "测试章", body: body,
                            foreground: .black, highlights: [])
    }

    /// 不变式1：切片字符区间首尾相接且拼接==全文（不跳字/不重叠）。
    func testSliceConcatEqualsFull() {
        let f = full()
        let slices = ReaderPaginator.slice(full: f, size: size)
        XCTAssertFalse(slices.isEmpty)
        var expect = 0
        for s in slices {
            XCTAssertEqual(s.charRange.location, expect, "页起点不衔接")
            expect = s.charRange.location + s.charRange.length
        }
        XCTAssertEqual(expect, f.length, "未铺满全文")
        let concat = slices.map {
            f.attributedSubstring(from: $0.charRange).string
        }.joined()
        XCTAssertEqual(concat, f.string, "拼接!=全文")
    }

    /// 不变式2：startY 严格铺满（下一页 startY==本页 startY+height）。
    func testSliceTilingContiguous() {
        let slices = ReaderPaginator.slice(full: full(), size: size)
        for i in 1..<slices.count {
            XCTAssertEqual(slices[i].startY,
                           slices[i - 1].startY + slices[i - 1].height,
                           accuracy: 0.5, "startY 铺断")
        }
    }

    /// 不变式3：每页内容高<=可用页高（不溢出不裁剪）。
    func testSliceFitsHeight() {
        let slices = ReaderPaginator.slice(full: full(), size: size)
        for (i, s) in slices.enumerated() {
            XCTAssertLessThanOrEqual(s.height, size.height + 0.5, "页\(i)溢出")
            XCTAssertGreaterThan(s.height, 0, "页\(i)空高")
        }
    }

    /// 不变式4（关键·实证）：真实 UITextView 偏移渲染时，
    /// [startY, startY+height) 内可见字符区间==切片 charRange（无半行/无重叠）。
    func testOffsetRenderShowsExactlySlice() {
        let f = full()
        let tv = UITextView(frame: CGRect(origin: .zero, size: size))
        tv.textContainerInset = .zero
        tv.textContainer.lineFragmentPadding = 0
        tv.isScrollEnabled = true
        tv.textContainer.size = CGSize(width: size.width,
                                       height: .greatestFiniteMagnitude)
        tv.attributedText = f
        tv.textContainer.size = CGSize(width: size.width,
                                       height: .greatestFiniteMagnitude)
        let slices = ReaderTextView.liveSlices(view: tv, h: size.height)
        XCTAssertFalse(slices.isEmpty)
        var expect = 0
        for s in slices {
            XCTAssertEqual(s.charRange.location, expect, "live页起点不衔接")
            expect = s.charRange.location + s.charRange.length
        }
        XCTAssertEqual(expect, f.length, "live切片未铺满全文")
        let layout = tv.layoutManager
        layout.ensureLayout(for: tv.textContainer)
        let all = NSRange(location: 0, length: layout.numberOfGlyphs)
        for (i, s) in slices.enumerated() {
            var visible = NSRange(location: NSNotFound, length: 0)
            layout.enumerateLineFragments(forGlyphRange: all) { _, used, _, gr, _ in
                if used.minY >= s.startY - 0.5,
                   used.maxY <= s.startY + s.height + 0.5 {
                    let cr = layout.characterRange(forGlyphRange: gr,
                                                   actualGlyphRange: nil)
                    if visible.location == NSNotFound {
                        visible = cr
                    } else {
                        visible.length = cr.location + cr.length - visible.location
                    }
                }
            }
            XCTAssertEqual(visible.location, s.charRange.location, "页\(i)可见起点偏")
            XCTAssertEqual(visible.length, s.charRange.length, "页\(i)可见长度偏(半行/重叠)")
        }
    }

    /// 不变式5：多组排版参数下不变式1/3 均成立（字号/行距/缩进扫描）。
    func testInvariantsAcrossTypography() {
        for fs in [16.0, 19.0, 24.0] as [CGFloat] {
            for ls in [1.3, 1.65, 2.0] as [CGFloat] {
                for indent in [0.0, 2.0] as [Double] {
                    let t = ReaderTypography(fontSize: fs, lineSpacing: ls,
                                             indentChars: indent)
                    let f = t.attributedText(title: "章", body: body,
                                             foreground: .black, highlights: [])
                    let slices = ReaderPaginator.slice(full: f, size: size)
                    var expect = 0
                    for s in slices {
                        XCTAssertEqual(s.charRange.location, expect)
                        XCTAssertLessThanOrEqual(s.height, size.height + 0.5)
                        expect = s.charRange.location + s.charRange.length
                    }
                    XCTAssertEqual(expect, f.length)
                }
            }
        }
    }

    /// v1.6 首帧同源不变式：measureSlices（与渲染同配置 UITextView）切出的页，
    /// 在用同配置 UITextView 偏移渲染时可见字符区间==切片（首帧不差一行）。
    @MainActor
    func testFirstFrameSlicesMatchRender() {
        let f = full()
        let slices = ReaderTextView.measureSlices(full: f, size: size)
        XCTAssertFalse(slices.isEmpty)
        for (i, s) in slices.enumerated() {
            let tv = UITextView(frame: CGRect(x: 0, y: 0, width: size.width, height: s.height))
            tv.textContainerInset = .zero
            tv.textContainer.lineFragmentPadding = 0
            tv.isScrollEnabled = true
            tv.panGestureRecognizer.isEnabled = false
            tv.showsVerticalScrollIndicator = false
            tv.bounces = false
            tv.attributedText = f
            tv.contentOffset = CGPoint(x: 0, y: s.startY)
            let layout = tv.layoutManager
            layout.ensureLayout(for: tv.textContainer)
            let all = NSRange(location: 0, length: layout.numberOfGlyphs)
            var visible = NSRange(location: NSNotFound, length: 0)
            layout.enumerateLineFragments(forGlyphRange: all) { _, used, _, gr, _ in
                if used.minY >= s.startY - 0.5,
                   used.maxY <= s.startY + s.height + 0.5 {
                    let cr = layout.characterRange(forGlyphRange: gr, actualGlyphRange: nil)
                    if visible.location == NSNotFound { visible = cr }
                    else { visible.length = cr.location + cr.length - visible.location }
                }
            }
            XCTAssertEqual(visible.location, s.charRange.location, "首帧页\(i)起点偏")
            XCTAssertEqual(visible.length, s.charRange.length, "首帧页\(i)长度偏(差一行)")
        }
    }

    /// v1.6 漂移诊断（信息性，不 fail CI）：打印独立 NSLayoutManager slice()
    /// 与 UITextView measureSlices 的每页高度/起点差，实证漂移根因量级。
    @MainActor
    func testSliceDriftDiagnostic() {
        let f = full()
        let a = ReaderPaginator.slice(full: f, size: size)
        let b = ReaderTextView.measureSlices(full: f, size: size)
        print("DRIFT pages standalone=\(a.count) uitextview=\(b.count)")
        for i in 0..<min(a.count, b.count) {
            print("DRIFT page\(i) startY \(a[i].startY)->\(b[i].startY) "
                + "h \(a[i].height)->\(b[i].height) "
                + "len \(a[i].charRange.length)->\(b[i].charRange.length)")
        }
    }
}