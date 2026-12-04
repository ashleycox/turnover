// SPDX-License-Identifier: GPL-3.0-or-later
import CoreGraphics
import TurnOverCore

func liveScreenClassicSelectorTests() {
    test("live screen classic selectors: arrow, outline and expanded highlight use the captured scale") {
        let frame = CGRect(x: -20, y: 45, width: 330, height: 225)
        let field = CGRect(x: 70, y: 75, width: 170, height: 21)
        let arrow = CGRect(x: 229, y: 84, width: 7, height: 4)
        let highlight = CGRect(x: 71, y: 110, width: 155, height: 13)
        for scale: CGFloat in [1, 2] {
            func render(arrowVisible: Bool, open: Bool) -> CGImage? {
                guard let context = CGContext(data: nil, width: Int(frame.width * scale), height: Int(frame.height * scale),
                                              bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
                context.translateBy(x: -frame.minX * scale, y: frame.maxY * scale)
                context.scaleBy(x: scale, y: -scale)
                func fill(_ rect: CGRect, gray: CGFloat) {
                    context.setFillColor(gray: gray, alpha: 1)
                    context.fill(rect)
                }
                fill(frame, gray: 0.94)
                fill(field, gray: 0.87)
                fill(field.insetBy(dx: 1, dy: 1), gray: 1)
                fill(CGRect(x: 225, y: 77, width: 1, height: 17), gray: 0.78)
                fill(CGRect(x: 226, y: 77, width: 13, height: 17), gray: 0.95)
                if arrowVisible {
                    for offset in 0..<4 {
                        fill(CGRect(x: 229 + offset, y: 84 + offset, width: 7 - 2 * offset, height: 1), gray: 0.34)
                    }
                }
                if open {
                    fill(CGRect(x: 70, y: 96, width: 170, height: 72), gray: 0)
                    fill(CGRect(x: 71, y: 97, width: 168, height: 70), gray: 1)
                    fill(highlight, gray: 0.29)
                    fill(CGRect(x: 226, y: 97, width: 1, height: 70), gray: 0.58)
                    fill(CGRect(x: 227, y: 97, width: 12, height: 70), gray: 0.93)
                }
                return context.makeImage()
            }
            guard let closed = render(arrowVisible: true, open: false), let withoutArrow = render(arrowVisible: false, open: false),
                  let open = render(arrowVisible: true, open: true) else { return check(false, "render selector evidence") }
            let result = LiveScreenClassicSelectors.geometry(in: closed, frame: frame, arrows: [arrow], opener: field)
            expect(result.selectors.map(\.bounds), [field])
            check(result.selectors.first?.hitRect.contains(CGPoint(x: arrow.midX, y: arrow.midY)) == true,
                  "click target contains the visible arrow")
            check(result.selectors.first?.valueBounds.maxX ?? .infinity < arrow.minX, "value crop excludes the arrow")
            expect(result.selectors.first?.isFocused, nil)
            expect(result.panel?.bounds, nil)
            let plain = LiveScreenClassicSelectors.geometry(in: withoutArrow, frame: frame, arrows: [arrow])
            check(plain.selectors.isEmpty, "an outlined text field does not become a popup")

            let expanded = LiveScreenClassicSelectors.geometry(in: open, frame: frame, arrows: [], opener: field).panel
            expect(expanded?.bounds, CGRect(x: 70, y: 96, width: 170, height: 72))
            expect(expanded?.selectedBounds, highlight)
            check(expanded?.contentBounds.maxX == highlight.maxX, "list content excludes the scrollbar")
        }
    }
}
