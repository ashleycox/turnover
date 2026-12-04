// SPDX-License-Identifier: GPL-3.0-or-later
import CoreGraphics
import CoreText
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

    test("live screen selectors: an overlapping menu needs a closed enclosure and regularly spaced options") {
        let frame = CGRect(x: -20, y: 45, width: 330, height: 225)
        let opener = CGRect(x: 71, y: 86, width: 168, height: 26)
        let menu = CGRect(x: 70, y: 86, width: 170, height: 84)
        let highlight = CGRect(x: 71, y: 115, width: 168, height: 26)
        let elsewhere = menu.offsetBy(dx: 0, dy: 70)
        let font = CTFontCreateWithName("Helvetica" as CFString, 15, nil)
        for scale: CGFloat in [1, 2] {
            func render(at panel: CGRect = menu, missingSide: Bool = false, irregular: Bool = false) -> CGImage? {
                guard let context = CGContext(data: nil, width: Int(frame.width * scale), height: Int(frame.height * scale),
                                              bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
                context.translateBy(x: -frame.minX * scale, y: frame.maxY * scale)
                context.scaleBy(x: scale, y: -scale)
                context.setFillColor(gray: 0.89, alpha: 1)
                context.fill(frame)
                context.setFillColor(gray: 0.63, alpha: 1)
                context.fill(panel)
                context.setFillColor(gray: 1, alpha: 1)
                context.fill(panel.insetBy(dx: 1, dy: 1))
                if missingSide {
                    context.setFillColor(gray: 0.89, alpha: 1)
                    context.fill(CGRect(x: panel.maxX - 1, y: panel.minY + 2, width: 1, height: panel.height - 4))
                }
                let offset = panel.minY - menu.minY
                context.setFillColor(red: 0.18, green: 0.40, blue: 0.79, alpha: 1)
                context.fill(highlight.offsetBy(dx: 0, dy: offset))
                for (index, caption) in ["Small", "Medium", "Large"].enumerated() {
                    let shade: CGFloat = index == 1 ? 1 : 0
                    let string = CFAttributedStringCreate(nil, caption as CFString,
                        [kCTFontAttributeName: font, kCTForegroundColorAttributeName: CGColor(gray: shade, alpha: 1)] as CFDictionary)!
                    context.textMatrix = CGAffineTransform(scaleX: 1, y: -1)
                    context.textPosition = CGPoint(x: panel.minX + 10,
                        y: panel.minY + 21 + CGFloat(index) * 26 + (irregular && index == 1 ? 11 : 0))
                    CTLineDraw(CTLineCreateWithAttributedString(string), context)
                }
                return context.makeImage()
            }
            guard let open = render(), let clipped = render(missingSide: true), let separate = render(at: elsewhere),
                  let irregular = render(irregular: true) else { return check(false, "render overlapping menu evidence") }
            let panel = LiveScreenClassicSelectors.geometry(in: open, frame: frame, arrows: [], opener: opener).panel
            expect(panel?.bounds.integral, menu)
            expect(panel?.selectedBounds?.minY, highlight.minY)
            expect(panel?.selectedBounds?.height, highlight.height)
            check(LiveScreenClassicSelectors.overlapsOpener(menu, opener: opener), "the overlapping menu uses the direct pointer route")
            check(!LiveScreenClassicSelectors.overlapsOpener(elsewhere, opener: opener), "an attached menu preserves its classic key route")
            func options(_ image: CGImage) -> [LiveScreenObservation] {
                LiveScreenDetection.classify(lines: [], contours: [], pixels: image, frame: frame, popupAnchor: opener)
                    .filter { $0.role == .menuItem }
            }
            let items = options(open)
            expect(items.map(\.label), ["Small", "Medium", "Large"])
            expect(items.map { $0.state.isSelected }, [false, true, false])
            check(items.allSatisfy { $0.hitRect.map { menu.contains($0) } == true }, "the option hits stay inside the popup")
            check(options(clipped).isEmpty, "a partly obscured panel does not supply actions")
            check(options(separate).isEmpty, "a nearby list remains outside the popup branch")
            check(options(irregular).isEmpty, "the row highlight cannot turn uneven content into options")
        }
    }

    test("live screen selectors: an attached menu reads captions independently from icons and shortcuts") {
        let frame = CGRect(x: 0, y: 0, width: 426, height: 260)
        let opener = CGRect(x: 30, y: 26, width: 52, height: 25)
        let panel = CGRect(x: 31, y: 49, width: 300, height: 102)
        let captions = ["Undo", "Paste", "Convert", "Preferences"]
        let font = CTFontCreateWithName("Helvetica" as CFString, 14, nil)
        for scale: CGFloat in [1, 2] {
            func render(selected: Bool, missingSide: Bool = false) -> CGImage? {
                guard let context = CGContext(data: nil, width: Int(frame.width * scale), height: Int(frame.height * scale),
                                              bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
                context.translateBy(x: 0, y: frame.maxY * scale)
                context.scaleBy(x: scale, y: -scale)
                func fill(_ bounds: CGRect, gray: CGFloat) {
                    context.setFillColor(gray: gray, alpha: 1)
                    context.fill(bounds)
                }
                func draw(_ label: String, at point: CGPoint, gray: CGFloat) {
                    let string = CFAttributedStringCreate(nil, label as CFString,
                        [kCTFontAttributeName: font, kCTForegroundColorAttributeName: CGColor(gray: gray, alpha: 1)] as CFDictionary)!
                    context.textMatrix = CGAffineTransform(scaleX: 1, y: -1)
                    context.textPosition = point
                    CTLineDraw(CTLineCreateWithAttributedString(string), context)
                }
                fill(frame, gray: 0.95)
                fill(panel, gray: 0.63)
                fill(panel.insetBy(dx: 1, dy: 1), gray: 1)
                if selected {
                    context.setFillColor(red: 0.18, green: 0.40, blue: 0.79, alpha: 1)
                    context.fill(CGRect(x: 32, y: 75, width: 298, height: 25))
                }
                if missingSide {
                    fill(CGRect(x: panel.maxX - 1, y: panel.minY + 1, width: 1, height: panel.height - 2), gray: 0.95)
                }
                for (index, caption) in captions.enumerated() {
                    let row = 50 + 25 * CGFloat(index)
                    let shade: CGFloat = selected && index == 1 ? 1 : index == 0 ? 0.60 : 0.12
                    fill(CGRect(x: 38, y: row + 8, width: 11, height: 10), gray: shade)
                    draw(caption, at: CGPoint(x: 63, y: row + 17), gray: shade)
                    draw(["Ctrl+Z", "Ctrl+V", "Ctrl+E", "Ctrl+P"][index],
                         at: CGPoint(x: 254, y: row + 17), gray: shade)
                }
                return context.makeImage()
            }
            func options(_ image: CGImage, anchor: CGRect = opener) -> [LiveScreenObservation] {
                LiveScreenDetection.classify(lines: [], contours: [], pixels: image, frame: frame, popupAnchor: anchor)
                    .filter { $0.role == .menuItem }
            }
            guard let keyboard = render(selected: true), let pointer = render(selected: false),
                  let clipped = render(selected: false, missingSide: true) else {
                return check(false, "render the attached menu with separate caption and shortcut lanes")
            }
            let items = options(keyboard)
            expect(items.map(\.label), captions)
            expect(items.map { $0.state.isSelected }, [false, true, false, false])
            expect(items.filter { $0.state.isEnabled == false }.map(\.label), ["Undo"])
            check(items.first?.hitRect == nil, "the muted option has no hit region")
            check(items.dropFirst().allSatisfy { $0.hitRect.map { $0.minX > 49 && $0.maxX < 254 } == true },
                  "actions are tied to caption ink, outside the icon and shortcut lanes")
            expect(options(pointer).map(\.label), captions)
            check(options(pointer).allSatisfy { $0.state.isSelected == false }, "pointer-open menus have no fabricated selection")
            check(options(clipped).isEmpty, "missing right enclosure does not supply actions")
            check(options(pointer, anchor: opener.offsetBy(dx: 80, dy: 0)).isEmpty, "a nearby opener cannot claim another menu")
        }
    }
}
