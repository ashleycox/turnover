// SPDX-License-Identifier: GPL-3.0-or-later
import CoreGraphics
import TurnOverCore

func liveScreenLinearControlTests() {
    let frame = CGRect(x: -120, y: 47, width: 440, height: 260)
    func rect(_ x: CGFloat, _ y: CGFloat, _ width: CGFloat, _ height: CGFloat) -> CGRect {
        CGRect(x: frame.minX + x, y: frame.minY + y, width: width, height: height)
    }
    func paint(_ content: (CGContext) -> Void) -> CGImage? {
        guard let context = CGContext(data: nil, width: Int(frame.width), height: Int(frame.height),
                                      bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        context.translateBy(x: -frame.minX, y: frame.height + frame.minY)
        context.scaleBy(x: 1, y: -1)
        context.setFillColor(gray: 1, alpha: 1)
        context.fill(frame)
        content(context)
        return context.makeImage()
    }

    test("live screen detection: boxed progress retains the visible percentage without offering a press") {
        let bounds = rect(90, 76, 200, 18)
        let text = LiveScreenDetection.TextLine("40%", rect(180, 81, 20, 8))
        let contour = LiveScreenDetection.Contour(bounds, .rectangle)
        let image = paint { context in
            context.setFillColor(gray: 0, alpha: 1)
            context.fill(bounds)
            context.setFillColor(gray: 1, alpha: 1)
            context.fill(bounds.insetBy(dx: 1, dy: 1))
            context.setFillColor(red: 0.08, green: 0.18, blue: 0.7, alpha: 1)
            context.fill(rect(91, 77, 79, 16))
        }
        let items = LiveScreenDetection.classify(lines: [text], contours: [contour], pixels: image, frame: frame)
        let progress = items.first { $0.role == .progressBar }
        expect(progress?.value, .text("40%"))
        expect(progress?.hitRect, nil)
        expect(progress?.slider, nil)
        check(!items.contains { $0.hitRect == bounds }, "the percentage label does not turn the framed bar into a button")
    }

    test("live screen detection: a read-only media timeline requires both timers and adjacent transport controls") {
        let fill = rect(70, 158, 119, 10)
        let track = rect(70, 158, 298, 10)
        let lines = [LiveScreenDetection.TextLine("00:02", rect(20, 159, 38, 8)),
                     LiveScreenDetection.TextLine("00:05", rect(386, 159, 36, 8))]
        let glyphs = [76.0, 109, 145].map {
            LiveScreenDetection.Contour(rect($0, 179, 12, 13), .other)
        }
        let contours = [LiveScreenDetection.Contour(fill, .rectangle)] + glyphs
        let image = paint { context in
            context.setFillColor(gray: 0.75, alpha: 1)
            context.fill(track)
            context.setFillColor(red: 0.12, green: 0.38, blue: 0.75, alpha: 1)
            context.fill(fill)
        }
        let detected = LiveScreenDetection.classify(lines: lines, contours: contours, pixels: image, frame: frame)
        let seek = detected.first { $0.role == .slider }
        expect(seek?.value, .text("00:02 of 00:05"))
        expect(seek?.hitRect, nil)
        expect(seek?.slider, nil)
        let decoration = LiveScreenDetection.classify(lines: lines, contours: [contours[0]], pixels: image, frame: frame)
        check(!decoration.contains { $0.role == .slider || $0.role == .progressBar }, "a decorative fill offers no control")
    }
}
