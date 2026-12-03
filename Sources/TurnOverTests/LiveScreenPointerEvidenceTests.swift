// SPDX-License-Identifier: GPL-3.0-or-later
import CoreGraphics
import TurnOverCore

func liveScreenPointerEvidenceTests() {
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
}

private func pointerImage(frame: CGRect, target: CGRect, density: Int, hovered: Bool = false,
                          hasGlyph: Bool = true, changesBackground: Bool = false) -> CGImage? {
    guard let context = CGContext(data: nil, width: Int(frame.width) * density, height: Int(frame.height) * density,
                                  bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
    context.scaleBy(x: CGFloat(density), y: CGFloat(density))
    context.translateBy(x: 0, y: frame.height)
    context.scaleBy(x: 1, y: -1)
    context.setFillColor(gray: changesBackground ? 0.66 : 0.86, alpha: 1)
    context.fill(frame)
    if hovered {
        context.setFillColor(gray: 0.61, alpha: 1)
        context.fill(target)
    }
    if hasGlyph {
        context.setFillColor(gray: 0.15, alpha: 1)
        context.fill(CGRect(x: target.midX - 4, y: target.midY - 4, width: 8, height: 8))
    }
    return context.makeImage()
}
