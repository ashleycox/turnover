// SPDX-License-Identifier: GPL-3.0-or-later
import CoreGraphics
import CoreText
import Foundation
import TurnOverCore

func liveScreenDetectionTests() {
    test("live screen toolbar: independent marks on a measured strip offer disjoint button targets") {
        let frame = CGRect(x: -120, y: 40, width: 240, height: 145)
        let marks = (0..<6).map { index in
            CGRect(x: frame.minX + 21 + CGFloat(index * 32), y: frame.minY + 38, width: 15, height: 16)
        }
        let icons = marks.enumerated().map { index, mark in
            LiveScreenObservation(role: .image, label: index == 2 ? "magnifier" : "", bounds: mark,
                                  visualCandidateRole: .button, glyphBounds: mark, allowsVisualVerification: index % 3 == 0)
        }
        func makeToolbar(scale: Int, withBoundary: Bool) -> CGImage? {
            let width = Int(frame.width) * scale, height = Int(frame.height) * scale
            guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                          space: CGColorSpaceCreateDeviceGray(), bitmapInfo: 0) else { return nil }
            context.translateBy(x: 0, y: CGFloat(height))
            context.scaleBy(x: CGFloat(scale), y: -CGFloat(scale))
            context.translateBy(x: -frame.minX, y: -frame.minY)
            context.setFillColor(gray: 0.17, alpha: 1)
            context.fill(frame)
            if withBoundary {
                context.setFillColor(gray: 0.43, alpha: 1)
                context.fill(CGRect(x: frame.minX, y: frame.minY + 62, width: frame.width, height: frame.height - 62))
            }
            context.setFillColor(gray: 0.88, alpha: 1)
            context.fill(marks)
            return context.makeImage()
        }
        for scale in [1, 2] {
            guard let image = makeToolbar(scale: scale, withBoundary: true) else { return check(false, "draw the toolbar") }
            let buttons = LiveScreenToolbarButtons.buttons(in: icons, image: image, frame: frame)
            expect(buttons.map(\.role), Array(repeating: .button, count: 6))
            expect(buttons.compactMap(\.hitRect), marks)
            expect(buttons.first { $0.hitRect == marks[2] }?.label, "magnifier")
            check(buttons.allSatisfy { $0.state.isEnabled == nil }, "the geometry supplies no enabled state")
        }
        guard let decoration = makeToolbar(scale: 2, withBoundary: false),
              let background = makeToolbar(scale: 2, withBoundary: true) else { return check(false, "draw both cases") }
        expect(LiveScreenToolbarButtons.buttons(in: icons, image: decoration, frame: frame).count, 0,
               "decorative repeated shapes alone supply no targets")
        let unsupported = icons.map { item in
            var copy = item
            copy.allowsVisualVerification = false
            return copy
        }
        expect(LiveScreenToolbarButtons.buttons(in: unsupported, image: background, frame: frame).count, 0,
               "the strip needs independent marks before it supplies targets")
    }


    test("live screen toolbar: parallel lanes require a shared outer border and independent marks") {
        let frame = CGRect(x: -70, y: 24, width: 180, height: 200)
        let marks = [5, 31].flatMap { x in
            (0..<5).map { y in CGRect(x: frame.minX + CGFloat(x), y: frame.minY + CGFloat(20 + y * 26), width: 16, height: 16) }
        }
        let icons = marks.map { LiveScreenObservation(role: .image, label: "", bounds: $0,
                                                       visualCandidateRole: .button, glyphBounds: $0) }
        func render(scale: Int, boundary: Bool) -> CGImage? {
            let width = Int(frame.width) * scale, height = Int(frame.height) * scale
            guard let image = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                        space: CGColorSpaceCreateDeviceGray(), bitmapInfo: 0) else { return nil }
            image.translateBy(x: -frame.minX * CGFloat(scale), y: frame.maxY * CGFloat(scale))
            image.scaleBy(x: CGFloat(scale), y: -CGFloat(scale))
            image.setFillColor(gray: 0.28, alpha: 1)
            image.fill(frame)
            if boundary {
                image.setFillColor(gray: 0.72, alpha: 1)
                image.fill(CGRect(x: frame.minX + 71, y: frame.minY, width: frame.width - 71, height: frame.height))
            }
            image.setFillColor(gray: 0.84, alpha: 1)
            image.fill(marks)
            return image.makeImage()
        }
        for scale in [1, 2] {
            guard let bounded = render(scale: scale, boundary: true),
                  let flat = render(scale: scale, boundary: false) else { return check(false, "draw both layouts") }
            let controls = LiveScreenToolbarButtons.buttons(in: icons, image: bounded, frame: frame)
            check(controls.count == marks.count && marks.allSatisfy { mark in controls.contains { $0.hitRect == mark } },
                  "both confirmed lanes retain each separate glyph target")
            check(LiveScreenToolbarButtons.buttons(in: icons, image: flat, frame: frame).isEmpty,
                  "aligned glyphs alone cannot turn a canvas grid into a toolbar")
            check(LiveScreenToolbarButtons.buttons(in: Array(icons.prefix(5)), image: bounded, frame: frame).isEmpty,
                  "a distant border cannot supply targets for a lone repeated line")
        }
    }

    test("live screen detail prioritises the current control and local changes") {
        let frame = CGRect(x: -900, y: 120, width: 720, height: 460)
        let focus = CGRect(x: -740, y: 202, width: 26, height: 24)
        let change = CGRect(x: -400, y: 295, width: 100, height: 34)
        let layout = CGRect(x: -685, y: 410, width: 168, height: 90)
        let plan = LiveScreenDetailPlan(frame: frame, suggested: [layout], focus: focus,
                                        changes: [frame, change, change.insetBy(dx: 7, dy: 2)])
        expect(plan.local, [layout])
        expect(plan.precision, [focus.insetBy(dx: -28, dy: -22), change.insetBy(dx: -28, dy: -22), layout])
        expect(plan.contextual, plan.precision)
        check(plan.precision.allSatisfy { frame.contains($0) }, "a full redraw adds no targeted crop")
    }

    test("live screen detail looks at aligned control rows and columns at shifted window coordinates") {
        let frame = CGRect(x: -600, y: 120, width: 710, height: 580)
        let row = (0..<5).map { CGRect(x: -580 + 29 * $0, y: 142 + $0 % 2, width: 12, height: 14) }
        let column = (0..<4).map { CGRect(x: -480 + $0 % 2, y: 310 + 27 * $0, width: 14, height: 12) }
        let scattered = [CGRect(x: -300, y: 320, width: 12, height: 12),
                         CGRect(x: -218, y: 428, width: 18, height: 16),
                         CGRect(x: -345, y: 545, width: 15, height: 15)]
        let areas = LiveScreenControlRows.regions(for: row + column + scattered, in: frame)
        check(areas.contains { region in row.allSatisfy(region.contains) }, "horizontal toolbar")
        check(areas.contains { region in column.allSatisfy(region.contains) }, "vertical toolbar")
        expect(LiveScreenControlRows.regions(for: scattered, in: frame), [])
        let densityArea = CGRect(x: -290, y: 412, width: 100, height: 80)
        let plan = LiveScreenDetailPlan(frame: frame, suggested: [densityArea], rows: areas)
        expect(plan.local, [densityArea])
        expect(plan.precision.first, areas.first)
        let nearby = densityArea.offsetBy(dx: -50, dy: 15)
        expect(LiveScreenDetailPlan(frame: frame, suggested: [densityArea], rows: [nearby]).precision, [densityArea])
    }

    test("live screen nearby scan stays bounded at a window edge") {
        let frame = CGRect(x: -600, y: 520, width: 900, height: 450)
        let target = CGRect(x: 264, y: 935, width: 25, height: 22)
        expect(LiveScreenInspection.nearby(target, in: frame), CGRect(x: -10, y: 778, width: 310, height: 192))
        expect(LiveScreenInspection.nearby(CGRect(x: 400, y: 530, width: 20, height: 20), in: frame), nil)
    }

    test("live screen inspection requires a unique observation of the same control") {
        let bounds = CGRect(x: -110, y: 23, width: 90, height: 22)
        let original = LiveScreenObservation(role: .slider, label: "Balance", bounds: bounds, value: .approximatePosition(0.4))
        let changed = LiveScreenObservation(role: .slider, label: "Balance", bounds: bounds,
                                            value: .approximatePosition(0.6))
        let replacement = LiveScreenObservation(role: .slider, label: "Volume", bounds: bounds)
        expect(LiveScreenInspection.matching(original, in: [replacement, changed])?.value, .approximatePosition(0.6))
        check(LiveScreenInspection.matching(original, in: [changed, changed]) == nil, "ambiguous readings are withheld")
        check(LiveScreenInspection.matching(original, in: [replacement]) == nil, "a different label cannot replace the target")
    }

    test("live screen detection: long repeating texture gets a bounded contour image") {
        func raster(_ pattern: CGRect) -> CGImage? {
            guard let context = CGContext(data: nil, width: 640, height: 640, bitsPerComponent: 8,
                                          bytesPerRow: 0, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: 0) else { return nil }
            context.setFillColor(gray: 0.84, alpha: 1)
            context.fill(CGRect(x: 0, y: 0, width: context.width, height: context.height))
            context.setFillColor(gray: 0.04, alpha: 1)
            for y in stride(from: Int(pattern.minY), to: Int(pattern.maxY), by: 2) {
                for x in stride(from: Int(pattern.minX), to: Int(pattern.maxX), by: 2) where ((x + y) / 2).isMultiple(of: 2) {
                    context.fill(CGRect(x: x, y: y, width: 2, height: 2))
                }
            }
            context.setStrokeColor(gray: 0.15, alpha: 1)
            context.stroke(CGRect(x: 16, y: 24, width: 124, height: 23))
            context.stroke(CGRect(x: 165, y: 24, width: 204, height: 23))
            return context.makeImage()
        }

        for pattern in [CGRect(x: 64, y: 288, width: 512, height: 64), CGRect(x: 288, y: 64, width: 64, height: 512)] {
            expect(raster(pattern).map(LiveScreenContourBudget.maximumDimension), 384)
        }
        expect(raster(CGRect(x: 288, y: 288, width: 64, height: 64)).map(LiveScreenContourBudget.maximumDimension), 1_024)
    }

    test("live screen detection: contour preparation preserves control borders next to text") {
        let size = CGSize(width: 192, height: 100)
        guard let context = CGContext(data: nil, width: Int(size.width), height: Int(size.height), bitsPerComponent: 8,
                                      bytesPerRow: 0, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: 0) else { return }
        context.setFillColor(gray: 1, alpha: 1)
        context.fill(CGRect(origin: .zero, size: size))
        context.setFillColor(gray: 0, alpha: 1)
        context.fill(CGRect(x: 22, y: 46, width: 27, height: 8))
        context.fill(CGRect(x: 131, y: 38, width: 3, height: 24))
        let spans = [CGRect(x: 16 / size.width, y: 0.42, width: 40 / size.width, height: 0.16),
                     CGRect(x: 115 / size.width, y: 0.42, width: 40 / size.width, height: 0.16)]
        guard let input = context.makeImage(),
              let output = LiveScreenContourBudget.windowImage(input, maximumDimension: 192, text: spans),
              let data = output.dataProvider?.data, let samples = CFDataGetBytePtr(data) else {
            check(false, "could not prepare contour pixels")
            return
        }
        expect(samples[50 * output.bytesPerRow + 26], 255)
        expect(samples[50 * output.bytesPerRow + 132], 0)
    }

    let frame = CGRect(x: -100, y: 30, width: 480, height: 360)
    nonisolated func rect(_ x: CGFloat, _ y: CGFloat, _ width: CGFloat, _ height: CGFloat) -> CGRect {
        CGRect(x: frame.minX + x, y: frame.minY + y, width: width, height: height)
    }
    typealias Text = LiveScreenDetection.TextLine
    typealias Contour = LiveScreenDetection.Contour

    func pixels(scale: Int = 1, _ paint: (CGContext) -> Void) -> CGImage? {
        guard let context = CGContext(data: nil, width: Int(frame.width) * scale, height: Int(frame.height) * scale,
                                      bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        context.scaleBy(x: CGFloat(scale), y: CGFloat(scale))
        context.translateBy(x: -frame.minX, y: frame.height + frame.minY)
        context.scaleBy(x: 1, y: -1)
        context.setFillColor(gray: 1, alpha: 1)
        context.fill(frame)
        paint(context)
        return context.makeImage()
    }

    test("live screen caption refinement: clean and protected controls need no worker") {
        let hit = rect(91, 47, 43, 11)
        let body = rect(85, 42, 150, 22)
        let image = pixels { _ in }!
        let clean = LiveScreenObservation(role: .listItem, label: "Remote", bounds: body, hitRect: hit,
                                          state: .init(isSelected: false), parentKey: "locations")
        let password = LiveScreenObservation(role: .passwordEdit, label: "Rem@te", bounds: body, hitRect: hit)
        let uncertain = LiveScreenObservation(role: .listItem, label: "Rem@te", bounds: body, hitRect: hit,
                                              state: .init(isSelected: false), parentKey: "locations")
        let target = LiveScreenVisualCaptions.Target(id: 9, observation: uncertain)
        check(LiveScreenVisualCaptions.makeSheet(image, frame: frame, targets: [
            .init(id: 1, observation: clean), .init(id: 2, observation: password)
        ], protected: []) == nil, "do not process clean labels or secure fields")
        check(LiveScreenVisualCaptions.makeSheet(image, frame: frame, targets: [target], protected: [hit]) == nil,
              "do not send a nearby caption if its crop overlaps a secure field")
        check(LiveScreenVisualCaptions.makeSheet(image, frame: frame, targets: [target], protected: []) != nil,
              "the uncertain backed caption is eligible")
    }

    test("live screen caption refinement: only a unique reading replaces the displayed name") {
        let hit = rect(91, 47, 43, 11)
        let observation = LiveScreenObservation(role: .listItem, label: "Rem@te", bounds: rect(85, 42, 150, 22),
                                                hitRect: hit, state: .init(isSelected: false), parentKey: "locations")
        var id: UInt64 = 0
        let before = LiveScreenTree.update([], with: [.init(observation: observation, surface: 4)], nextID: &id)
        let target = LiveScreenVisualCaptions.Target(id: before[0].id, observation: observation)
        let image = pixels { _ in }!
        guard let sheet = LiveScreenVisualCaptions.makeSheet(image, frame: frame, targets: [target], protected: []),
              let tile = sheet.tiles.first else { check(false, "could not build a caption sheet"); return }
        let expected = tile.expected
        struct Reading: Encodable {
            let text: String
            let normalizedBounds: CGRect
            let confidence: Float = 0.9
        }
        func reading(_ label: String, _ box: CGRect) throws -> LiveScreenAccurateOCR.Line {
            let normalized = box.applying(CGAffineTransform(scaleX: 1 / CGFloat(sheet.image.width),
                                                          y: 1 / CGFloat(sheet.image.height)))
            let data = try JSONEncoder().encode(Reading(text: label, normalizedBounds: normalized))
            return try JSONDecoder().decode(LiveScreenAccurateOCR.Line.self, from: data)
        }
        guard let exact = try? reading("Remote", expected.insetBy(dx: 2, dy: 2)),
              let nearby = try? reading("Archive", expected.offsetBy(dx: 0, dy: expected.height)),
              let collision = try? reading("Archive", expected.insetBy(dx: 1, dy: 1)),
              let joined = try? reading("Remote Archive", expected.insetBy(dx: -6, dy: 0)) else {
            check(false, "could not encode OCR examples")
            return
        }
        let rows = LiveScreenVisualCaptions.corrections(in: sheet, reply: [nearby, exact])
        expect(rows.count, 1)
        expect(LiveScreenVisualCaptions.corrections(in: sheet, reply: [exact, collision]).count, 0)
        expect(LiveScreenVisualCaptions.corrections(in: sheet, reply: [joined]).count, 0)
        guard let correction = rows.first else { return }
        var selected = observation
        selected.state.isSelected = true
        guard let updated = correction.observed(as: selected) else { check(false, "same row was missed"); return }
        let after = LiveScreenTree.update(before, with: [.init(observation: updated, surface: 4)], nextID: &id)
        expect(after[0].id, before[0].id)
        expect(after[0].label, "Rem@te")
        expect(after[0].displayLabel, "Remote")
        check(!LiveScreenNavigation.samePresentation(before[0], after[0]), "announce the newly read caption")
        let tooltip = LiveScreenNavigation.presentingTooltip("Remote destination", button: false, on: after[0])
        expect(tooltip.displayLabel, "Remote destination")
        expect(tooltip.id, after[0].id)
        expect(after[0].state.isSelected, true)
        expect(after[0].observation.hitRect, hit)
        selected.hitRect = hit.offsetBy(dx: 1, dy: 0)
        check(correction.observed(as: selected) == nil, "reject a stale action rectangle")
    }

    test("live screen detection: a control acts on its chrome and plain text and icon shapes stay readable") {
        let button = rect(40, 30, 86, 26), icon = rect(180, 30, 22, 22)
        let result = LiveScreenDetection.classify(lines: [
            Text("Save", rect(68, 39, 30, 11)), Text("Welcome", rect(40, 80, 55, 13)),
        ], contours: [
            Contour(button, .rectangle), Contour(icon, .other), Contour(rect(72, 41, 4, 6), .rectangle),
        ], pixels: nil, frame: frame)
        expect(result.first { $0.label == "Save" }?.role, .button)
        expect(result.first { $0.label == "Save" }?.hitRect, button)
        expect(result.first { $0.label == "Welcome" }?.role, .staticText)
        expect(result.first { $0.label == "Welcome" }?.hitRect, nil)
        expect(result.filter { $0.role == .image }.map(\.bounds), [icon])
        expect(result.first { $0.role == .image }?.hitRect, nil)
    }

    test("live screen detection: an enclosed glyph still needs action evidence") {
        let button = rect(20, 25, 34, 32), glyph = rect(28, 33, 18, 16), decoration = rect(92, 32, 18, 16)
        let image = pixels { context in
            context.setStrokeColor(gray: 0.2, alpha: 1)
            context.setLineWidth(1)
            context.stroke(button)
            context.setFillColor(gray: 0.2, alpha: 1)
            context.fillEllipse(in: glyph)
            context.fillEllipse(in: decoration)
        }
        let result = LiveScreenDetection.classify(lines: [], contours: [
            Contour(button, .rectangle), Contour(glyph, .other), Contour(decoration, .other),
        ], pixels: image, frame: frame)
        let candidate = result.first { $0.visualCandidateRole == .button }
        expect(candidate?.bounds, button)
        check(candidate?.hasIndependentShapeEvidence == true, "the enclosure can support a later hover check")
        expect(result.first { $0.visualCandidateRole == nil && $0.role == .image }?.bounds, decoration)
        check(result.allSatisfy { $0.hitRect == nil }, "a decorative mark can also have an enclosure")
    }

    test("live screen detection: a numeric fragment inside a diagram does not become the name of a button") {
        let diagram = rect(24, 28, 25, 25), numeric = rect(85, 28, 25, 25)
        let fragment = rect(28, 39, 11, 6), caption = rect(92, 38, 11, 7)
        let image = pixels { context in
            context.setStrokeColor(gray: 0.12, alpha: 1)
            context.setLineWidth(1.3)
            context.stroke(diagram)
            context.stroke(numeric)
            context.setFillColor(gray: 0.12, alpha: 1)
            context.fill(rect(29, 35, 15, 1))
            context.fill(rect(29, 47, 15, 1))
            context.fill(rect(41, 35, 2, 13))
            for box in [fragment, caption] {
                context.strokeEllipse(in: CGRect(x: box.minX, y: box.minY, width: 4, height: box.height))
                context.strokeEllipse(in: CGRect(x: box.minX + 6, y: box.minY, width: 4, height: box.height))
            }
        }
        let result = LiveScreenDetection.classify(lines: [Text("00", fragment), Text("00", caption)],
                                                   contours: [Contour(diagram, .rectangle), Contour(numeric, .rectangle)],
                                                   pixels: image, frame: frame)
        let icon = result.first { $0.bounds == diagram }
        expect(icon?.role, .image)
        expect(icon?.label, "")
        expect(icon?.glyphBounds, diagram)
        expect(icon?.hitRect, nil)
        expect(result.first { $0.bounds == numeric }?.label, "00")
        expect(result.first { $0.bounds == numeric }?.hitRect, numeric)
    }

    test("live screen detection: check and radio state comes from visible shape and marks") {
        let checkRect = rect(26, 30, 20, 20)
        let on = rect(26, 70, 20, 20), off = rect(26, 101, 20, 20)
        let image = pixels { context in
            context.setFillColor(red: 0.1, green: 0.3, blue: 0.9, alpha: 1)
            context.fill(checkRect)
            context.fillEllipse(in: on)
            context.setStrokeColor(gray: 0, alpha: 1)
            context.setLineWidth(1)
            context.strokeEllipse(in: off.insetBy(dx: 0.5, dy: 0.5))
            context.setStrokeColor(gray: 1, alpha: 1)
            context.setLineWidth(2.5)
            context.move(to: CGPoint(x: checkRect.minX + 4, y: checkRect.minY + 9))
            context.addLine(to: CGPoint(x: checkRect.minX + 8, y: checkRect.minY + 14))
            context.addLine(to: CGPoint(x: checkRect.minX + 16, y: checkRect.minY + 5))
            context.strokePath()
            context.setFillColor(gray: 1, alpha: 1)
            context.fillEllipse(in: on.insetBy(dx: 6.5, dy: 6.5))
        }
        let result = LiveScreenDetection.classify(lines: [
            Text("Remember", rect(54, 35, 68, 10)), Text("Automatic", rect(54, 75, 66, 10)),
            Text("Manual", rect(54, 106, 49, 10)),
        ], contours: [Contour(checkRect, .rectangle), Contour(on, .oval), Contour(off, .oval)], pixels: image, frame: frame)
        expect(result.first { $0.label == "Remember" }?.role, .checkBox)
        expect(result.first { $0.label == "Remember" }?.hitRect, checkRect)
        expect(result.first { $0.label == "Remember" }?.state.isChecked, true)
        expect(result.first { $0.label == "Automatic" }?.state.isChecked, true)
        expect(result.first { $0.label == "Manual" }?.state.isChecked, false)
        let group = result.first { $0.role == .groupBox }
        check(group != nil, "aligned radio buttons form a group")
        expect(result.first { $0.label == "Manual" }?.parentKey, group?.key)
    }

    test("live screen detection: OCR tokens painted by checkbox glyphs stay out of captions") {
        let marked = rect(50, 36, 13, 13), blank = rect(50, 57, 13, 13), passive = rect(50, 83, 13, 13)
        let captions = [marked, blank, passive].map { rect(67, $0.minY - frame.minY + 2, 103, 11) }
        let image = pixels { context in
            context.setFillColor(gray: 0.86, alpha: 1)
            context.fill(frame)
            for box in [marked, blank] {
                context.setFillColor(gray: 1, alpha: 1)
                context.fill(box)
                context.setStrokeColor(gray: 0.54, alpha: 1)
                context.setLineWidth(1.1)
                context.stroke(box.insetBy(dx: 0.5, dy: 0.5))
            }
            context.setStrokeColor(gray: 0.05, alpha: 1)
            context.setLineWidth(1.7)
            context.move(to: CGPoint(x: marked.minX + 3, y: marked.minY + 6))
            context.addLine(to: CGPoint(x: marked.minX + 5, y: marked.minY + 9))
            context.addLine(to: CGPoint(x: marked.minX + 10, y: marked.minY + 4))
            context.strokePath()
        }
        let lines = [
            Text("1<1 Verify paths", marked.union(captions[0]), initialWords: [marked, captions[0]]),
            Text("l l Confirm changes", blank.union(captions[1]),
                 initialWords: [rect(50, 59, 1, 9), rect(62, 59, 1, 9), captions[1]]),
            Text("O Preview", passive.union(captions[2]), initialWords: [passive, captions[2]]),
        ]
        let result = LiveScreenDetection.classify(lines: lines, contours: [], pixels: image, frame: frame)
        let choices = result.filter { $0.role == .checkBox }
        expect(choices.map(\.label), ["Verify paths", "Confirm changes"])
        expect(choices.map(\.state.isChecked), [true, false])
        check(choices.allSatisfy { ($0.hitRect?.maxX ?? frame.maxX) < captions[0].minX },
              "the click region is the visible square and excludes OCR text")
        expect(result.first { $0.label == "O Preview" }?.role, .staticText)
    }

    test("live screen detection: a slider reports visible units or a track position") {
        let track = rect(105, 64, 100, 4), thumb = rect(170, 59, 14, 14)
        let lines = [Text("Volume", rect(52, 60, 45, 12)), Text("12 dB", rect(214, 60, 36, 12))]
        let shapes = [Contour(track, .rectangle), Contour(thumb, .oval)]
        let result = LiveScreenDetection.classify(lines: lines, contours: shapes, pixels: nil, frame: frame)
        expect(result.first?.label, "Volume")
        expect(result.first?.role, .slider)
        expect(result.first?.value, .text("12 dB"))
        expect(result.first?.slider?.thumb, CGPoint(x: thumb.midX, y: thumb.midY))
        let approximate = LiveScreenDetection.classify(lines: Array(lines.prefix(1)), contours: shapes, pixels: nil, frame: frame)
        expect(approximate.first?.value, .approximatePosition(0.72))
        let noThumb = LiveScreenDetection.classify(lines: lines, contours: [shapes[0]], pixels: nil, frame: frame)
        check(!noThumb.contains { $0.role == .slider }, "a thin line alone does not justify an adjustable control")
    }

    test("live screen detection: a merged slider contour recovers the rest of its track from pixels") {
        let merged = rect(48, 50, 81, 16)
        let image = pixels { context in
            context.setFillColor(gray: 0.6, alpha: 1)
            context.fill(rect(48, 56, 174, 4))
            context.setFillColor(gray: 0.11, alpha: 1)
            context.fillEllipse(in: rect(113, 50, 16, 16))
        }
        let result = LiveScreenDetection.classify(lines: [], contours: [Contour(merged, .other)], pixels: image, frame: frame)
        let slider = result.first(where: { $0.role == .slider })?.slider
        check(slider != nil, "track and thumb in a single contour")
        check(abs((slider?.end.x ?? 0) - rect(221, 0, 1, 1).minX) <= 2, "track extends past the merged contour")
        check(abs((slider?.thumb.x ?? 0) - rect(121, 0, 1, 1).minX) <= 2, "thumb comes from the wider part")
    }

    test("live screen detection: a quiet slider needs thumb pixels above and below both rails") {
        @MainActor func sample(drawThumb: Bool) -> [LiveScreenObservation] {
            let image = pixels { context in
                context.setFillColor(gray: 0.95, alpha: 1)
                context.fill(frame)
                context.setFillColor(gray: 0.72, alpha: 1)
                context.fill(rect(56, 79, 212, 5))
                context.setFillColor(gray: 0.85, alpha: 1)
                context.fill(rect(170, 79, 98, 5))
                if drawThumb {
                    context.setFillColor(gray: 1, alpha: 1)
                    context.fillEllipse(in: rect(160, 73, 20, 17))
                }
            }
            return LiveScreenDetection.classify(lines: [], contours: [], pixels: image, frame: frame)
        }

        let slider = sample(drawThumb: true).first { $0.role == .slider }
        check(slider?.hitRect?.contains(CGPoint(x: rect(170, 82, 1, 1).minX,
                                               y: rect(170, 82, 1, 1).minY)) == true,
              "the detected hit region includes the thumb")
        if case .approximatePosition(let position) = slider?.value {
            check(abs(position - 0.54) < 0.07, "the position follows the thumb")
        } else {
            check(false, "a slider with no number reports an approximate position")
        }
        check(!sample(drawThumb: false).contains { $0.role == .slider }, "a progress rail is read-only")
    }

    test("live screen detection: an accent focus outline verifies a text field, a plain outline leaves focus unknown") {
        let field = rect(110, 75, 160, 24)
        let label = rect(61, 82, 36, 11)
        let lines = [Text("Name", label), Text("Alex", rect(118, 82, 32, 12))]
        @MainActor func observation(focused: Bool) -> LiveScreenObservation? {
            let picture = pixels { context in
                if focused { context.setStrokeColor(red: 0.1, green: 0.4, blue: 0.95, alpha: 1) }
                else { context.setStrokeColor(gray: 0.25, alpha: 1) }
                context.setLineWidth(3)
                context.stroke(field)
            }
            return LiveScreenDetection.classify(lines: lines, contours: [Contour(field, .rectangle)], pixels: picture,
                                                frame: frame).first { $0.role == .editableText }
        }
        expect(observation(focused: true)?.state.isFocused, true)
        expect(observation(focused: false)?.state.isFocused, nil)
        check(observation(focused: true)?.evidenceRect?.contains(label) == true, "action evidence includes the label")
    }

    test("live screen detection: repeated numeric inputs target the leading text and exclude the unit") {
        let rows: [(y: CGFloat, caption: String, width: CGFloat)] = [(75, "Path length", 78), (105, "Offset distance", 96)]
        let labels = rows.map { Text($0.caption, rect(20, $0.y + 6, $0.width, 11)) }
        for centred in [false, true] {
            let image = pixels(scale: 2) { context in
                let font = CTFontCreateWithName("HelveticaNeue-Medium" as CFString, 14, nil)
                for row in rows {
                    context.setStrokeColor(gray: 0.86, alpha: 1)
                    context.stroke(rect(139, row.y, 125, 24))
                    let text: [(String, CGFloat)] = [(row.caption, 20), ("14.5", centred ? 181 : 147), ("mm", 229)]
                    for (value, x) in text {
                        let styled = CFAttributedStringCreate(nil, value as CFString, [kCTFontAttributeName: font] as CFDictionary)!
                        context.textMatrix = CGAffineTransform(scaleX: 1, y: -1)
                        context.textPosition = rect(x, row.y + 16, 0, 0).origin
                        CTLineDraw(CTLineCreateWithAttributedString(styled), context)
                    }
                }
            }
            let fields = LiveScreenDetection.classify(lines: labels, contours: [], pixels: image, frame: frame,
                                                       originalText: labels).filter { $0.role == .editableText }
            expect(fields.map(\.value), [.text("14.5 mm"), .text("14.5 mm")])
            for field in fields {
                expect(field.state.isFocused, nil)
                if centred {
                    check(field.hitRect == nil, "a centred reading supplies no edit target")
                } else {
                    let centre = CGPoint(x: rect(189, 0, 0, 0).minX, y: field.bounds.midY)
                    let unit = CGPoint(x: rect(233, 0, 0, 0).minX, y: field.bounds.midY)
                    check(field.hitRect?.contains(centre) == true, "the measured leading lane is clickable")
                    check(field.hitRect?.contains(unit) == false, "the unit is outside the hit region")
                }
            }
        }
    }

    test("live screen detection: a faint separated unit corroborates repeated numeric inputs") {
        let rows: [(y: CGFloat, caption: String, width: CGFloat)] = [(75, "Path length", 78), (105, "Offset distance", 96)]
        let labels = rows.map { Text($0.caption, rect(20, $0.y + 6, $0.width, 11)) }
        let font = CTFontCreateWithName("HelveticaNeue-Medium" as CFString, 14, nil)
        let unitFont = CTFontCreateWithName("HelveticaNeue" as CFString, 14, nil)
        for hasUnit in [true, false] {
            let image = pixels(scale: 2) { context in
                func draw(_ name: String, at position: CGPoint, font: CTFont, gray: CGFloat) {
                    let colour = CGColor(red: gray, green: gray, blue: gray, alpha: 1)
                    let attributes = [kCTFontAttributeName: font, kCTForegroundColorAttributeName: colour] as CFDictionary
                    let text = CFAttributedStringCreate(nil, name as CFString, attributes)!
                    context.textMatrix = CGAffineTransform(scaleX: 1, y: -1)
                    context.textPosition = position
                    CTLineDraw(CTLineCreateWithAttributedString(text), context)
                }
                for row in rows {
                    context.setStrokeColor(gray: 0.86, alpha: 1)
                    context.stroke(rect(139, row.y, 125, 24))
                    draw(row.caption, at: rect(20, row.y + 16, 0, 0).origin, font: font, gray: 0.001)
                    draw("14.5", at: rect(147, row.y + 16, 0, 0).origin, font: font, gray: 0.001)
                    if hasUnit { draw("mm", at: rect(229, row.y + 16, 0, 0).origin, font: unitFont, gray: 0.63) }
                }
            }
            let fields = LiveScreenDetection.classify(lines: labels, contours: [], pixels: image, frame: frame,
                                                       originalText: labels).filter { $0.role == .editableText }
            expect(fields.map(\.value), Array(repeating: .text(hasUnit ? "14.5 mm" : "14.5"), count: 2))
            for field in fields {
                check((field.hitRect != nil) == hasUnit, "a hit requires a readable, separately drawn unit")
                if let hit = field.hitRect {
                    check(!hit.contains(CGPoint(x: rect(233, 0, 0, 0).minX, y: field.bounds.midY)),
                          "the unit stays outside the lead input lane")
                }
            }
        }
    }

    test("live screen detection: popup, edit and masked edit have separate roles and values") {
        let popup = rect(110, 19, 108, 28), field = rect(110, 75, 163, 24), secret = rect(110, 126, 150, 24)
        let result = LiveScreenDetection.classify(lines: [
            Text("Format", rect(50, 28, 42, 11)), Text("Letter", rect(121, 28, 45, 12)),
            Text("Name", rect(63, 83, 36, 11)), Text("Alex", rect(119, 82, 28, 12)),
            Text("PIN", rect(75, 134, 23, 11)), Text("••••", rect(119, 134, 28, 12)),
        ], contours: [Contour(popup, .rectangle), Contour(rect(198, 30, 9, 6), .chevron),
                      Contour(field, .rectangle), Contour(secret, .rectangle)], pixels: nil, frame: frame)
        expect(result.first { $0.label == "Format" }?.role, .popUpButton)
        expect(result.first { $0.label == "Format" }?.value, .text("Letter"))
        expect(result.first { $0.label == "Name" }?.role, .editableText)
        expect(result.first { $0.label == "Name" }?.value, .text("Alex"))
        expect(result.first { $0.label == "PIN" }?.role, .passwordEdit)
        expect(result.first { $0.label == "PIN" }?.value, nil)
    }

    test("live screen detection: new popup options belong to their open surface") {
        let panel = rect(95, 48, 140, 108), anchor = rect(101, 22, 100, 24)
        let original = [Text("Small", rect(111, 65, 40, 11)), Text("Large", rect(111, 92, 39, 11))]
        let added = original + [Text("Extra large", rect(111, 118, 68, 11))]
        let options = LiveScreenDetection.classify(lines: added, contours: [], pixels: nil, frame: panel, popupAnchor: anchor)
        let menu = options.first { $0.role == .menu }
        let children = options.filter { $0.role == .menuItem }
        expect(children.map(\.label), ["Small", "Large", "Extra large"])
        expect(children.compactMap(\.parentKey), Array(repeating: menu?.key ?? "", count: 3))
        check(children.allSatisfy { child in child.hitRect.map { child.bounds.contains($0) && panel.contains($0) } == true },
              "option hits stay in their own row and popup")
        let attached = LiveScreenDetection.classify(lines: added, contours: [Contour(panel, .rectangle)],
                                                     pixels: nil, frame: frame, popupAnchor: anchor)
        expect(attached.first { $0.role == .popUpButton }?.state.isExpanded, true)
        expect(attached.first { $0.role == .popUpButton }?.bounds, anchor)
        let plain = LiveScreenDetection.classify(lines: original, contours: [], pixels: nil, frame: panel)
        check(plain.allSatisfy { $0.hitRect == nil }, "matching text in a regular document stays read-only")
    }

    test("live screen detection: a leading down chevron identifies an outlined selector") {
        let opener = rect(139, 75, 125, 24)
        let peer = rect(139, 104, 125, 24)
        let labels = [Text("Profile", rect(20, 82, 46, 11)), Text("Balanced", rect(164, 82, 61, 11)),
                      Text("Speed limit", rect(20, 111, 69, 11))]
        for downward in [true, false] {
            let image = pixels(scale: 2) { context in
                context.setStrokeColor(gray: 0.86, alpha: 1)
                context.stroke(opener)
                context.stroke(peer)
                context.setStrokeColor(gray: 0.35, alpha: 1)
                context.move(to: rect(145, downward ? 85 : 89, 0, 0).origin)
                context.addLine(to: rect(150, downward ? 89 : 85, 0, 0).origin)
                context.addLine(to: rect(155, downward ? 85 : 89, 0, 0).origin)
                context.strokePath()
            }
            let result = LiveScreenDetection.classify(lines: labels, contours: [], pixels: image, frame: frame, originalText: labels)
            let control = result.first { $0.role == .popUpButton }
            if downward {
                expect(control?.label, "Profile")
                expect(control?.value, .text("Balanced"))
                check(control?.hitRect?.contains(rect(150, 87, 0, 0).origin) == true, "the arrow is clickable")
                check(control?.hitRect?.contains(rect(180, 87, 0, 0).origin) == false, "the value is outside the arrow target")
            } else {
                expect(control?.hitRect, nil)
            }
        }
    }

    test("live screen detection: a trailing chevron separates a wide selector from a button") {
        let opener = rect(139, 75, 125, 24)
        let lines = [Text("Profile", rect(44, 82, 46, 11)), Text("Balanced", rect(149, 82, 61, 11))]
        let image = pixels(scale: 2) { context in
            context.setStrokeColor(gray: 0.86, alpha: 1)
            context.stroke(opener)
            context.setStrokeColor(gray: 0.18, alpha: 1)
            context.move(to: rect(247, 85, 0, 0).origin)
            context.addLine(to: rect(252, 89, 0, 0).origin)
            context.addLine(to: rect(257, 85, 0, 0).origin)
            context.strokePath()
        }
        let result = LiveScreenDetection.classify(lines: lines, contours: [Contour(opener, .rectangle)],
                                                   pixels: image, frame: frame, originalText: lines)
        let control = result.first { $0.role == .popUpButton }
        expect(control?.label, "Profile")
        expect(control?.value, .text("Balanced"))
        check(control?.hitRect.map { opener.contains($0) && $0.contains(rect(252, 87, 0, 0).origin) } == true,
              "the press lands on the measured arrow")
    }

    test("live screen detection: an outlined form reads wide selectors and blank fields without exposing masked text") {
        let selector = rect(142, 40, 280, 30)
        let field = rect(142, 126, 280, 30)
        let labels = [Text("Mode", rect(42, 48, 43, 12)), Text("Detailed", rect(154, 49, 51, 11)),
                      Text("Display name", rect(42, 135, 72, 11))]
        for (chevron, masked) in [(true, false), (true, true), (false, false)] {
            let image = pixels(scale: 2) { context in
                context.setFillColor(gray: 0.90, alpha: 1)
                context.fill(frame)
                context.setFillColor(gray: 0.94, alpha: 1)
                context.fill(selector)
                context.setFillColor(gray: 0.98, alpha: 1)
                context.fill(field)
                context.setStrokeColor(gray: 0.66, alpha: 1)
                context.stroke(selector)
                context.stroke(field)
                if chevron {
                    context.setStrokeColor(gray: 0.18, alpha: 1)
                    context.move(to: rect(401, 52, 0, 0).origin)
                    context.addLine(to: rect(407, 57, 0, 0).origin)
                    context.addLine(to: rect(413, 52, 0, 0).origin)
                    context.strokePath()
                }
                if masked {
                    context.setFillColor(gray: 0.12, alpha: 1)
                    for x in [154, 163, 172] { context.fillEllipse(in: rect(CGFloat(x), 138, 5, 5)) }
                }
            }
            let result = LiveScreenDetection.classify(lines: labels, contours: [], pixels: image, frame: frame, originalText: labels)
            let menu = result.first { $0.role == .popUpButton && $0.label == "Mode" }
            let entry = result.first { $0.role == .editableText && field.contains(CGPoint(x: $0.bounds.midX, y: $0.bounds.midY)) }
            expect(menu?.label, chevron ? "Mode" : nil)
            expect(menu?.value, chevron ? .text("Detailed") : nil)
            if let menu, chevron && !masked {
                let value = LiveScreenVisualCaptions.Target(id: 1, observation: menu, component: .value)
                guard let image,
                      let sheet = LiveScreenVisualCaptions.makeSheet(image, frame: frame, targets: [value], protected: []),
                      let tile = sheet.tiles.first else { return check(false, "the measured value supplies an OCR crop") }
                let box = tile.expected.insetBy(dx: 2, dy: 3)
                    .applying(CGAffineTransform(scaleX: 1 / CGFloat(sheet.image.width), y: 1 / CGFloat(sheet.image.height)))
                let reading = LiveScreenAccurateOCR.Line(text: "Detailed view", normalizedBounds: box, confidence: 0.95)
                let correction = LiveScreenVisualCaptions.corrections(in: sheet, reply: [reading]).first
                let refined = correction?.observed(as: menu)
                expect(refined?.displayValue, .text("Detailed view"))
                expect(refined?.value, .text("Detailed"), "the observed raw value still verifies actions")
                var replaced = menu
                replaced.value = .text("Compact")
                check(correction?.observed(as: replaced) == nil, "an older reading cannot overwrite a changed selection")
            }
            expect(entry?.label, chevron && !masked ? "Display name" : nil)
            expect(entry?.value, nil)
            if let target = entry?.hitRect { check(field.contains(target), "click remains inside the blank field") }
        }
    }

    test("live screen detection: a backed list recovers omitted rows and reads each selection") {
        let panel = rect(42, 46, 205, 129)
        let font = CTFontCreateWithName("HelveticaNeue-Medium" as CFString, 15, nil)
        let labels = ["Local", "Remote", "Archive"]
        @MainActor func raster(_ selection: Set<Int>, stripe: Bool = false) -> CGImage? {
            pixels(scale: 2) { context in
                context.setFillColor(gray: 0.92, alpha: 1)
                context.fill(frame)
                context.setFillColor(gray: 1, alpha: 1)
                context.fill(panel)
                context.setFillColor(gray: 0.75, alpha: 1)
                context.fill(rect(42, 70, 205, 1))
                func paintText(_ label: String, at y: CGFloat, gray: CGFloat) {
                    let caption = CFAttributedStringCreate(nil, label as CFString, [
                        kCTFontAttributeName: font,
                        kCTForegroundColorAttributeName: CGColor(gray: gray, alpha: 1)
                    ] as CFDictionary)!
                    context.textMatrix = CGAffineTransform(scaleX: 1, y: -1)
                    context.textPosition = rect(51, y, 0, 0).origin
                    CTLineDraw(CTLineCreateWithAttributedString(caption), context)
                }
                paintText("Places", at: 64, gray: 0.23)
                for (index, label) in labels.enumerated() {
                    let top = 71 + CGFloat(index) * 26
                    let selected = selection.contains(index)
                    if selected {
                        context.setFillColor(red: 0.22, green: 0.45, blue: 0.87, alpha: 1)
                        context.fill(rect(42, top, 205, 26))
                    } else if stripe && index == 0 {
                        context.setFillColor(red: 0.22, green: 0.45, blue: 0.87, alpha: 1)
                        context.fill(rect(42, top + 13, 205, 1))
                    }
                    paintText(label, at: top + 18, gray: selected ? 1 : 0)
                }
            }
        }
        let seed = [Text(labels[0], rect(51, 78, 35, 13))]
        func scan(_ image: CGImage) -> [LiveScreenObservation] {
            LiveScreenDetection.classify(lines: seed, contours: [], pixels: image, frame: frame, originalText: seed)
        }
        guard let before = raster([0]) else { check(false, "could not draw the list"); return }
        let initial = scan(before)
        guard let oldList = initial.first(where: { $0.role == .list }) else { check(false, "initial list was missed"); return }
        let oldRows = initial.filter { $0.role == .listItem }
        expect(oldRows.map(\.state.isSelected), [true, false, false])
        let selections: [Set<Int>] = [[0, 2], [0, 1]]
        for selection in selections {
            guard let image = raster(selection) else { check(false, "could not draw the updated list"); return }
            let fresh = scan(image)
            let updated = LiveScreenListRows.recoverKnown(oldList, rows: oldRows, image: image, frame: frame) ?? []
            for result in [fresh, updated] {
                let list = result.first { $0.role == .list }
                let rows = result.filter { $0.role == .listItem }
                expect(list?.multiSelect, true)
                expect(rows.count, 3)
                expect(rows.map(\.state.isSelected), labels.indices.map { Optional(selection.contains($0)) })
                check(rows.allSatisfy { $0.hitRect.map($0.bounds.contains) == true && $0.parentKey == list?.key },
                      "each measured row has a pointer route within the list")
            }
            expect(updated.first?.key, oldList.key)
            expect(updated.dropFirst().map(\.label), oldRows.map(\.label))
        }
        guard let thin = raster([], stripe: true) else { check(false, "could not draw the thin stripe"); return }
        check(!scan(thin).contains { $0.state.isSelected == true }, "a thin colored rule does not select a row")
    }

    test("live screen detection: visible list rows with zero or one selected keep capability unknown") {
        let list = rect(45, 50, 180, 100)
        let lines = [Text("Mercury", rect(60, 58, 48, 12)), Text("Venus", rect(60, 85, 39, 12)), Text("Earth", rect(60, 112, 32, 12))]
        let outlines = [Contour(list, .rectangle)]
        let empty = pixels { context in
            context.setFillColor(gray: 0.76, alpha: 1)
            context.fill(rect(46, 78, 178, 1))
            context.fill(rect(46, 105, 178, 1))
        }
        let result = LiveScreenDetection.classify(lines: lines, contours: outlines, pixels: empty, frame: frame)
        let group = result.first { $0.role == .list }
        let rows = result.filter { $0.role == .listItem }
        expect(rows.map(\.label), ["Mercury", "Venus", "Earth"])
        check(rows.allSatisfy { $0.parentKey == group?.key && $0.hitRect != nil && $0.state.isSelected == nil },
              "dividers ground actions without inventing selection state")
        expect(group?.multiSelect, nil)

        let oneSelected = pixels { context in
            context.setFillColor(red: 0.18, green: 0.37, blue: 0.88, alpha: 1)
            context.fill(rect(46, 80, 178, 22))
        }
        let updated = LiveScreenDetection.classify(lines: lines, contours: outlines, pixels: oneSelected, frame: frame)
        expect(updated.first { $0.role == .list }?.key, group?.key)
        expect(updated.first { $0.role == .list }?.multiSelect, nil)
        expect(updated.filter { $0.state.isSelected == true }.map(\.label), ["Venus"])
        expect(updated.first { $0.label == "Mercury" }?.state.isSelected, nil)
    }

    test("live screen detection: boxed lines without repeated row chrome stay text") {
        let box = rect(45, 50, 180, 100)
        let lines = [Text("Introduction", rect(60, 58, 72, 12)), Text("General notes", rect(60, 85, 81, 12)),
                     Text("More information", rect(60, 112, 109, 12))]
        let image = pixels { context in
            context.setFillColor(gray: 0.76, alpha: 1)
            context.fill(rect(46, 78, 178, 1))
            context.setFillColor(red: 0.18, green: 0.37, blue: 0.88, alpha: 1)
            context.fill(rect(46, 91, 178, 1))
        }
        let result = LiveScreenDetection.classify(lines: lines, contours: [Contour(box, .rectangle)], pixels: image, frame: frame)
        expect(result.map(\.role), [.staticText, .staticText, .staticText])
        check(result.allSatisfy { $0.hitRect == nil && $0.state.isSelected == nil },
              "one separator and a thin accent stroke are insufficient")
    }

    test("live screen detection: a bounded list with two visible selections allows multi-selection") {
        let listRect = rect(45, 50, 180, 100)
        let lines = [Text("Mercury", rect(60, 58, 48, 12)), Text("Venus", rect(60, 85, 39, 12)), Text("Earth", rect(60, 112, 32, 12))]
        let image = pixels { context in
            context.setFillColor(red: 0.18, green: 0.37, blue: 0.88, alpha: 1)
            context.fill(rect(46, 53, 178, 22))
            context.fill(rect(46, 107, 178, 22))
        }
        let result = LiveScreenDetection.classify(lines: lines, contours: [Contour(listRect, .rectangle)], pixels: image, frame: frame)
        expect(result.first { $0.role == .list }?.multiSelect, true)
        expect(result.filter { $0.state.isSelected == true }.map(\.label), ["Mercury", "Earth"])
        expect(result.first { $0.label == "Venus" }?.state.isSelected, nil)
    }

    test("live screen detection: low-contrast button chrome can bound an OCR line") {
        let button = rect(20, 40, 94, 28)
        let image = pixels { context in
            context.setFillColor(gray: 0.16, alpha: 1)
            context.fill(frame)
            context.setFillColor(gray: 0.24, alpha: 1)
            context.fill(button)
        }
        let result = LiveScreenDetection.classify(lines: [
            Text("Apply", rect(49, 48, 36, 12)), Text("Plain text", rect(40, 89, 65, 12)),
        ], contours: [], pixels: image, frame: frame)
        expect(result.first { $0.label == "Apply" }?.role, .button)
        expect(result.first { $0.label == "Plain text" }?.hitRect, nil)
    }
}
