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

}
