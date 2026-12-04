// SPDX-License-Identifier: GPL-3.0-or-later
import CoreGraphics
import TurnOverCore

func liveScreenActionConfirmationTests() {
    test("live screen measurement: scaled slider and evidence return to the owning display") {
        let map = LiveScreenMeasurement(scale: 2, origin: CGPoint(x: -1152, y: 64))
        let track = CGRect(x: 38, y: 82, width: 100, height: 16)
        let slider = LiveScreenSlider(start: CGPoint(x: 38, y: 90), end: CGPoint(x: 138, y: 90),
                                      thumb: CGPoint(x: 88, y: 90))
        let sample = LiveScreenObservation(role: .slider, label: "Volume", bounds: track, hitRect: track,
                                           value: .approximatePosition(0.5), slider: slider,
                                           evidenceRect: track.insetBy(dx: -8, dy: -2))
        let screen = map.screen(sample)
        expect(screen.bounds, CGRect(x: -1076, y: 228, width: 200, height: 32))
        expect(screen.evidenceRect, CGRect(x: -1092, y: 224, width: 232, height: 40))
        expect(screen.measurementScale, 2)
        expect(screen.value, .approximatePosition(0.5))
        expect(screen.slider?.movement(increase: true)?.from, CGPoint(x: -976, y: 244))
        expect(screen.slider?.movement(increase: true)?.to, CGPoint(x: -966, y: 244))
        expect(map.analysis(screen), sample, "the verification crop sees the original track and hit geometry")
    }

    test("live screen action: dispatch alone and OCR churn cannot confirm button activation") {
        func candidate(_ role: Role, _ label: String, at y: CGFloat, interactive: Bool = true) -> LiveScreenTree.Candidate {
            let bounds = CGRect(x: 10, y: y, width: 80, height: 20)
            return .init(observation: .init(role: role, label: label, bounds: bounds,
                                           hitRect: interactive ? bounds : nil), surface: 1)
        }
        let button = candidate(.button, "Options", at: 10)
        var nextID: UInt64 = 0
        let previous = LiveScreenTree.update([], with: [button], nextID: &nextID)
        let anchor = previous[0]
        check(!LiveScreenActionConfirmation.observed(.activate, from: anchor, to: anchor), "the original control is unchanged")
        let text = LiveScreenTree.update(previous, with: [button, candidate(.staticText, "Unrelated redraw", at: 40, interactive: false),
                                                          candidate(.staticText, "Heading", at: 70, interactive: false)], nextID: &nextID)
        check(!LiveScreenActionConfirmation.activationEffect(of: anchor, before: previous, after: text), "only static text changed")
        let opened = LiveScreenTree.update(previous, with: [button, candidate(.checkBox, "Use preview", at: 40),
                                                            candidate(.button, "Done", at: 70)], nextID: &nextID)
        check(LiveScreenActionConfirmation.activationEffect(of: anchor, before: previous, after: opened),
              "the newly visible panel has two independently actionable controls")
    }

    test("live screen action: a native edit waits for the app to name the focused editor") {
        let bounds = CGRect(x: 20, y: 30, width: 90, height: 18)
        var observation = LiveScreenObservation(role: .editableText, label: "Layer height", bounds: bounds,
                                                state: .init(isFocused: false), value: .text("0.2"))
        var nextID: UInt64 = 0
        let before = LiveScreenTree.update([], with: [.init(observation: observation, surface: 1)], nextID: &nextID)
        let target = before[0]
        observation.state.isFocused = true
        let field = LiveScreenTree.update(before, with: [.init(observation: observation, surface: 1)], nextID: &nextID)[0]
        let otherWindow = LiveScreenTree.update(before, with: [.init(observation: observation, surface: 2)], nextID: &nextID)[0]
        check(!LiveScreenActionConfirmation.editingFocusObserved(from: target, to: field, requiresNativeFocus: true,
                                                                  focusedEditor: nil), "a cached focus flag cannot release typing")
        check(!LiveScreenActionConfirmation.editingFocusObserved(from: target, to: field, requiresNativeFocus: true,
                                                                  focusedEditor: otherWindow.id), "another editor has focus")
        check(!LiveScreenActionConfirmation.editingFocusObserved(from: target, to: otherWindow, requiresNativeFocus: true,
                                                                  focusedEditor: target.id), "a replacement surface cannot inherit the edit")
        check(LiveScreenActionConfirmation.editingFocusObserved(from: target, to: field, requiresNativeFocus: true,
                                                                 focusedEditor: target.id), "exact app focus confirms a field without a pixel target")
        check(LiveScreenActionConfirmation.editingFocusObserved(from: target, to: field, requiresNativeFocus: false,
                                                                 focusedEditor: nil), "painted focus remains sufficient for a visual editor")
    }

    test("live screen action: checkbox feedback requires an observed mark and remaining chrome") {
        let frame = CGRect(x: -50, y: 20, width: 70, height: 48)
        let mark = CGRect(x: -27, y: 35, width: 18, height: 18)

        func picture(_ state: Bool?, backing: CGFloat) -> CGImage? {
            guard let context = CGContext(data: nil, width: Int(frame.width * backing), height: Int(frame.height * backing),
                                          bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
            context.scaleBy(x: backing, y: backing)
            context.translateBy(x: -frame.minX, y: frame.maxY)
            context.scaleBy(x: 1, y: -1)
            context.setFillColor(gray: 0.94, alpha: 1)
            context.fill(frame)
            if let state {
                if state {
                    context.setFillColor(red: 0.1, green: 0.35, blue: 0.85, alpha: 1)
                } else {
                    context.setFillColor(gray: 0.44, alpha: 1)
                }
                context.fill(mark)
                if state {
                    context.setStrokeColor(gray: 1, alpha: 1)
                    context.setLineWidth(2.3)
                    context.move(to: CGPoint(x: mark.minX + 4, y: mark.minY + 9))
                    context.addLine(to: CGPoint(x: mark.minX + 8, y: mark.minY + 13))
                    context.addLine(to: CGPoint(x: mark.minX + 14, y: mark.minY + 5))
                    context.strokePath()
                }
            }
            return context.makeImage()
        }

        for backing in [1.0, 2.0] {
            func read(_ state: Bool?, at point: CGRect? = nil) -> Bool? {
                picture(state, backing: backing).flatMap { LiveScreenCheckboxChange.mark(in: $0, bounds: frame, at: point ?? mark) }
            }
            expect(read(false), false)
            expect(read(true), true)
            expect(read(nil), nil)
            expect(read(true, at: mark.offsetBy(dx: 8, dy: 0)), nil)
        }
    }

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

        func canvas(withThumb: Bool, crossesPanel: Bool = false) -> CGImage? {
            guard let context = CGContext(data: nil, width: Int(frame.width), height: Int(frame.height),
                                          bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
            context.translateBy(x: 0, y: frame.height)
            context.scaleBy(x: 1, y: -1)
            context.setFillColor(gray: 0.96, alpha: 1)
            context.fill(frame)
            if crossesPanel {
                context.setFillColor(gray: 0.71, alpha: 1)
                context.fill(CGRect(x: 0, y: frame.minY, width: 190, height: frame.height))
            }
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
        let decoration = LiveScreenDetection.classify(lines: [], contours: [],
                                                      pixels: canvas(withThumb: true, crossesPanel: true), frame: frame)
        check(!decoration.contains { $0.role == .slider && $0.hitRect != nil },
              "an unexplained rail that crosses onto another surface does not get a drag target")
    }

}
