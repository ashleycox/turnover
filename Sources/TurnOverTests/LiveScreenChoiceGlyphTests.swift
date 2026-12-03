// SPDX-License-Identifier: GPL-3.0-or-later
import CoreGraphics
import CoreText
import TurnOverCore

func liveScreenChoiceGlyphTests() {
    let frame = CGRect(x: 0, y: 0, width: 140, height: 125)
    let checkLabel = CGRect(x: 60, y: 20, width: 65, height: 9)
    let radioLabel = CGRect(x: 60, y: 61, width: 45, height: 9)

    func image(backing: Int, _ paint: (CGContext) -> Void) -> CGImage? {
        guard let canvas = CGContext(data: nil, width: Int(frame.width) * backing, height: Int(frame.height) * backing,
                                     bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                     bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        canvas.translateBy(x: 0, y: frame.height * CGFloat(backing))
        canvas.scaleBy(x: CGFloat(backing), y: -CGFloat(backing))
        canvas.setFillColor(gray: 0.78, alpha: 1)
        canvas.fill(frame)
        paint(canvas)
        return canvas.makeImage()
    }

    func square(in canvas: CGContext, fill: CGFloat, checked: Bool) {
        // The label is separated from the box by a colorful icon, on top of a selection highlight.
        canvas.setFillColor(red: 0.14, green: 0.19, blue: 0.76, alpha: 1)
        canvas.fill(CGRect(x: 20, y: 16, width: 104, height: 18))
        canvas.setFillColor(red: 0.82, green: 0.32, blue: 0.20, alpha: 1)
        canvas.fill(CGRect(x: 45, y: 19, width: 12, height: 12))
        canvas.setFillColor(gray: 0.54, alpha: 1)
        canvas.fill(CGRect(x: 27, y: 19, width: 11, height: 11))
        canvas.setFillColor(gray: fill, alpha: 1)
        canvas.fill(CGRect(x: 28, y: 20, width: 9, height: 9))
        if checked {
            canvas.setFillColor(gray: 0, alpha: 1)
            for (row, columns) in [[7], [6, 7], [1, 5, 6, 7], [1, 2, 4, 5, 6], [1, 2, 3, 4, 5], [2, 3, 4], [3]].enumerated() {
                for column in columns {
                    canvas.fill(CGRect(x: 28 + column, y: 21 + row, width: 1, height: 1))
                }
            }
        }
    }

    func choice(_ label: CGRect, in image: CGImage?, previous: [LiveScreenDetection.ToggleReference] = []) -> LiveScreenObservation? {
        LiveScreenDetection.classify(lines: [.init("Option", label)], contours: [], pixels: image,
                                     frame: frame, previousToggles: previous).first { $0.label == "Option" }
    }

    test("live screen choice glyphs: a checkbox beside an icon keeps its observed state and hit target") {
        for backing in [1, 2] {
            let checked = choice(checkLabel, in: image(backing: backing) { square(in: $0, fill: 1, checked: true) })
            let previous = checked.flatMap(LiveScreenDetection.ToggleReference.init).map { [$0] } ?? []
            let cleared = choice(checkLabel, in: image(backing: backing) { square(in: $0, fill: 1, checked: false) }, previous: previous)
            expect(checked?.state.isChecked, true)
            expect(cleared?.state.isChecked, false)
            for checkbox in [checked, cleared] {
                expect(checkbox?.role, .checkBox)
                check(checkbox?.hitRect?.contains(CGPoint(x: 32, y: 24)) == true, "hit region includes the checkbox")
                check(checkbox?.hitRect?.intersects(CGRect(x: 45, y: 19, width: 12, height: 12)) == false,
                      "the neighboring icon has a separate hit region")
            }
        }
    }

    test("live screen choice glyphs: a gray checked inset leaves mixed selection unknown") {
        let checked = choice(checkLabel, in: image(backing: 1) { square(in: $0, fill: 1, checked: true) })
        let previous = checked.flatMap(LiveScreenDetection.ToggleReference.init).map { [$0] } ?? []
        let mixed = choice(checkLabel, in: image(backing: 1) { square(in: $0, fill: 0.77, checked: true) }, previous: previous)
        expect(mixed?.role, .checkBox)
        expect(mixed?.state.isChecked, nil)
    }

    test("live screen choice glyphs: a round inset requires its rim before the center dot can report selection") {
        var previous: [LiveScreenDetection.ToggleReference] = []
        for (hasRim, hasDot) in [(true, true), (true, false), (false, true)] {
            let pixels = image(backing: 1) { canvas in
                if hasRim {
                    canvas.setFillColor(gray: 0.48, alpha: 1)
                    for (row, inset) in [3, 2, 1, 0, 0, 0, 0, 0, 1, 2, 3].enumerated() {
                        canvas.fill(CGRect(x: 43 + inset, y: 60 + row, width: 11 - 2 * inset, height: 1))
                    }
                    canvas.setFillColor(gray: 1, alpha: 1)
                    for (row, inset) in [2, 1, 0, 0, 0, 0, 0, 1, 2].enumerated() {
                        canvas.fill(CGRect(x: 44 + inset, y: 61 + row, width: 9 - 2 * inset, height: 1))
                    }
                }
                if hasDot {
                    canvas.setFillColor(gray: 0, alpha: 1)
                    canvas.fill(CGRect(x: 46, y: 63, width: 5, height: 5))
                }
            }
            let radio = choice(radioLabel, in: pixels, previous: previous)
            expect(radio?.role, hasRim ? .radioButton : .staticText)
            expect(radio?.state.isChecked, hasRim ? hasDot : nil)
            previous = radio.flatMap(LiveScreenDetection.ToggleReference.init).map { [$0] } ?? []
        }
    }

    test("live screen choice glyphs: a radio group observes colored dots in light and dark windows") {
        let studio = CGRect(x: 44, y: 36, width: 18, height: 18)
        let field = studio.offsetBy(dx: 0, dy: 33)
        let labels: [LiveScreenDetection.TextLine] = [
            .init("Studio", CGRect(x: 80, y: 39, width: 43, height: 12)),
            .init("Field", CGRect(x: 80, y: 72, width: 37, height: 12))
        ]
        for dark in [false, true] {
            for selected in [studio, field] {
                let pixels = image(backing: 2) { canvas in
                    let paper: CGFloat = dark ? 0.15 : 0.97
                    canvas.setFillColor(gray: paper, alpha: 1)
                    canvas.fill(frame)
                    canvas.setStrokeColor(gray: dark ? 0.74 : 0.21, alpha: 1)
                    canvas.setLineWidth(1.5)
                    canvas.strokeEllipse(in: studio)
                    canvas.strokeEllipse(in: field)
                    canvas.setFillColor(red: 0.08, green: 0.37, blue: 0.87, alpha: 1)
                    canvas.fillEllipse(in: selected.insetBy(dx: 5, dy: 5))
                }
                let result = LiveScreenDetection.classify(lines: labels, contours: [], pixels: pixels, frame: frame)
                let first = result.first { $0.label == "Studio" }
                let second = result.first { $0.label == "Field" }
                expect(first?.role, .radioButton)
                expect(second?.role, .radioButton)
                expect(first?.state.isChecked, selected == studio)
                expect(second?.state.isChecked, selected == field)
                check(first?.parentKey != nil && first?.parentKey == second?.parentKey, "the controls share their radio group")
            }
        }
    }


    test("live screen choice glyphs: a list bullet or a different column cannot supply a missing radio caption") {
        let studio = CGRect(x: 44, y: 36, width: 18, height: 18)
        let field = studio.offsetBy(dx: 0, dy: 33)
        let caption = LiveScreenDetection.TextLine("Field", CGRect(x: 80, y: 72, width: 37, height: 12))
        let font = CTFontCreateWithName("Helvetica" as CFString, 15, nil)
        let label = CFAttributedStringCreate(nil, "Studio" as CFString, [kCTFontAttributeName: font] as CFDictionary)!
        for (hasRim, offset) in [(false, 0.0), (true, -14.0)] {
            let pixels = image(backing: 1) { canvas in
                canvas.setFillColor(gray: 0.97, alpha: 1)
                canvas.fill(frame)
                canvas.setStrokeColor(gray: 0.21, alpha: 1)
                canvas.setLineWidth(1.5)
                canvas.strokeEllipse(in: field)
                let candidate = studio.offsetBy(dx: offset, dy: 0)
                if hasRim { canvas.strokeEllipse(in: candidate) }
                canvas.setFillColor(red: 0.08, green: 0.37, blue: 0.87, alpha: 1)
                canvas.fillEllipse(in: candidate.insetBy(dx: 5, dy: 5))
                canvas.translateBy(x: 0, y: frame.height)
                canvas.scaleBy(x: 1, y: -1)
                canvas.textPosition = CGPoint(x: 80, y: frame.height - 50)
                CTLineDraw(CTLineCreateWithAttributedString(label), canvas)
            }
            let result = LiveScreenDetection.classify(lines: [caption], contours: [], pixels: pixels, frame: frame)
            check(!result.contains { $0.role == .radioButton }, "unrelated text and marks do not establish a radio group")
        }
    }

}
