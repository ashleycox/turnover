// SPDX-License-Identifier: GPL-3.0-or-later
import CoreGraphics
import TurnOverCore

func liveScreenActionConfirmationTests() {
    test("live screen slider adjustments use observed thumb motion when OCR redraws") {
        let bounds = CGRect(x: 20, y: 20, width: 480, height: 20)
        func node(position: CGFloat?, value: LiveScreenValue?, trackOffset: CGFloat = 0) -> LiveScreenNode {
            let geometry = position.map { position in
                LiveScreenSlider(start: CGPoint(x: bounds.minX + trackOffset, y: bounds.midY),
                                 end: CGPoint(x: bounds.maxX + trackOffset, y: bounds.midY),
                                 thumb: CGPoint(x: bounds.minX + trackOffset + position * bounds.width, y: bounds.midY))
            }
            let observation = LiveScreenObservation(role: .slider, label: "Volume", bounds: bounds, hitRect: bounds,
                                                    value: value, slider: geometry)
            var id: UInt64 = 0
            return LiveScreenTree.update([], with: [.init(observation: observation, surface: 1)], nextID: &id)[0]
        }
        let original = node(position: 0.45, value: .text("45"))
        let increase = LiveScreenAction.adjust(increase: true)
        check(!LiveScreenActionConfirmation.observed(increase, from: original, to: node(position: 0.45, value: .text("4S"))),
              "an OCR spelling change alone does not confirm adjustment")
        check(!LiveScreenActionConfirmation.observed(increase, from: original, to: node(position: 0.40, value: .text("40"))),
              "a move in the opposite direction does not confirm adjustment")
        check(!LiveScreenActionConfirmation.observed(increase, from: original, to: node(position: nil, value: .text("50"))),
              "losing the thumb does not confirm adjustment")
        check(LiveScreenActionConfirmation.observed(increase, from: original, to: node(position: 0.5, value: .approximatePosition(0.5))),
              "thumb movement confirms adjustment when the visible number is temporarily unreadable")
        check(!LiveScreenActionConfirmation.observed(increase, from: original, to: node(position: 0.5, value: .text("50"), trackOffset: 20)),
              "a substantially displaced rail does not confirm adjustment")
    }

    test("live screen action: hover must preserve the named control and its state") {
        let bounds = CGRect(x: 40, y: 30, width: 70, height: 20)
        let before = LiveScreenObservation(role: .checkBox, label: "Use preview", bounds: bounds, hitRect: bounds,
                                           state: .init(isChecked: false))
        check(LiveScreenActionConfirmation.sameNamedTarget(before, in: [before]), "the same visible control can be used")
        var other = before
        other.label = "Remove preview"
        check(!LiveScreenActionConfirmation.sameNamedTarget(before, in: [other]), "a replacement control cannot receive the click")
        other = before
        other.state.isChecked = true
        check(!LiveScreenActionConfirmation.sameNamedTarget(before, in: [other]), "hover may not change selection")
        other = before
        other.hitRect = bounds.offsetBy(dx: 6, dy: 0)
        check(!LiveScreenActionConfirmation.sameNamedTarget(before, in: [other]), "a moved target requires fresh navigation")
    }

    test("live screen sliders read a number tied to a faint thumb on a wide track") {
        let frame = CGRect(x: 0, y: 0, width: 620, height: 140)
        let sliderY: CGFloat = 78
        let thumbX: CGFloat = 278
        let caption = LiveScreenDetection.TextLine("45", CGRect(x: thumbX - 6, y: 50, width: 12, height: 10))
        let strayNumber = LiveScreenDetection.TextLine("90", CGRect(x: 428, y: 50, width: 12, height: 10))

        func canvas(withThumb: Bool) -> CGImage? {
            guard let context = CGContext(data: nil, width: Int(frame.width), height: Int(frame.height),
                                          bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
            context.translateBy(x: 0, y: frame.height)
            context.scaleBy(x: 1, y: -1)
            context.setFillColor(gray: 0.96, alpha: 1)
            context.fill(frame)
            context.setFillColor(red: 0.20, green: 0.50, blue: 0.89, alpha: 1)
            context.fill(CGRect(x: 60, y: sliderY - 2, width: thumbX - 60, height: 4))
            context.setFillColor(gray: 0.84, alpha: 1)
            context.fill(CGRect(x: thumbX, y: sliderY - 2, width: 540 - thumbX, height: 4))
            if withThumb {
                let ring = CGRect(x: thumbX - 10, y: sliderY - 10, width: 20, height: 20)
                context.setFillColor(gray: 0.70, alpha: 1)
                context.fillEllipse(in: ring)
                context.setFillColor(gray: 0.96, alpha: 1)
                context.fillEllipse(in: ring.insetBy(dx: 1, dy: 1))
            }
            return context.makeImage()
        }

        let pictured = LiveScreenDetection.classify(lines: [caption, strayNumber], contours: [], pixels: canvas(withThumb: true), frame: frame)
        let slider = pictured.first { $0.role == .slider }
        expect(slider?.value, .text("45"))
        check(slider?.bounds.width ?? 0 >= 470, "the entire rail participates in adjustment")
        check(abs((slider?.slider?.thumb.x ?? 0) - thumbX) <= 3, "the drag target is on the thumb")
        let missing = LiveScreenDetection.classify(lines: [strayNumber], contours: [], pixels: canvas(withThumb: true), frame: frame)
        let estimate = missing.first { $0.role == .slider }?.value
        if case .approximatePosition(let position) = estimate {
            check(abs(position - 0.45) < 0.02, "the rail provides the approximate value")
        } else {
            check(false, "an unrelated number does not replace the estimate")
        }
        let rail = LiveScreenDetection.classify(lines: [caption], contours: [], pixels: canvas(withThumb: false), frame: frame)
        check(!rail.contains { $0.role == .slider }, "two adjoining color fills alone do not make an adjustable slider")
    }

}
