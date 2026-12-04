// SPDX-License-Identifier: GPL-3.0-or-later
import CoreGraphics
import TurnOverCore

func liveScreenPointerEvidenceTests() {
    test("live recognition: the pointer's own posted move can reach the event counter late") {
        let target = CGPoint(x: 73, y: 308)
        func stayed(_ point: CGPoint, counter: UInt32) -> Bool {
            LiveScreenPointerEvidence.stayedAtPostedPoint(point, expected: target, movesBefore: 1195,
                                                          movesNow: counter, postedMoves: 1)
        }
        check(stayed(target, counter: 1195), "the cursor can reach its destination before the counter increments")
        check(stayed(target, counter: 1196), "the delayed update still belongs to the posted move")
        check(!stayed(target, counter: 1197), "an extra movement cancels the hover even at the same location")
        check(!stayed(CGPoint(x: 76, y: 308), counter: 1196), "an unexpected location cancels the hover")
    }

    test("live recognition: a button hover preserves its glyph and the surrounding surface") {
        let frame = CGRect(x: 0, y: 0, width: 76, height: 66)
        let target = CGRect(x: 26, y: 21, width: 24, height: 24)
        for density in [1, 2] {
            guard let before = pointerImage(frame: frame, target: target, density: density),
                  let valid = pointerImage(frame: frame, target: target, density: density, hovered: true),
                  let replaced = pointerImage(frame: frame, target: target, density: density, hovered: true, hasGlyph: false),
                  let obscured = pointerImage(frame: frame, target: target, density: density, hovered: true, changesBackground: true)
            else { check(false, "the fixture renders"); continue }
            check(LiveScreenPointerEvidence.corroborates(before: before, beforeBounds: frame,
                                                         hovered: valid, hoveredBounds: frame, target: target),
                  "a localized hover fill with the original glyph confirms the button-shaped response")
            for invalid in [before, replaced, obscured] {
                check(!LiveScreenPointerEvidence.corroborates(before: before, beforeBounds: frame,
                                                              hovered: invalid, hoveredBounds: frame, target: target),
                      "an unchanged glyph, replacement glyph or altered background cannot confirm a press")
            }
        }
    }

    test("live recognition: a tooltip outside a complete hover cell cannot establish or obscure its proof") {
        let frame = CGRect(x: 0, y: 0, width: 94, height: 84)
        let target = CGRect(x: 28, y: 21, width: 24, height: 24)
        let tooltip = CGRect(x: 28, y: target.maxY + 13, width: 50, height: 17)
        for density in [1, 2] {
            guard let before = pointerImage(frame: frame, target: target, density: density),
                  let cellAndTooltip = pointerImage(frame: frame, target: target, density: density, hovered: true, extraMark: tooltip),
                  let tooltipAlone = pointerImage(frame: frame, target: target, density: density, extraMark: tooltip)
            else { check(false, "the fixture renders"); continue }
            let off = LiveScreenPointerEvidence.Sample(image: before, bounds: frame)
            let on = LiveScreenPointerEvidence.Sample(image: cellAndTooltip, bounds: frame)
            let outer = LiveScreenPointerEvidence.Sample(image: tooltipAlone, bounds: frame)
            expect(LiveScreenPointerEvidence.assess(before: off, hovered: on, target: target), .verified(.rectangle))
            expect(LiveScreenPointerEvidence.assess(before: off, hovered: outer, target: target), .refused(.surroundingChange))
            let visibleTip = LiveScreenTooltipEvidence.panel(before: off, hovered: outer, target: target)
            check(visibleTip?.contains(CGPoint(x: tooltip.midX, y: tooltip.midY)) == true,
                  "the new panel can be read separately from any press evidence")
            expect(LiveScreenTooltipEvidence.panel(before: off, hovered: off, target: target), nil)
        }
    }

    test("live recognition: a compact tooltip has room for a short caption") {
        let frame = CGRect(x: 0, y: 0, width: 94, height: 84)
        let target = CGRect(x: 28, y: 21, width: 24, height: 24)
        let tooltip = CGRect(x: 28, y: target.maxY + 13, width: 22, height: 15)
        let square = CGRect(x: tooltip.minX, y: tooltip.minY, width: tooltip.height, height: tooltip.height)
        for density in [1, 2] {
            guard let before = pointerImage(frame: frame, target: target, density: density),
                  let caption = pointerImage(frame: frame, target: target, density: density, extraMark: tooltip),
                  let mark = pointerImage(frame: frame, target: target, density: density, extraMark: square)
            else { check(false, "the fixture renders"); continue }
            let off = LiveScreenPointerEvidence.Sample(image: before, bounds: frame)
            let on = LiveScreenPointerEvidence.Sample(image: caption, bounds: frame)
            let decoration = LiveScreenPointerEvidence.Sample(image: mark, bounds: frame)
            let panel = LiveScreenTooltipEvidence.panel(before: off, hovered: on, target: target)
            check(panel?.contains(CGPoint(x: tooltip.midX, y: tooltip.midY)) == true,
                  "a caption such as Up can have a narrow backing panel")
            expect(LiveScreenTooltipEvidence.panel(before: off, hovered: decoration, target: target), nil)
        }
    }

    test("live recognition: larger rounded hover cells need the same response after leaving and returning") {
        let frame = CGRect(x: 0, y: 0, width: 92, height: 86)
        // Like a toolbar at the window edge, the control has a wider hover cell
        // with spare background even though the largest comparison would be clipped.
        let target = CGRect(x: 17, y: 32, width: 24, height: 21)
        let cell = target.insetBy(dx: -8, dy: -7)
        let highlight = CGPath(roundedRect: cell, cornerWidth: 10, cornerHeight: 10, transform: nil)
        guard let area = LiveScreenPointerEvidence.comparisonCrop(in: frame, around: target) else {
            check(false, "a complete button margin is still visible beside the window edge")
            return
        }
        expect(area.minX, frame.minX)
        expect(LiveScreenPointerEvidence.comparisonCrop(in: frame, around: target.offsetBy(dx: -14, dy: 0)), nil)
        for density in [1, 2] {
            guard let before = pointerImage(frame: frame, target: target, density: density),
                  let hovered = pointerImage(frame: frame, target: target, density: density, highlight: highlight),
                  let moved = pointerImage(frame: frame, target: target, density: density, highlight: highlight, glyphOffset: 5),
                  let obscured = pointerImage(frame: frame, target: target, density: density,
                                              changesBackground: true, highlight: highlight)
            else { check(false, "the fixture renders"); continue }
            let scale = CGFloat(density)
            let pixels = area.applying(CGAffineTransform(scaleX: scale, y: scale)).integral
            let points = pixels.applying(CGAffineTransform(scaleX: 1 / scale, y: 1 / scale))
            let samples = [before, hovered, moved, obscured].compactMap { image in
                image.cropping(to: pixels).map { LiveScreenPointerEvidence.Sample(image: $0, bounds: points) }
            }
            guard samples.count == 4 else { check(false, "the clipped region can be captured"); continue }
            let off = samples[0], on = samples[1]
            expect(LiveScreenPointerEvidence.assess(before: off, hovered: on, target: target),
                   .needsReversal(.highlight))
            expect(LiveScreenPointerEvidence.repeats(before: off, hovered: on, departed: off, reentered: on,
                                                      target: target, response: .highlight), .verified(.highlight))
            expect(LiveScreenPointerEvidence.repeats(before: off, hovered: on, departed: on, reentered: on,
                                                      target: target, response: .highlight), .refused(.didNotRepeat))
            let replaced = samples[2]
            expect(LiveScreenPointerEvidence.assess(before: off, hovered: replaced, target: target),
                   .refused(.unsupportedResponse))
            let unrelated = samples[3]
            expect(LiveScreenPointerEvidence.assess(before: off, hovered: unrelated, target: target),
                   .refused(.surroundingChange))
        }
    }

    test("live recognition: a reversible recolour keeps the original glyph footprint") {
        let frame = CGRect(x: 0, y: 0, width: 92, height: 86)
        let target = CGRect(x: 35, y: 32, width: 22, height: 22)
        for density in [1, 2] {
            guard let before = pointerImage(frame: frame, target: target, density: density),
                  let hovered = pointerImage(frame: frame, target: target, density: density, glyphGrey: 0.40),
                  let moved = pointerImage(frame: frame, target: target, density: density, glyphGrey: 0.40, glyphOffset: 5)
            else { check(false, "the fixture renders"); continue }
            let off = LiveScreenPointerEvidence.Sample(image: before, bounds: frame)
            let on = LiveScreenPointerEvidence.Sample(image: hovered, bounds: frame)
            let replaced = LiveScreenPointerEvidence.Sample(image: moved, bounds: frame)
            expect(LiveScreenPointerEvidence.assess(before: off, hovered: off, target: target), .refused(.noResponse))
            expect(LiveScreenPointerEvidence.assess(before: off, hovered: on, target: target), .needsReversal(.ink))
            expect(LiveScreenPointerEvidence.repeats(before: off, hovered: on, departed: off, reentered: on,
                                                      target: target, response: .ink), .verified(.ink))
            expect(LiveScreenPointerEvidence.repeats(before: off, hovered: on, departed: off, reentered: replaced,
                                                      target: target, response: .ink), .refused(.didNotRepeat))
        }
    }
    test("live recognition: a recolour next to a different surface needs quiet pixels around the glyph") {
        let frame = CGRect(x: 0, y: 0, width: 92, height: 86)
        let target = CGRect(x: 35, y: 32, width: 22, height: 22)
        let outside = CGRect(x: target.maxX + 3, y: target.midY - 2, width: 3, height: 4)
        for density in [1, 2] {
            guard let before = pointerImage(frame: frame, target: target, density: density, panelStartsAt: 66),
                  let hover = pointerImage(frame: frame, target: target, density: density, glyphGrey: 0.40, panelStartsAt: 66),
                  let neighbor = pointerImage(frame: frame, target: target, density: density, glyphGrey: 0.40,
                                              panelStartsAt: 66, extraMark: outside),
                  let moved = pointerImage(frame: frame, target: target, density: density, glyphGrey: 0.40,
                                           glyphOffset: 5, panelStartsAt: 66),
                  let darkBefore = pointerImage(frame: frame, target: target, density: density, panelStartsAt: target.midX),
                  let darkHover = pointerImage(frame: frame, target: target, density: density, glyphGrey: 0.25,
                                               panelStartsAt: target.midX) else { check(false, "the fixture renders"); continue }
            let off = LiveScreenPointerEvidence.Sample(image: before, bounds: frame)
            let on = LiveScreenPointerEvidence.Sample(image: hover, bounds: frame)
            let near = LiveScreenPointerEvidence.Sample(image: neighbor, bounds: frame)
            let replaced = LiveScreenPointerEvidence.Sample(image: moved, bounds: frame)
            let ambiguousBefore = LiveScreenPointerEvidence.Sample(image: darkBefore, bounds: frame)
            let ambiguousHover = LiveScreenPointerEvidence.Sample(image: darkHover, bounds: frame)
            expect(LiveScreenPointerEvidence.assess(before: off, hovered: on, target: target), .needsReversal(.ink))
            expect(LiveScreenPointerEvidence.repeats(before: off, hovered: on, departed: off, reentered: on,
                                                      target: target, response: .ink), .verified(.ink))
            expect(LiveScreenPointerEvidence.assess(before: off, hovered: near, target: target), .refused(.surroundingChange))
            expect(LiveScreenPointerEvidence.assess(before: off, hovered: replaced, target: target), .refused(.surroundingChange))
            expect(LiveScreenPointerEvidence.assess(before: ambiguousBefore, hovered: ambiguousHover, target: target),
                   .refused(.surroundingChange))
        }
    }
}

private func pointerImage(frame: CGRect, target: CGRect, density: Int, hovered: Bool = false,
                          hasGlyph: Bool = true, changesBackground: Bool = false, highlight: CGPath? = nil,
                          glyphGrey: CGFloat = 0.15, glyphOffset: CGFloat = 0,
                          panelStartsAt: CGFloat? = nil, extraMark: CGRect? = nil) -> CGImage? {
    guard let context = CGContext(data: nil, width: Int(frame.width) * density, height: Int(frame.height) * density,
                                  bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
    context.scaleBy(x: CGFloat(density), y: CGFloat(density))
    context.translateBy(x: 0, y: frame.height)
    context.scaleBy(x: 1, y: -1)
    context.setFillColor(gray: changesBackground ? 0.66 : 0.86, alpha: 1)
    context.fill(frame)
    if let panelStartsAt {
        context.setFillColor(gray: 0.49, alpha: 1)
        context.fill(CGRect(x: panelStartsAt, y: frame.minY, width: frame.maxX - panelStartsAt, height: frame.height))
    }
    if let extraMark {
        context.setFillColor(gray: 0.28, alpha: 1)
        context.fill(extraMark)
    }
    if hovered {
        context.setFillColor(gray: 0.61, alpha: 1)
        context.fill(target)
    }
    if let highlight {
        context.setFillColor(gray: 0.61, alpha: 1)
        context.addPath(highlight)
        context.fillPath()
    }
    if hasGlyph {
        context.setFillColor(gray: glyphGrey, alpha: 1)
        context.fill(CGRect(x: target.midX - 4 + glyphOffset, y: target.midY - 4, width: 8, height: 8))
    }
    return context.makeImage()
}
