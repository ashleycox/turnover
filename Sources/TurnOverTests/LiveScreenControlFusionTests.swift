// SPDX-License-Identifier: GPL-3.0-or-later
import CoreGraphics
import TurnOverCore

func liveScreenControlFusionTests() {
    test("live recognition: a detector proposal needs corroborated control geometry") {
        let chrome = CGRect(x: 130, y: 54, width: 12, height: 12)
        let proposal = LiveScreenControlDetector.Proposal(role: .checkBox, bounds: chrome.insetBy(dx: -1, dy: -1), confidence: 0.9)
        let label = CGRect(x: 147, y: 54, width: 35, height: 13)
        let checkedControl = LiveScreenObservation(role: .checkBox, label: "Preview", bounds: chrome.union(label), hitRect: chrome,
                                          state: .init(isChecked: false))
        let uncertain = LiveScreenObservation(role: .checkBox, label: "Sample", bounds: chrome)
        let radio = LiveScreenObservation(role: .radioButton, label: "Preview", bounds: chrome, hitRect: chrome)
        let unrelated = LiveScreenObservation(role: .checkBox, label: "Other", bounds: label, hitRect: label)
        check(LiveScreenControlFusion.corroborated([uncertain, radio, unrelated, checkedControl], by: [proposal]) == [checkedControl],
              "the proposal uses the independent observation's exact hit region, label and selected state")
        check(LiveScreenControlFusion.corroborated([checkedControl], by: []).isEmpty,
              "the model-guided path requires overlapping proposals")
    }

    test("live recognition: a proposal can locate a verified radio group") {
        let left = CGRect(x: 20, y: 34, width: 14, height: 14)
        let right = left.offsetBy(dx: 65, dy: 0)
        let studio = LiveScreenObservation(role: .radioButton, label: "Studio", bounds: left, hitRect: left,
                                           state: .init(isChecked: true), parentKey: "preset")
        let field = LiveScreenObservation(role: .radioButton, label: "Field", bounds: right, hitRect: right,
                                          state: .init(isChecked: false), parentKey: "preset")
        let proposal = LiveScreenControlDetector.Proposal(role: .radioButton, bounds: right, confidence: 0.48)
        var unrelated = studio
        unrelated.parentKey = "other"
        check(LiveScreenControlFusion.corroborated([studio, field, unrelated], by: [proposal]) == [studio, field],
              "the missed sibling is already visually verified in the same group")
    }

    test("live recognition: an isolated magnifier has a reading hint at both scales") {
        let frame = CGRect(x: 0, y: 0, width: 96, height: 72)
        let hint = CGRect(x: 25, y: 17, width: 31, height: 29)
        let proposal = LiveScreenControlDetector.Proposal(role: .button, bounds: hint, confidence: 0.7)
        for scale: CGFloat in [1, 2] {
            for (paper, ink) in [(0.93, 0.18), (0.17, 0.02)] {
                guard let context = CGContext(data: nil, width: Int(frame.width * scale), height: Int(frame.height * scale),
                                              bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
                    return check(false, "create the symbol image")
                }
                context.translateBy(x: 0, y: frame.height * scale)
                context.scaleBy(x: scale, y: -scale)
                context.setFillColor(gray: paper, alpha: 1)
                context.fill(frame)
                context.setStrokeColor(gray: ink, alpha: 1)
                context.setLineWidth(2)
                context.strokeEllipse(in: CGRect(x: 31, y: 22, width: 15, height: 15))
                guard let ring = context.makeImage() else { return check(false, "draw the unadorned ring") }
                check(LiveScreenGlyphCandidates.read([proposal], image: ring, frame: frame, existing: []).isEmpty,
                      "an isolated ring gives insufficient evidence")
                context.move(to: CGPoint(x: 44.5, y: 35.5))
                context.addLine(to: CGPoint(x: 50, y: 41))
                context.strokePath()
                guard let image = context.makeImage() else { return check(false, "draw the magnifier") }
                let candidates = LiveScreenGlyphCandidates.read([proposal], image: image, frame: frame, existing: [])
                expect(candidates.count, 1)
                expect(candidates.first?.role, .image)
                expect(candidates.first?.visualCandidateRole, .button)
                expect(candidates.first?.hitRect, nil)
                check(candidates.first?.hasIndependentShapeEvidence == true, "the silhouette can support a later hover check")
            }
        }
    }

    test("live recognition: aligned borderless glyphs are readable at both backing scales") {
        let frame = CGRect(x: -25, y: 12, width: 146, height: 104)
        let row = (0..<3).map { CGRect(x: -10 + 27 * $0, y: 27, width: 22, height: 22) }
        let isolated = CGRect(x: 15, y: 72, width: 22, height: 22)
        let other = CGRect(x: 94, y: 27, width: 22, height: 22)
        let boxes = row + [isolated, other]
        let proposals = boxes.map { LiveScreenControlDetector.Proposal(role: .button, bounds: $0, confidence: 0.9) }
        for backing: CGFloat in [1, 2] {
            guard let context = CGContext(data: nil, width: Int(frame.width * backing), height: Int(frame.height * backing),
                                          bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
                return check(false, "create image at backing scale")
            }
            context.translateBy(x: -frame.minX * backing, y: frame.maxY * backing)
            context.scaleBy(x: backing, y: -backing)
            context.setFillColor(gray: 0.90, alpha: 1)
            context.fill(frame)
            context.setFillColor(gray: 0.15, alpha: 1)
            for box in row + [isolated] {
                context.fillEllipse(in: box.insetBy(dx: 5, dy: 5))
            }
            for i in 0..<11 where i % 2 == 0 {
                context.fill(CGRect(x: other.minX + CGFloat(i * 2), y: other.minY, width: 2, height: other.height))
            }
            guard let image = context.makeImage() else { return check(false, "draw model candidates") }
            let found = LiveScreenGlyphCandidates.read(proposals, image: image, frame: frame, existing: [])
            expect(found.map(\.bounds), row)
            check(found.allSatisfy { $0.role == .image && $0.visualCandidateRole == .button &&
                $0.hitRect == nil && $0.evidenceRect == $0.bounds }, "candidates carry current pixel evidence without authorizing input")
            let spoken = LiveScreenObservation(role: .staticText, label: "Heading", bounds: row[0])
            let covered = LiveScreenGlyphCandidates.read(proposals, image: image, frame: frame, existing: [spoken])
            check(!covered.contains { $0.bounds == row[0] }, "a recognized text label is not repeated as a candidate")

            let keyboard = [row[0], row[2]].map { bounds in
                LiveScreenObservation(role: .checkBox, label: "Option", bounds: bounds,
                                      parentKey: "text-choices", keyboardChoiceUsesSpace: true)
            }
            let textChoices = LiveScreenGlyphCandidates.read(proposals, image: image, frame: frame, existing: keyboard)
            check(textChoices.isEmpty, "a known text-toggle area doesn't repeat letters and brackets as glyphs")

            let grid = (0..<4).flatMap { line -> [LiveScreenObservation] in
                let columns = line == 0 ? [69] : [-24, 46]
                return columns.map { column in
                    LiveScreenObservation(role: .staticText, label: "Word",
                                          bounds: CGRect(x: column, y: 30 + 24 * line, width: 52, height: 16))
                }
            }
            let bitmapText = LiveScreenGlyphCandidates.read(proposals, image: image, frame: frame, existing: grid)
            check(bitmapText.isEmpty, "unread fragments on a corroborated character row stay text")
        }
    }

    test("live recognition: thin strokes extend a witnessed toolbar without inventing actions") {
        let frame = CGRect(x: -20, y: 14, width: 300, height: 90)
        let row = (0..<5).map { CGRect(x: 12 + 25 * $0, y: 33, width: 14, height: 14) }
        let detached = CGRect(x: 208, y: 33, width: 14, height: 14)
        let anchors = row.prefix(3).map { ink in
            LiveScreenObservation(role: .image, label: "", bounds: ink, visualCandidateRole: .button, glyphBounds: ink)
        }
        let caption = LiveScreenObservation(role: .staticText, label: "Caption", bounds: row[4])
        for backing: CGFloat in [1, 2] {
            guard let context = CGContext(data: nil, width: Int(frame.width * backing), height: Int(frame.height * backing),
                                          bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
                return check(false, "create the toolbar strip")
            }
            context.translateBy(x: -frame.minX * backing, y: frame.maxY * backing)
            context.scaleBy(x: backing, y: -backing)
            context.setFillColor(gray: 0.2, alpha: 1)
            context.fill(frame)
            context.setStrokeColor(gray: 0.9, alpha: 1)
            context.setLineWidth(1)
            for ink in row + [detached] {
                context.strokeEllipse(in: ink.insetBy(dx: 0.5, dy: 0.5))
                context.move(to: CGPoint(x: ink.midX - 2, y: ink.midY - 4))
                context.addLine(to: CGPoint(x: ink.midX + 2, y: ink.midY + 4))
                context.strokePath()
            }
            guard let image = context.makeImage() else { return check(false, "draw the toolbar marks") }
            let result = LiveScreenGlyphCandidates.read([], image: image, frame: frame, existing: anchors + [caption])
            expect(result.count, 1)
            check(result.first?.glyphBounds?.intersects(row[3]) == true, "the adjacent stroke supplies measured ink")
            expect(result.first?.hitRect, nil)
            expect(result.first?.allowsVisualVerification, false)
        }
    }

    test("live recognition: repeated split arrows are separate read-only pop-up hints") {
        let frame = CGRect(x: -20, y: 14, width: 180, height: 90)
        let row = (0..<3).map { CGRect(x: 12 + 35 * $0, y: 33, width: 15, height: 14) }
        let anchors = row.map { ink in
            LiveScreenObservation(role: .image, label: "", bounds: ink, visualCandidateRole: .button, glyphBounds: ink)
        }
        for backing: CGFloat in [1, 2] {
            guard let context = CGContext(data: nil, width: Int(frame.width * backing), height: Int(frame.height * backing),
                                          bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
                return check(false, "create the split toolbar")
            }
            context.translateBy(x: -frame.minX * backing, y: frame.maxY * backing)
            context.scaleBy(x: backing, y: -backing)
            context.setFillColor(gray: 0.90, alpha: 1)
            context.fill(frame)
            context.setFillColor(gray: 0.14, alpha: 1)
            for ink in row { context.fillEllipse(in: ink) }
            let centers = row.map { CGPoint(x: $0.midX + 17.5, y: $0.midY) }
            for (index, point) in centers.enumerated() {
                for y in 0..<4 {
                    let dx = CGFloat(3 - y)
                    let y = point.y + CGFloat(y) - 1
                    context.fill(CGRect(x: point.x - dx, y: y, width: 1, height: 1))
                    context.fill(CGRect(x: point.x + dx, y: y, width: 1, height: 1))
                }
                guard let image = context.makeImage() else { return check(false, "draw the toolbar arrows") }
                let result = LiveScreenGlyphCandidates.read([], image: image, frame: frame, existing: anchors)
                    .filter { $0.visualCandidateRole == .popUpButton }
                expect(result.count, index == 2 ? 3 : 0)
                check(result.allSatisfy { item in
                    item.role == .image && item.hitRect == nil && !item.allowsVisualVerification &&
                        centers.contains { item.bounds.contains($0) }
                }, "each separate chevron provides only reading evidence")
            }
        }
    }

    test("live recognition: two independent icons anchor a read-only toolbar neighbour") {
        let frame = CGRect(x: -25, y: 12, width: 140, height: 96)
        let marks = (0..<4).map { CGRect(x: -8 + 24 * $0, y: 29, width: 12, height: 12) }
        let away = CGRect(x: 37, y: 72, width: 12, height: 12)
        let witnessed = marks.map { ink in
            LiveScreenObservation(role: .image, label: "", bounds: ink.insetBy(dx: -5, dy: -5),
                                  visualCandidateRole: .button, glyphBounds: ink)
        }
        let anchors = Array(witnessed.prefix(2))
        let label = LiveScreenObservation(role: .staticText, label: "Caption", bounds: marks[3])
        for backing: CGFloat in [1, 2] {
            guard let context = CGContext(data: nil, width: Int(frame.width * backing), height: Int(frame.height * backing),
                                          bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
                return check(false, "create image at backing scale")
            }
            context.translateBy(x: -frame.minX * backing, y: frame.maxY * backing)
            context.scaleBy(x: backing, y: -backing)
            context.setFillColor(gray: 0.90, alpha: 1)
            context.fill(frame)
            context.setFillColor(gray: 0.13, alpha: 1)
            for ink in marks + [away] { context.fillEllipse(in: ink) }
            guard let image = context.makeImage() else { return check(false, "draw toolbar at backing scale") }

            let found = LiveScreenGlyphCandidates.read([], image: image, frame: frame,
                                                       existing: anchors + [label], observedMarks: marks + [away])
            expect(found.count, 1)
            if let item = found.first, let ink = item.glyphBounds {
                check(ink.intersects(marks[2]), "contrasting pixels identify the third mark")
                check(item.bounds.contains(ink), "the estimated toolbar cell contains the measured glyph")
                expect(item.evidenceRect, ink)
                expect(item.hitRect, nil)
                check(!item.allowsVisualVerification, "layout supplies reading evidence only")
            }
            var result = anchors + found + [label]
            LiveScreenToolbarLayout.group(&result)
            let toolbar = result.first { $0.role == .toolBar }
            check(toolbar != nil, "the repeated items have a toolbar container")
            expect(result.filter { $0.parentKey != nil }.count, 3)
            expect(result.first { $0.role == .staticText }?.parentKey, nil)
            let key = toolbar?.key
            LiveScreenToolbarLayout.group(&result)
            expect(result.filter { $0.role == .toolBar }.map(\.key), [key])

            let oneAnchor = LiveScreenGlyphCandidates.read([], image: image, frame: frame,
                                                           existing: Array(anchors.prefix(1)), observedMarks: marks)
            check(oneAnchor.isEmpty, "shapes with one witness cannot establish toolbar items")

            let neighbours = anchors + [witnessed[3]]
            let gap = LiveScreenGlyphCandidates.read([], image: image, frame: frame, existing: neighbours)
            expect(gap.count, 1)
            check(gap.first?.glyphBounds?.intersects(marks[2]) == true, "the intervening cell needs visible ink")
            check(gap.first?.allowsVisualVerification == false, "the measured mark cannot start a pointer check")
            let labelledGap = LiveScreenObservation(role: .staticText, label: "Caption", bounds: marks[2])
            check(LiveScreenGlyphCandidates.read([], image: image, frame: frame, existing: neighbours + [labelledGap]).isEmpty,
                  "an observed caption takes precedence in an expected cell")
        }
    }

    test("live recognition: a measured interior rail does not promote chart marks into controls") {
        let frame = CGRect(x: 0, y: 0, width: 800, height: 500)
        let marks = (0..<4).map { CGRect(x: 531, y: 185 + 26 * $0, width: 14, height: 14) }
        let contour = LiveScreenObservation(role: .image, label: "", bounds: marks[1])
        for scale: CGFloat in [1, 2] {
            for hasBacking in [true, false] {
                let width = Int(frame.width * scale), height = Int(frame.height * scale)
                guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                              space: CGColorSpaceCreateDeviceRGB(),
                                              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
                    return check(false, "create image at backing scale")
                }
                context.translateBy(x: 0, y: CGFloat(height))
                context.scaleBy(x: scale, y: -scale)
                context.setFillColor(gray: 0.48, alpha: 1)
                context.fill(frame)
                if hasBacking {
                    context.setFillColor(gray: 0.30, alpha: 1)
                    context.fill(CGRect(x: 523, y: 182, width: 30, height: 112))
                }
                context.setFillColor(gray: 0.81, alpha: 1)
                for mark in marks { context.fillEllipse(in: mark) }
                guard let image = context.makeImage() else { return check(false, "draw aligned marks") }
                let found = LiveScreenGlyphCandidates.read([], image: image, frame: frame, existing: [contour])
                expect(found.count, hasBacking ? 4 : 0)
                check(found.allSatisfy { $0.glyphBounds != nil && $0.hitRect == nil && $0.allowsVisualVerification },
                      "a measured rail can request verification while every control still has no hit region")
            }
        }
    }

}
