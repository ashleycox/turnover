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
                     existing: [LiveScreenObservation], observedMarks: [CGRect] = []) -> [LiveScreenObservation] {
        let buttons = proposals.lazy.filter {
            $0.role == .button && $0.confidence >= 0.30 && frame.contains($0.bounds)
        }
        let contours = existing.filter { $0.role == .image && $0.visualCandidateRole == nil }
        let knownGlyph = existing.contains { $0.visualCandidateRole == .button && $0.glyphBounds != nil }
        guard !buttons.isEmpty || !contours.isEmpty || !observedMarks.isEmpty || knownGlyph,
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
                                 hasIndependentShapeEvidence: true, glyphBounds: mark.ink))
        }
        for proposal in buttons.prefix(80) {
            guard !Task.isCancelled else { return [] }
            guard let glyph = glyph(in: proposal.bounds, pixels: pixels),
                  grid?.contains(bounds: glyph.bounds, ink: glyph.ink) != true,
                  !textAreas.contains(where: { $0.contains(center(glyph.ink)) }),
                  !existing.contains(where: { obscures(glyph.ink, observation: $0) }) else { continue }
            glyphs.append(glyph)
        }
        let supported: [LiveScreenObservation] = glyphs.enumerated().compactMap { index, item in
            // Named symbols still corroborate the toolbar's layout. Omit only their duplicate reading item.
            guard !symbols.contains(where: { $0.bounds.contains(center(item.ink)) }) else { return nil }
            let independentContour = existing.contains { observation in
                observation.role == .image && observation.visualCandidateRole == nil &&
                    LiveScreenControlFusion.overlaps(observation.bounds, item.ink)
            }
            guard independentContour || hasAlignedGroup(around: index, in: glyphs) else { return nil }
            return .init(role: .image, label: "", bounds: item.bounds,
                         evidenceRect: item.bounds, visualCandidateRole: .button, glyphBounds: item.ink)
        }
        let recognized = symbols + supported
        let marks = observedMarks + contours.prefix(40).map(\.bounds)
        let related = relatedMarks(marks, in: pixels, frame: frame, grid: grid,
                                   obscuredAreas: textAreas, existing: existing, recognized: recognized)
        let rail = readRail(from: contours, pixels: pixels, frame: frame, grid: grid,
                            existing: existing + recognized + related)
        let candidates = recognized + related + rail
        let thinStrokes = LiveScreenToolbarInk.read(in: image, frame: frame, known: existing + candidates,
                                                    contours: contours.prefix(40).map(\.bounds)) { ink in
            grid?.contains(bounds: ink, ink: ink) != true &&
                !textAreas.contains(where: { $0.contains(center(ink)) }) &&
                !existing.contains(where: { obscures(ink, observation: $0) })
        }
        let visual = candidates + thinStrokes
        // Verify otherwise missed contours against the original glyph before looking for the strip.
        // A contour without a corroborated strip contributes no extra reading stop.
        let peripheral = observedMarks.compactMap { rect -> LiveScreenObservation? in
            let margin = min(6, max(3, max(rect.width, rect.height) * 0.11))
            guard let mark = glyph(in: rect.insetBy(dx: -margin, dy: -margin), pixels: pixels, maximumSize: 74),
                  grid?.contains(bounds: mark.bounds, ink: mark.ink) != true,
                  !textAreas.contains(where: { $0.contains(center(mark.ink)) }),
                  !existing.contains(where: { obscures(mark.ink, observation: $0) }) else { return nil }
            return .init(role: .image, label: "", bounds: mark.bounds, visualCandidateRole: .button, glyphBounds: mark.ink)
        }
        // The interior rail starts from one contour. Its inferred neighbours can be examined on
        // hover. They do not count as independently found marks for a direct input route.
        let exploratory = rail.map { item -> LiveScreenObservation in
            var copy = item
            copy.allowsVisualVerification = false
            return copy
        }
        let buttonsOnStrip = LiveScreenToolbarButtons.buttons(in: existing + recognized + related + thinStrokes + peripheral + exploratory,
                                                              pixels: pixels, frame: frame)
        return visual.filter { item in
            guard let ink = item.glyphBounds else { return true }
            return !buttonsOnStrip.contains { $0.hitRect.map { LiveScreenControlFusion.overlaps($0, ink) } == true }
        } + buttonsOnStrip
    }

    private static func relatedMarks(_ marks: [CGRect], in pixels: LiveScreenPixels, frame: CGRect, grid: TextGrid?,
                                     obscuredAreas: [CGRect], existing: [LiveScreenObservation],
                                     recognized: [LiveScreenObservation]) -> [LiveScreenObservation] {
        let existingGlyphs = existing.lazy.filter { $0.visualCandidateRole == .button && $0.allowsVisualVerification }
        func overlapsMark(_ a: CGRect, _ b: CGRect) -> Bool {
            a.insetBy(dx: -2, dy: -2).contains(center(b)) && b.insetBy(dx: -2, dy: -2).contains(center(a))
        }
        var anchors: [CGRect] = []
        for box in (recognized + Array(existingGlyphs)).compactMap(\.glyphBounds) {
            if !anchors.contains(where: { overlapsMark($0, box) }) { anchors.append(box) }
            if anchors.count >= 70 { break }
        }
        guard anchors.count >= 2 else { return [] }
        var ink = anchors
        let cells = LiveScreenToolbarLayout.unoccupiedCells(between: anchors)
        for mark in marks.map({ $0.insetBy(dx: -3, dy: -3) }) + cells {
            guard !Task.isCancelled else { return [] }
            guard frame.contains(mark), !ink.contains(where: { overlapsMark($0, mark) }),
                  let shape = glyph(in: mark, pixels: pixels),
                  !existing.contains(where: { obscures(shape.ink, observation: $0) }),
                  grid?.contains(bounds: shape.bounds, ink: shape.ink) != true,
                  !obscuredAreas.contains(where: { $0.contains(center(shape.ink)) }),
                  !ink.contains(where: { overlapsMark($0, shape.ink) }) else { continue }
            ink.append(shape.ink)
            if ink.count >= anchors.count + 60 { break }
        }
        var output: [LiveScreenObservation] = []
        for row in LiveScreenToolbarLayout.runs(for: ink) {
            guard row.members.lazy.filter({ $0 < anchors.count }).prefix(2).count == 2 else { continue }
            for index in row.members where index >= anchors.count {
                let bounds = row.cell(around: ink[index], in: frame)
                output.append(.init(role: .image, label: "", bounds: bounds, evidenceRect: ink[index],
                                    visualCandidateRole: .button, glyphBounds: ink[index], allowsVisualVerification: false))
            }
        }
        return output
    }

    /// A rail inside a viewport may be far from the window's toolbars. Start at an
    /// independently observed contour and measure each neighbouring mark and its backing.
    private static func readRail(from contours: [LiveScreenObservation], pixels: LiveScreenPixels, frame: CGRect,
                                 grid: TextGrid?, existing: [LiveScreenObservation]) -> [LiveScreenObservation] {
        let interior = frame.insetBy(dx: min(100, frame.width * 0.18), dy: min(95, frame.height * 0.18))
        guard let contour = contours.first(where: { item in
            let rect = item.bounds
            return interior.contains(rect) && (11...28).contains(min(rect.width, rect.height))
                && max(rect.width, rect.height) <= min(rect.width, rect.height) * 1.38
                && grid?.contains(bounds: rect, ink: rect) != true
        }), let first = glyph(in: contour.bounds.insetBy(dx: -3.5, dy: -3.5), pixels: pixels) else { return [] }

        let size = max(first.ink.width, first.ink.height)
        let origin = center(first.ink)
        for horizontal in [true, false] {
            func offset(_ point: CGPoint, along amount: CGFloat, across side: CGFloat = 0) -> CGPoint {
                CGPoint(x: point.x + (horizontal ? amount : side), y: point.y + (horizontal ? side : amount))
            }
            func measure(_ point: CGPoint) -> Glyph? {
                let radius = (size + 7) / 2
                let area = CGRect(x: point.x - radius, y: point.y - radius, width: 2 * radius, height: 2 * radius)
                guard frame.contains(area), let mark = glyph(in: area, pixels: pixels),
                      first.background.distance(to: mark.background) <= 0.11,
                      !existing.contains(where: { obscures(mark.ink, observation: $0) }) else { return nil }
                let midpoint = center(mark.ink)
                let across = horizontal ? midpoint.y - point.y : midpoint.x - point.x
                let extent = max(mark.ink.width, mark.ink.height)
                return abs(across) <= 3 && (size * 0.70...size * 1.35).contains(extent) ? mark : nil
            }
            func sameBacking(_ a: Glyph, _ b: Glyph) -> Bool {
                let midpoint = CGPoint(x: (a.ink.midX + b.ink.midX) / 2, y: (a.ink.midY + b.ink.midY) / 2)
                func contrast(side: CGFloat) -> Double? {
                    guard let inner = pixels.colour(at: offset(midpoint, along: 0, across: size * 0.67 * side)),
                          let outer = pixels.colour(at: offset(midpoint, along: 0, across: size * 1.20 * side)),
                          inner.distance(to: first.background) <= 0.10 else { return nil }
                    return ((outer.r + outer.g + outer.b) - (inner.r + inner.g + inner.b)) / 3
                }
                guard let left = contrast(side: -1), let right = contrast(side: 1) else { return false }
                return abs(left) >= 0.023 && abs(right) >= 0.023 && left.sign == right.sign
            }
            let pitches = stride(from: max(15, size * 1.48), through: min(48, size * 2.54), by: 2)
            for direction: CGFloat in [-1, 1] {
                for distance in pitches {
                    guard !Task.isCancelled else { return [] }
                    guard let second = measure(offset(origin, along: distance * direction)),
                          sameBacking(first, second) else { continue }
                    let next = center(second.ink)
                    let pitch = horizontal ? next.x - origin.x : next.y - origin.y
                    guard (size * 1.38...size * 2.65).contains(abs(pitch)) else { continue }
                    var row = [first, second]
                    for (seed, step) in [(first, -pitch), (second, pitch)] {
                        var previous = seed
                        for index in 1...2 {
                            guard let mark = measure(offset(center(seed.ink), along: step * CGFloat(index))),
                                  sameBacking(previous, mark) else { break }
                            row.append(mark)
                            previous = mark
                        }
                    }
                    guard row.count >= 3 else { continue }
                    // Four marks on the same measured backing can supply a peer during an explicit
                    // hover check. The backing by itself supplies no hit region.
                    let canProbe = row.count >= 4
                    return row.compactMap { mark in
                        guard !existing.contains(where: {
                            $0.visualCandidateRole != nil && $0.bounds.contains(center(mark.ink))
                        }) else { return nil }
                        return .init(role: .image, label: "", bounds: mark.bounds, evidenceRect: mark.ink,
                                     visualCandidateRole: .button, glyphBounds: mark.ink, allowsVisualVerification: canProbe)
                    }
                }
            }
        }
        return []
    }

    /// A small fragment of a diagram can read as zeroes or little O's. A real numeric
    /// caption can sit inside a border, but that border is excluded from this comparison.
    static func isIconFragment(_ line: LiveScreenDetection.TextLine, inside cell: CGRect, pixels: LiveScreenPixels) -> Bool {
        let token = line.text.filter { !$0.isWhitespace }
        guard (1...3).contains(token.count), token.allSatisfy({ "0Oo".contains($0) }),
              (17...44).contains(cell.width), (16...44).contains(cell.height),
              (0.70...1.45).contains(cell.width / cell.height),
              line.rect.width <= cell.width * 0.63, line.rect.height <= cell.height * 0.55 else { return false }
        let inset = max(2.2, min(cell.width, cell.height) * 0.115)
        let inside = cell.insetBy(dx: inset, dy: inset)
        guard inside.intersects(line.rect) else { return false }
        let caption = line.rect.insetBy(dx: -0.5, dy: -0.5)
        let count = 16
        let dx = inside.width / CGFloat(count), dy = inside.height / CGFloat(count)
        var samples: [(point: CGPoint, color: LiveScreenPixels.Colour)] = []
        for row in 2..<(count - 2) {
            let y = inside.minY + (CGFloat(row) + 0.5) * dy
            for column in 2..<(count - 2) {
                let x = inside.minX + (CGFloat(column) + 0.5) * dx
                let point = CGPoint(x: x, y: y)
                if let color = pixels.colour(at: point) { samples.append((point, color)) }
            }
        }
        guard samples.count == (count - 4) * (count - 4) else { return false }
        // The modal field colour is more reliable than a corner, which may fall on a diagram line.
        let surrounding = samples.filter { !caption.contains($0.point) }
        let palette = surrounding.enumerated().compactMap { $0.offset.isMultiple(of: 4) ? $0.element.color : nil }
        guard let base = palette.first(where: { color in
            surrounding.lazy.filter { $0.color.distance(to: color) <= 0.065 }.prefix(surrounding.count / 2 + 1).count
                > surrounding.count / 2
        }) else { return false }
        let ink = surrounding.filter { $0.color.distance(to: base) >= 0.18 }.map(\.point)
        func spans(_ samples: [CGPoint], along axis: (CGPoint) -> CGFloat, length: CGFloat) -> Bool {
            guard samples.count >= 4 else { return false }
            let positions = samples.map(axis)
            guard let first = positions.min(), let last = positions.max() else { return false }
            return last - first >= length
        }
        let above = ink.filter { $0.y < caption.minY }, below = ink.filter { $0.y > caption.maxY }
        let beside = ink.filter { $0.x < caption.minX || $0.x > caption.maxX }
        return spans(above, along: \.x, length: inside.width * 0.42)
            && spans(below, along: \.x, length: inside.width * 0.42)
            && spans(beside, along: \.y, length: inside.height * 0.46)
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

    private static func glyph(in box: CGRect, pixels: LiveScreenPixels, maximumSize: CGFloat = 50) -> Glyph? {
        let shorter = min(box.width, box.height)
        let longer = max(box.width, box.height)
        guard (10...maximumSize).contains(shorter), longer <= shorter * 1.75 else { return nil }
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
