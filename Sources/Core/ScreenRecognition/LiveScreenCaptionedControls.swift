// SPDX-License-Identifier: GPL-3.0-or-later
import CoreGraphics
import Foundation

/// Separates a recognized caption, selector value, and text input using the pixels of their enclosure.
nonisolated enum LiveScreenCaptionedControls {
    typealias Match = LiveScreenClassicFields.Match
    typealias Line = LiveScreenDetection.TextLine

    static func read(in lines: [LiveScreenDetection.TextLine], excluding excluded: Set<Int>, scan: LiveScreenFormCells,
                     knownSelectors: [CGRect]) -> [Match] {
        var found: [Match] = []
        var used = excluded
        for column in scan.columns(in: lines, excluding: excluded, wide: true).prefix(4) {
            guard !Task.isCancelled else { return [] }
            let selectors = column.compactMap { seed -> Match? in
                guard let arrow = LiveScreenClassicSelectors.trailingArrow(in: seed.box, pixels: scan.pixels) else { return nil }
                return observe(seed, arrow: arrow, lines: lines, excluding: used, scan: scan)
            }
            // A pale inset can be read-only content. An independently verified selector in
            // the same measured column is the additional evidence that these are form cells.
            guard !selectors.isEmpty || knownSelectors.contains(where: { scan.sameColumn($0, column[0].box) }) else { continue }
            found += selectors
            for selection in selectors { used.formUnion(selection.consumedText) }
            for seed in column where !selectors.contains(where: { $0.observation.bounds == seed.box }) {
                guard let reading = observe(seed, arrow: nil, lines: lines, excluding: used, scan: scan) else { continue }
                found.append(reading)
                used.formUnion(reading.consumedText)
            }
        }

        // A selector can have a separate arrow well. Ignore inner rails when they don't
        // enclose the chevron, even if they already enclose the visible text.
        for index in lines.indices.prefix(160) where !used.contains(index) {
            guard !Task.isCancelled else { return [] }
            let caption = lines[index]
            let h = caption.rect.height
            guard (6...24).contains(h), caption.text.count <= 52, caption.text.contains(where: \.isLetter),
                  lines.indices.contains(where: {
                      !used.contains($0) && aligned(lines[$0].rect, after: caption.rect)
                  }) else { continue }
            var selected: Match?
            var inner: CGRect?
            func match(_ box: CGRect) -> Bool {
                guard let arrow = LiveScreenClassicSelectors.trailingArrow(in: box, pixels: scan.pixels),
                      let observation = observe(.init(box: box, caption: index), arrow: arrow,
                                                lines: lines, excluding: used, scan: scan) else { return false }
                selected = observation
                return true
            }
            _ = scan.cell(after: caption.rect, accepting: { box in
                if inner == nil { inner = box }
                return match(box)
            })
            if selected == nil, let inner {
                // An inset seam can occupy more samples than an ordinary vertical rule.
                // The extra region still has to pass the full four-edge measurement.
                let limit = min(scan.frame.maxX - scan.step, inner.maxX + inner.height * 1.45)
                for right in stride(from: inner.maxX + inner.height * 0.25, through: limit, by: scan.step) {
                    if let outer = scan.cell(between: inner.minX, and: right, around: caption.rect.midY),
                       abs(outer.minY - inner.minY) <= scan.step * 2, (0.8...1.5).contains(outer.height / inner.height),
                       match(outer) { break }
                }
            }
            guard let selected else { continue }
            found.append(selected)
            used.formUnion(selected.consumedText)
        }
        return found
    }

    static func inserting(_ matches: [Match], into existing: [LiveScreenObservation], lines: [Line]) -> [LiveScreenObservation] {
        var observations = existing
        let replaceable: Set<Role> = [.button, .popUpButton, .editableText]
        for match in matches {
            let item = match.observation
            let box = item.bounds
            let overlaps = observations.indices.filter { index in
                let other = observations[index]
                let region = other.hitRect ?? other.bounds
                return (other.hitRect != nil || [.slider, .progressBar, .list, .menu].contains(other.role))
                    && box.contains(CGPoint(x: region.midX, y: region.midY))
            }
            guard overlaps.count <= 1, overlaps.allSatisfy({ index in
                let other = observations[index]
                let shared = other.bounds.intersection(box)
                let coverage = shared.width * shared.height / max(1, box.width * box.height, other.bounds.width * other.bounds.height)
                return replaceable.contains(other.role) && other.state.isFocused != true && coverage >= 0.58
            }) else { continue }
            let captions = match.consumedText.map { lines[$0].rect }
            for index in overlaps.reversed() { observations.remove(at: index) }
            observations.removeAll { other in
                (other.role == .staticText && captions.contains(other.bounds)) ||
                    (other.role == .image && item.hitRect?.contains(other.bounds) == true)
            }
            observations.append(item)
        }
        return observations
    }

    private static func aligned(_ value: CGRect, after caption: CGRect) -> Bool {
        let h = caption.height
        return abs(value.midY - caption.midY) <= h * 0.5
            && (4...h * 19).contains(value.minX - caption.maxX)
    }

    private static func observe(_ seed: LiveScreenFormCells.Seed, arrow: CGRect?, lines: [Line], excluding used: Set<Int>,
                                scan: LiveScreenFormCells) -> Match? {
        let box = seed.box
        let caption = lines[seed.caption]
        let h = box.height
        guard !used.contains(seed.caption),
              !lines.indices.contains(where: { index in
                  let other = lines[index].rect
                  return index != seed.caption && !used.contains(index) && aligned(other, after: caption.rect)
                      && other.maxX <= box.minX - scan.step
              }) else { return nil }
        let content = CGRect(x: box.minX + h * 0.09, y: box.minY + h * 0.10,
                             width: (arrow?.minX ?? box.maxX) - box.minX - h * 0.21, height: h * 0.80)
        guard content.width >= h * 1.1 else { return nil }
        let inside = lines.indices.filter { index in
            !used.contains(index) && content.contains(CGPoint(x: lines[index].rect.midX, y: lines[index].rect.midY))
        }.sorted { lines[$0].rect.minX < lines[$1].rect.minX }
        let text = inside.map { lines[$0].text }.joined(separator: " ")
        let local = text.isEmpty ? localValue(in: content, pixels: scan.pixels) : nil
        let value = text.isEmpty ? local?.text : text
        let readable = value?.contains(where: { $0.isLetter || $0.isNumber }) == true
        let field = arrow == nil
        if field {
            guard let fill = insetFill(in: box, pixels: scan.pixels),
                  readable || (inside.isEmpty && isBlank(content, fill: fill, scan: scan)),
                  inside.first.map({ lines[$0].rect.minX - box.minX <= h * 1.15 }) ?? true else { return nil }
        } else {
            guard readable else { return nil }
        }

        let raw = caption.text.trimmingCharacters(in: .punctuationCharacters.union(.whitespaces))
        guard !raw.isEmpty else { return nil }
        let captionArea = caption.rect.insetBy(dx: -2 * scan.step, dy: -2 * scan.step).intersection(scan.frame)
        let reread = localValue(in: captionArea, pixels: scan.pixels)?.text
            .trimmingCharacters(in: .punctuationCharacters.union(.whitespaces))
        let label = reread.flatMap { ($0.count >= raw.count - 1 && $0.count <= raw.count + 3) ? $0 : nil } ?? raw
        let hit = arrow?.insetBy(dx: -2 * scan.step, dy: -2 * scan.step)
            ?? CGRect(x: content.minX, y: content.minY, width: min(content.width, h * 4.5), height: content.height)
        // The caret can blink out. An accent outline around the complete field remains visible while editing.
        let focused = field && scan.pixels.hasFieldFocusRing(in: box)
        var item = LiveScreenObservation(role: field ? .editableText : .popUpButton, label: label, bounds: box, hitRect: hit,
                                         state: .init(isFocused: focused ? true : nil),
                                         value: readable ? value.map(LiveScreenValue.text) : nil,
                                         evidenceRect: box.union(caption.rect), hasIndependentShapeEvidence: true)
        let lowDensity = caption.rect.height / scan.pixels.sampleSpacing <= 14
        let doubtfulEnding = caption.text.reversed().prefix { $0.isPunctuation }.count >= 2
        item.captionNeedsReview = lowDensity || doubtfulEnding || label.caseInsensitiveCompare(raw) != .orderedSame
        // A value omitted by window OCR can still have single-line evidence from the inset's local reading.
        let ink = inside.count == 1 ? lines[inside[0]].rect : local?.inkBounds
        if readable, let ink, content.contains(CGPoint(x: ink.midX, y: ink.midY)) {
            item.valueInkBounds = ink.insetBy(dx: -4 * scan.step, dy: -3 * scan.step).intersection(content)
        }
        return .init(observation: item, consumedText: Set(inside + [seed.caption]))
    }

    private static func localValue(in area: CGRect, pixels: LiveScreenPixels) -> LiveScreenClassicText.ValueReading? {
        let lane = CGRect(x: area.minX, y: area.minY, width: min(area.width, 500 * pixels.sampleSpacing), height: area.height)
        return LiveScreenClassicText.valueReading(in: lane, focused: false, pixels: pixels)
    }

    private static func insetFill(in box: CGRect, pixels: LiveScreenPixels) -> LiveScreenPixels.Colour? {
        let h = box.height
        let columns = [0.33, 0.56, 0.81].map { box.minX + box.width * $0 }
        let inside = columns.compactMap { pixels.colour(at: CGPoint(x: $0, y: box.midY)) }
        let outside = columns.flatMap { x in
            [box.minY - h * 0.15, box.maxY + h * 0.15].compactMap { y in pixels.colour(at: CGPoint(x: x, y: y)) }
        }
        guard let fill = inside.first, let panel = outside.first, inside.count == 3, outside.count == 6,
              fill.chroma <= 0.10, panel.chroma <= 0.12,
              inside.allSatisfy({ $0.distance(to: fill) <= 0.045 }),
              outside.allSatisfy({ $0.distance(to: panel) <= 0.045 }),
              min(fill.r - panel.r, fill.g - panel.g, fill.b - panel.b) >= 0.021 else { return nil }
        return fill
    }

    private static func isBlank(_ area: CGRect, fill: LiveScreenPixels.Colour, scan: LiveScreenFormCells) -> Bool {
        let step = scan.pixels.sampleSpacing
        let inner = area.insetBy(dx: step, dy: step)
        for y in stride(from: inner.minY, to: inner.maxY, by: step) {
            if Task.isCancelled { return false }
            for x in stride(from: inner.minX, to: inner.maxX, by: step) {
                guard scan.colour(x, y).map({ $0.distance(to: fill) <= 0.14 }) == true else { return false }
            }
        }
        return !inner.isEmpty
    }
}
