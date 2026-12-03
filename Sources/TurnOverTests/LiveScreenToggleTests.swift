// SPDX-License-Identifier: GPL-3.0-or-later
import CoreGraphics
import TurnOverCore

func liveScreenToggleTests() {
    let frame = CGRect(x: -60, y: 30, width: 320, height: 220)

    func rect(_ x: CGFloat, _ y: CGFloat, _ width: CGFloat, _ height: CGFloat, scale: CGFloat = 1) -> CGRect {
        CGRect(x: frame.minX + x * scale, y: frame.minY + y * scale, width: width * scale, height: height * scale)
    }

    func image(backing: CGFloat = 2, _ paint: (CGContext) -> Void) -> CGImage? {
        guard let context = CGContext(data: nil, width: Int(frame.width * backing), height: Int(frame.height * backing),
                                      bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        context.scaleBy(x: backing, y: backing)
        context.translateBy(x: -frame.minX, y: frame.height + frame.minY)
        context.scaleBy(x: 1, y: -1)
        context.setFillColor(gray: 0.16, alpha: 1)
        context.fill(frame)
        paint(context)
        return context.makeImage()
    }

    test("live screen toggles: relative geometry recovers a small outer shape and a large radio") {
        for (scale, backing) in [(0.8, 2.0), (1.5, 1.0)] {
            let box = rect(45, 40, 18, 18, scale: scale)
            let circle = rect(45, 76, 18, 18, scale: scale)
            let label = rect(72, 44, 62, 10, scale: scale)
            let radioLabel = rect(72, 80, 52, 10, scale: scale)
            let canvas = image(backing: backing) { context in
                context.setFillColor(gray: 0.24, alpha: 1)
                context.fill(box)
                context.fillEllipse(in: circle)
                context.setFillColor(gray: 0.94, alpha: 1)
                context.fillEllipse(in: circle.insetBy(dx: circle.width / 3, dy: circle.height / 3))
            }
            let innerDot = circle.insetBy(dx: circle.width / 3, dy: circle.height / 3)
            let result = LiveScreenDetection.classify(lines: [.init("Preview", label), .init("Studio", radioLabel)],
                                                      contours: [.init(innerDot, .oval)], pixels: canvas, frame: frame)
            let checkbox = result.first { $0.label == "Preview" }
            expect(checkbox?.role, .checkBox)
            expect(checkbox?.state.isChecked, false)
            check(checkbox?.hitRect?.contains(CGPoint(x: box.midX, y: box.midY)) == true, "checkbox hit includes the chrome")
            let radio = result.first { $0.label == "Studio" }
            expect(radio?.role, .radioButton)
            expect(radio?.state.isChecked, true)
            check(radio?.hitRect?.width ?? 0 > innerDot.width * 1.5, "radio hit comes from its outer silhouette")
        }
    }

    test("live screen toggles: an observed standalone toggle still needs current chrome and label after it turns off") {
        let box = rect(45, 42, 18, 18)
        let caption = rect(73, 46, 55, 11)
        let selected = image { context in
            context.setFillColor(red: 0.1, green: 0.3, blue: 0.9, alpha: 1)
            context.fill(box)
            context.setStrokeColor(gray: 0.95, alpha: 1)
            context.setLineWidth(2.5)
            context.move(to: CGPoint(x: box.minX + 4, y: box.minY + 8))
            context.addLine(to: CGPoint(x: box.minX + 8, y: box.minY + 13))
            context.addLine(to: CGPoint(x: box.minX + 15, y: box.minY + 5))
            context.strokePath()
        }
        let empty = image { context in
            context.setFillColor(gray: 0.24, alpha: 1)
            context.fill(box)
        }
        let chosen = LiveScreenDetection.classify(lines: [.init("Preview", caption)], contours: [], pixels: selected, frame: frame)
        expect(chosen.first?.role, .checkBox)
        expect(chosen.first?.state.isChecked, true)

        let references = chosen.compactMap(LiveScreenDetection.ToggleReference.init)
        let unobserved = LiveScreenDetection.classify(lines: [.init("Preview", caption)], contours: [], pixels: empty, frame: frame)
        expect(unobserved.first?.role, .staticText)
        let observed = LiveScreenDetection.classify(lines: [.init("Preview", caption)], contours: [], pixels: empty,
                                                    frame: frame, previousToggles: references)
        expect(observed.first?.role, .checkBox)
        expect(observed.first?.state.isChecked, false)
        let again = LiveScreenDetection.classify(lines: [.init("Preview", caption)], contours: [], pixels: empty, frame: frame,
                                                 previousToggles: observed.compactMap(LiveScreenDetection.ToggleReference.init))
        expect(again.first?.hitRect, observed.first?.hitRect)
        let renamed = LiveScreenDetection.classify(lines: [.init("Status", caption)], contours: [], pixels: empty,
                                                   frame: frame, previousToggles: references)
        expect(renamed.first?.hitRect, nil)
        let removed = LiveScreenDetection.classify(lines: [.init("Preview", caption)], contours: [], pixels: image { _ in },
                                                   frame: frame, previousToggles: references)
        expect(removed.first?.hitRect, nil)
    }

    test("live screen toggles: captioned status icons without a readable mark do not get a hit region") {
        let badge = rect(45, 40, 18, 18), blank = rect(45, 75, 18, 18)
        let badgeCaption = rect(72, 44, 57, 10), blankCaption = rect(72, 79, 65, 10)
        for backing in [1.0, 2.0] {
            let canvas = image(backing: backing) { context in
                context.setFillColor(red: 0.1, green: 0.25, blue: 0.9, alpha: 1)
                context.fill(rect(45, 40, 18, 9))
                context.setFillColor(red: 0.9, green: 0.75, blue: 0.1, alpha: 1)
                context.fill(rect(45, 49, 9, 9))
                context.setFillColor(red: 0.9, green: 0.15, blue: 0.1, alpha: 1)
                context.fill(rect(54, 49, 9, 9))
                context.setFillColor(gray: 0.95, alpha: 1)
                context.fill(blank)
            }
            let items = LiveScreenDetection.classify(lines: [.init("Copying files", badgeCaption), .init("Show details", blankCaption)],
                                                      contours: [.init(badge, .rectangle), .init(blank, .rectangle)],
                                                      pixels: canvas, frame: frame)
            let status = items.first { $0.label == "Copying files" }
            expect(status?.role, .staticText)
            expect(status?.hitRect, nil)
            let checkbox = items.first { $0.label == "Show details" }
            expect(checkbox?.role, .checkBox)
            expect(checkbox?.state.isChecked, false)
            expect(checkbox?.hitRect, blank)
        }
    }
}
