// SPDX-License-Identifier: GPL-3.0-or-later
import CoreGraphics
import Foundation

/// Corroborates a detector's icon location from the original pixels. A repeated visual
/// pattern can establish a reading item even when the window gives it no button border.
nonisolated package enum LiveScreenGlyphCandidates {
    private struct Glyph {
        let bounds: CGRect
        let ink: CGRect
        let background: LiveScreenPixels.Colour
    }

    package static func read(_ proposals: [LiveScreenControlDetector.Proposal], image: CGImage, frame: CGRect,
                     existing: [LiveScreenObservation]) -> [LiveScreenObservation] {
        let buttons = proposals.lazy.filter {
            $0.role == .button && $0.confidence >= 0.30 && frame.contains($0.bounds)
        }
        let contours = existing.filter { $0.role == .image && $0.visualCandidateRole == nil }
        guard !buttons.isEmpty || !contours.isEmpty,
              let pixels = LiveScreenPixels(image: image, frame: frame) else { return [] }
        let terminalChoices = Dictionary(grouping: existing.filter { $0.keyboardChoiceUsesSpace && $0.parentKey != nil },
                                         by: \.parentKey)
        let textAreas = terminalChoices.values.map { items in items.reduce(CGRect.null) { $0.union($1.bounds) } }
        let grid = textGrid(in: existing)
        var glyphs: [Glyph] = []
        var symbols: [LiveScreenObservation] = []
        let seeds = Array(buttons.prefix(80).map(\.bounds)) + contours.prefix(40).map(\.bounds)
        for proposal in seeds {
            guard !Task.isCancelled else { return [] }
            guard !symbols.contains(where: { LiveScreenControlFusion.overlaps($0.bounds, proposal) }),
                  let mark = LiveScreenSymbol.magnifier(in: proposal, pixels: pixels, frame: frame),
                  grid?.contains(bounds: mark.bounds, ink: mark.ink) != true,
                  !textAreas.contains(where: { $0.contains(center(mark.ink)) }),
                  !existing.contains(where: { obscures(mark.ink, observation: $0) }) else { continue }
            symbols.append(.init(role: .image,
                                 label: String(localized: "magnifier", comment: "The visible shape of an unlabelled icon"),
                                 bounds: mark.bounds, evidenceRect: mark.bounds, visualCandidateRole: .button,
                                 hasIndependentShapeEvidence: true))
        }
        for proposal in buttons.prefix(80) {
            guard !Task.isCancelled else { return [] }
            guard let glyph = glyph(in: proposal.bounds, pixels: pixels),
                  grid?.contains(bounds: glyph.bounds, ink: glyph.ink) != true,
                  !textAreas.contains(where: { $0.contains(center(glyph.ink)) }),
                  !existing.contains(where: { obscures(glyph.ink, observation: $0) }) else { continue }
            glyphs.append(glyph)
        }
        return symbols + glyphs.enumerated().compactMap { index, item in
            // Named symbols still corroborate the toolbar's layout. Omit only their duplicate reading item.
            guard !symbols.contains(where: { $0.bounds.contains(center(item.ink)) }) else { return nil }
            let independentContour = existing.contains { observation in
                observation.role == .image && observation.visualCandidateRole == nil &&
                    LiveScreenControlFusion.overlaps(observation.bounds, item.ink)
            }
            guard independentContour || hasAlignedGroup(around: index, in: glyphs) else { return nil }
            return .init(role: .image, label: "", bounds: item.bounds,
                         evidenceRect: item.bounds, visualCandidateRole: .button)
        }
    }

    private static func center(_ rect: CGRect) -> CGPoint { CGPoint(x: rect.midX, y: rect.midY) }

    private struct TextGrid {
        let cellWidth: CGFloat
        let origin: CGFloat
        let lineStep: CGFloat
        let occupiedRows: ClosedRange<CGFloat>

        func contains(bounds: CGRect, ink: CGRect) -> Bool {
            guard bounds.width <= cellWidth * 3.1, bounds.height <= cellWidth * 1.85 else { return false }
            let y = ink.midY
            let tolerance = cellWidth * 0.42
            guard (occupiedRows.lowerBound - tolerance...occupiedRows.upperBound + tolerance).contains(y) else { return false }
            let offset = y - origin
            return abs(offset - (offset / lineStep).rounded() * lineStep) <= tolerance
        }
    }

    // OCR may miss punctuation and isolated letters in a fixed-pitch bitmap. Follow a repeated
    // baseline only across its observed vertical extent, and keep normal GUI toolbars out of this test.
    private static func textGrid(in observations: [LiveScreenObservation]) -> TextGrid? {
        let text = Array(observations.lazy.compactMap { item -> (width: CGFloat, y: CGFloat)? in
            let length = item.label.count
            guard [.staticText, .heading].contains(item.role), item.bounds.height > 0, length >= 4 else { return nil }
            let width = item.bounds.width / CGFloat(length)
            guard (0.63...1.06).contains(width / item.bounds.height) else { return nil }
            return (width, item.bounds.midY)
        }.prefix(120))
        guard text.count >= 7 else { return nil }
        let cellWidth = text.map(\.width).sorted()[text.count / 2]
        let positions = text.filter { abs($0.width - cellWidth) <= cellWidth * 0.11 }.map(\.y).sorted()
        var rows: [CGFloat] = []
        for y in positions where rows.last.map({ y - $0 > cellWidth * 0.38 }) ?? true { rows.append(y) }
        guard rows.count >= 4 else { return nil }

        let tolerance = cellWidth * 0.26
        var best: TextGrid?
        var bestCount = 0
        for index in 0..<(rows.count - 3) {
            let first = rows[index]
            for next in rows[(index + 1)...] {
                let step = next - first
                if step > cellWidth * 2.12 { break }
                guard step >= cellWidth * 1.55,
                      rows.contains(where: { abs($0 - first - 2 * step) <= tolerance }),
                      let fourth = rows.first(where: { abs($0 - first - 3 * step) <= tolerance }) else { continue }
                let lineStep = (fourth - first) / 3
                let aligned = rows.filter { y in
                    let offset = y - first
                    return abs(offset - (offset / lineStep).rounded() * lineStep) <= tolerance
                }
                guard aligned.count > bestCount, let top = aligned.first, let bottom = aligned.last else { continue }
                bestCount = aligned.count
                best = TextGrid(cellWidth: cellWidth, origin: first, lineStep: lineStep, occupiedRows: top...bottom)
            }
        }
        return best
    }

    private static func obscures(_ ink: CGRect, observation: LiveScreenObservation) -> Bool {
        let rect = observation.hitRect ?? observation.bounds
        if observation.hitRect != nil || observation.role == .progressBar || observation.keyboardChoiceIndex != nil {
            return rect.contains(CGPoint(x: ink.midX, y: ink.midY))
        }
        guard [.staticText, .heading, .passwordEdit].contains(observation.role) else { return false }
        let intersection = rect.intersection(ink)
        return !intersection.isNull && intersection.width * intersection.height >= ink.width * ink.height * 0.40
    }

    private static func glyph(in box: CGRect, pixels: LiveScreenPixels) -> Glyph? {
        let shorter = min(box.width, box.height)
        let longer = max(box.width, box.height)
        guard (10...50).contains(shorter), longer <= shorter * 1.75 else { return nil }
        let cells = 14
        let dx = box.width / CGFloat(cells), dy = box.height / CGFloat(cells)
        func color(_ x: Int, _ y: Int) -> LiveScreenPixels.Colour? {
            pixels.colour(at: CGPoint(x: box.minX + (CGFloat(x) + 0.5) * dx,
                                     y: box.minY + (CGFloat(y) + 0.5) * dy))
        }

        let last = cells - 1
        let border = (0..<cells).flatMap { index in
            [color(index, 0), color(index, last), color(0, index), color(last, index)]
        }.compactMap { $0 }
        func supports(_ color: LiveScreenPixels.Colour) -> Int {
            border.reduce(0) { $0 + ($1.distance(to: color) <= 0.075 ? 1 : 0) }
        }
        guard border.count == cells * 4,
              let base = border.map({ (colour: $0, count: supports($0)) }).max(by: { $0.count < $1.count }),
              base.count >= border.count * 3 / 5 else { return nil }
        let background = base.colour

        var minX = cells, minY = cells, maxX = -1, maxY = -1, marks = 0
        for y in 1..<last {
            for x in 1..<last {
                guard let sample = color(x, y), sample.distance(to: background) >= 0.16 else { continue }
                minX = min(minX, x)
                minY = min(minY, y)
                maxX = max(maxX, x)
                maxY = max(maxY, y)
                marks += 1
            }
        }
        let width = maxX - minX + 1, height = maxY - minY + 1
        guard (8...82).contains(marks), width >= 3, height >= 3,
              abs(minX + maxX - last) <= 4,
              abs(minY + maxY - last) <= 4 else { return nil }
        let ink = CGRect(x: box.minX + CGFloat(minX) * dx, y: box.minY + CGFloat(minY) * dy,
                         width: CGFloat(width) * dx, height: CGFloat(height) * dy)
        return Glyph(bounds: box, ink: ink, background: background)
    }

    private static func hasAlignedGroup(around index: Int, in glyphs: [Glyph]) -> Bool {
        let item = glyphs[index]
        let peers = glyphs.indices.lazy.filter { other in
            guard other != index else { return false }
            let sibling = glyphs[other]
            return sibling.background.distance(to: item.background) <= 0.12 &&
                similarSize(item.bounds, sibling.bounds)
        }
        return peers.filter { alignedHorizontally(item.bounds, glyphs[$0].bounds) }.prefix(2).count == 2 ||
            peers.filter { alignedVertically(item.bounds, glyphs[$0].bounds) }.prefix(2).count == 2
    }

    static func areAlignedPeers(_ a: CGRect, _ b: CGRect) -> Bool {
        similarSize(a, b) && (alignedHorizontally(a, b) || alignedVertically(a, b))
    }

    private static func similarSize(_ a: CGRect, _ b: CGRect) -> Bool {
        (0.60...1.67).contains(b.width / a.width) && (0.60...1.67).contains(b.height / a.height)
    }

    private static func alignedHorizontally(_ a: CGRect, _ b: CGRect) -> Bool {
        let distance = abs(a.midX - b.midX)
        return abs(a.midY - b.midY) <= a.height * 0.26 && (a.width * 0.68...a.width * 4).contains(distance)
    }

    private static func alignedVertically(_ a: CGRect, _ b: CGRect) -> Bool {
        let distance = abs(a.midY - b.midY)
        return abs(a.midX - b.midX) <= a.width * 0.26 && (a.height * 0.68...a.height * 4).contains(distance)
    }
}
