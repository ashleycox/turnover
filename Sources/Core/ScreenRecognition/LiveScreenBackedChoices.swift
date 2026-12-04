// SPDX-License-Identifier: GPL-3.0-or-later
import CoreGraphics
import Foundation

/// Reads a pointer list from an observed selection band, separate panel backing and repeated rows.
nonisolated enum LiveScreenBackedChoices {
    private struct Scan {
        let pixels: LiveScreenPixels
        let frame: CGRect
        var step: CGFloat { max(0.5, pixels.sampleSpacing) }

        func colour(_ x: CGFloat, _ y: CGFloat) -> LiveScreenPixels.Colour? {
            pixels.colour(at: CGPoint(x: x, y: y))
        }

        func sampleCentre(_ coordinate: CGFloat, origin: CGFloat) -> CGFloat {
            origin + (floor((coordinate - origin) / step) + 0.5) * step
        }

        func span(_ coordinate: CGFloat, limit: CGFloat, contains: (CGFloat) -> Bool) -> ClosedRange<CGFloat> {
            var start = coordinate
            var end = coordinate
            while coordinate - start < limit, contains(start - step) { start -= step }
            while end - coordinate < limit, contains(end + step) { end += step }
            return (start - step / 2)...(end + step / 2)
        }
    }

    static func read(lines: [LiveScreenDetection.TextLine], excluding: Set<Int>, pixels: LiveScreenPixels,
                     frame: CGRect) -> LiveScreenTextChoices.Match? {
        let scan = Scan(pixels: pixels, frame: frame)
        var examined: [CGRect] = []
        for index in lines.indices.prefix(240) where !excluding.contains(index) {
            guard !Task.isCancelled else { return nil }
            let line = lines[index]
            let text = line.rect
            guard (6...28).contains(text.height), text.width <= text.height * 14,
                  line.text.contains(where: \.isLetter), !examined.contains(where: { $0.intersects(text) }) else { continue }
            for offset in [0.85, 3.0] {
                let x = text.maxX + text.height * offset
                guard let accent = scan.colour(x, text.midY), accent.chroma >= 0.27,
                      let panel = backing(near: text, sample: x, accent: accent, scan: scan) else { continue }
                examined.append(panel.bounds)
                if let result = choices(in: panel, scan: scan, lines: lines) { return result }
                if examined.count >= 4 { break }
            }
            if examined.count >= 4 { break }
        }
        return nil
    }

    private struct Panel {
        let bounds: CGRect
        let band: CGRect
        let accent: LiveScreenPixels.Colour
        let fill: LiveScreenPixels.Colour
        let adjacent: Bool
    }

    private static func backing(near label: CGRect, sample x: CGFloat, accent: LiveScreenPixels.Colour, scan: Scan) -> Panel? {
        func run(at x: CGFloat, startingRow y: CGFloat) -> ClosedRange<CGFloat> {
            scan.span(y, limit: label.height * 22) { row in
                scan.colour(x, row).map { $0.distance(to: accent) <= 0.075 } == true
            }
        }
        let initial = run(at: x, startingRow: label.midY)
        let mightCoverMoreRows = initial.upperBound - initial.lowerBound > label.height * 3.35
        let column = mightCoverMoreRows ? scan.sampleCentre(x, origin: scan.frame.minX) : x
        let vertical = mightCoverMoreRows
            ? run(at: column, startingRow: scan.sampleCentre(label.midY, origin: scan.frame.minY)) : initial
        let runHeight = vertical.upperBound - vertical.lowerBound
        guard runHeight >= label.height * 1.35 else { return nil }
        let y = vertical.lowerBound + (mightCoverMoreRows ? label.height * 0.30 : runHeight * 0.14)
        let horizontal = scan.span(column, limit: min(900, scan.frame.width * 0.84)) { column in
            scan.colour(column, y).map { $0.distance(to: accent) <= 0.075 } == true
        }
        let left = horizontal.lowerBound
        let width = horizontal.upperBound - left
        let right = horizontal.upperBound
        guard let pitch = pitch(of: vertical, near: label, left: left, right: right, accent: accent, scan: scan) else { return nil }
        guard width >= max(pitch * 3, label.width + pitch), left <= label.minX, label.minX - left <= pitch * 0.6,
              scan.frame.contains(CGPoint(x: right, y: y)) else { return nil }
        let quiet = [0.39, 0.63, 0.82].map { left + width * $0 }
        let outside = max(scan.step, pitch * 0.11)
        let middle = (vertical.lowerBound + vertical.upperBound) / 2
        let extent = scan.span(middle, limit: min(scan.frame.height * 0.58, pitch * 18)) { row in
            // Require distinct panel edges on both sides, including outside the selected row.
            guard let colour = scan.colour(quiet[1], row), let a = scan.colour(left - outside, row),
                  let b = scan.colour(right + outside, row), a.distance(to: b) <= 0.075,
                  min(a.distance(to: colour), b.distance(to: colour)) >= 0.026 else { return false }
            return quiet.allSatisfy { scan.colour($0, row).map { $0.distance(to: colour) <= 0.06 } == true }
        }
        guard let fill = [vertical.upperBound + 2 * scan.step, vertical.lowerBound - 2 * scan.step].compactMap({ row in
            extent.contains(row) ? scan.colour(quiet[1], row) : nil
        }).first(where: { $0.chroma <= 0.12 && $0.distance(to: accent) >= 0.24 }) else { return nil }
        let top = extent.lowerBound
        let height = extent.upperBound - top
        let band = CGRect(x: left, y: vertical.lowerBound, width: width, height: pitch)
        let bounds = CGRect(x: left, y: top, width: width, height: height)
        guard (pitch * 3...pitch * 19).contains(height), scan.frame.contains(bounds),
              bounds.contains(band) else { return nil }
        return Panel(bounds: bounds, band: band, accent: accent, fill: fill, adjacent: runHeight >= pitch * 1.6)
    }

    private static func pitch(of run: ClosedRange<CGFloat>, near label: CGRect, left: CGFloat, right: CGFloat,
                              accent: LiveScreenPixels.Colour, scan: Scan) -> CGFloat? {
        let height = run.upperBound - run.lowerBound
        if height <= label.height * 3.35 { return height }
        // Adjacent selected rows can share one uninterrupted fill. The gaps between their
        // foreground glyphs still show the row cadence (GTK guest replay, 4 Dec 2026).
        let start = max(left + scan.step * 2, label.minX - label.height * 0.55)
        let end = min(right - scan.step * 2, start + label.height * 17)
        guard end > start + label.height else { return nil }
        let columns = Array(stride(from: start, to: end, by: scan.step))
        var spans: [ClosedRange<CGFloat>] = []
        for y in stride(from: run.lowerBound + scan.step, to: run.upperBound - scan.step, by: scan.step) {
            guard !Task.isCancelled else { return nil }
            let ink = columns.lazy.filter { x in scan.colour(x, y).map { $0.distance(to: accent) >= 0.25 } == true }
            guard ink.prefix(3).count == 3 else { continue }
            if let last = spans.last, y - last.upperBound <= max(label.height * 0.28, scan.step * 2) {
                spans[spans.count - 1] = last.lowerBound...y
            } else { spans.append(y...y) }
        }
        let glyphs = spans.filter { $0.upperBound - $0.lowerBound >= max(scan.step * 2, label.height * 0.30) }
        guard (2...12).contains(glyphs.count) else { return nil }
        let pitch = height / CGFloat(glyphs.count)
        guard (label.height * 1.35...label.height * 3.35).contains(pitch),
              glyphs.enumerated().allSatisfy({ index, ink in
                  let expected = run.lowerBound + (CGFloat(index) + 0.5) * pitch
                  let middle = (ink.lowerBound + ink.upperBound) / 2
                  return abs(middle - expected) <= pitch * 0.25 && ink.upperBound - ink.lowerBound <= pitch * 0.70
              }) else { return nil }
        return pitch
    }

    private static func choices(in panel: Panel, scan: Scan, lines: [LiveScreenDetection.TextLine]) -> LiveScreenTextChoices.Match? {
        let box = panel.bounds
        let pitch = panel.band.height
        let columns = [0.42, 0.64, 0.86].map { box.minX + box.width * $0 }
        let first = min(panel.band.minY, box.minY + pitch * 1.45)
        let divider = stride(from: box.minY + pitch * 0.55, to: first, by: scan.step).first { y in
            columns.allSatisfy { x in
                guard let rail = scan.colour(x, y), let preceding = scan.colour(x, y - 2 * scan.step) else { return false }
                return rail.chroma <= 0.13 && rail.distance(to: panel.fill) >= 0.10
                    && preceding.distance(to: panel.fill) <= 0.06
            }
        }
        let bodyTop = divider.map { min($0 + scan.step, panel.band.minY) } ?? box.minY
        let body = CGRect(x: box.minX, y: bodyTop, width: box.width, height: box.maxY - bodyTop)
        let laneWidth = min(body.width, 450 * scan.pixels.sampleSpacing)
        let lane = CGRect(x: body.minX, y: body.minY, width: laneWidth, height: body.height)
        let selected = CGRect(x: body.minX, y: panel.band.minY, width: laneWidth, height: pitch)
        guard lane.contains(selected), !Task.isCancelled else { return nil }
        var rows = LiveScreenClassicText.readRows(in: lane, selected: selected, pixels: scan.pixels)
        var recaptured: [CGRect] = []
        let firstRow = selected.minY - floor((selected.minY - lane.minY + scan.step) / pitch) * pitch
        let missing = stride(from: firstRow, to: lane.maxY - pitch + scan.step, by: pitch).filter { y in
            !rows.contains { (y..<(y + pitch)).contains($0.rect.midY) }
        }
        for y in missing.prefix(4) {
            // Packing all rows can drop short isolated words. Reread the empty strip at the
            // already measured pitch so OCR cannot join this caption to the next one.
            let row = CGRect(x: lane.minX, y: y, width: lane.width, height: pitch).intersection(lane)
            let binary = LiveScreenClassicText.read(in: row, pixels: scan.pixels)
            let reading = binary.isEmpty ? LiveScreenClassicText.readPreservingShades(in: row, pixels: scan.pixels) : binary
            if let only = reading.first, reading.count == 1 {
                rows.append(only)
                recaptured.append(only.rect)
            }
        }
        rows.sort { $0.rect.midY < $1.rect.midY }
        guard rows.count >= 3, rows.allSatisfy({ $0.rect.minX <= body.minX + pitch * 0.8 }),
              let left = rows.first?.rect.minX,
              rows.allSatisfy({ abs($0.rect.minX - left) <= pitch * 0.38 }) else { return nil }
        let key = "list-\(Int(box.minX.rounded())),\(Int(box.minY.rounded()))"
        var items: [LiveScreenObservation] = []
        for line in rows {
            let offset = floor((line.rect.midY - panel.band.minY) / pitch)
            let row = CGRect(x: body.minX, y: panel.band.minY + offset * pitch, width: body.width, height: pitch)
            guard body.insetBy(dx: 0, dy: -scan.step * 2).contains(row),
                  !items.contains(where: { $0.bounds.intersects(row.insetBy(dx: 1, dy: 1)) }) else { return nil }
            let samples = [0.23, 0.50, 0.77].flatMap { fraction in
                columns.compactMap { scan.colour($0, row.minY + row.height * fraction) }
            }
            let checked = samples.count == 9 && samples.allSatisfy { $0.distance(to: panel.accent) <= 0.085 }
            let empty = samples.count == 9 && samples.allSatisfy { $0.distance(to: panel.fill) <= 0.075 }
            let hit = row.insetBy(dx: scan.step, dy: scan.step).intersection(line.rect)
            guard checked || empty, hit.width >= 4, hit.height >= 3 else { return nil }
            let labelled = panel.adjacent ? lines.first { candidate in
                let span = line.rect.intersection(candidate.rect)
                return row.contains(CGPoint(x: candidate.rect.midX, y: candidate.rect.midY))
                    && span.width >= line.rect.width * 0.72 && CGFloat(candidate.text.count) >= CGFloat(line.text.count) * 0.85
            } : nil
            var item = LiveScreenObservation(role: .listItem, label: labelled?.text ?? line.text, bounds: row, hitRect: hit,
                                             state: .init(isSelected: checked), parentKey: key)
            item.captionNeedsReview = (panel.adjacent || recaptured.contains(line.rect)) && !lines.contains {
                row.contains(CGPoint(x: $0.rect.midX, y: $0.rect.midY))
                    && $0.text.caseInsensitiveCompare(line.text) == .orderedSame
            }
            items.append(item)
        }
        let selectedCount = items.filter { $0.state.isSelected == true }.count
        guard selectedCount > 0 else { return nil }
        let heading = divider.flatMap { rail -> LiveScreenDetection.TextLine? in
            let header = CGRect(x: box.minX, y: box.minY, width: laneWidth, height: rail - box.minY)
            let labels = LiveScreenClassicText.read(in: header, pixels: scan.pixels)
            return labels.count == 1 ? labels.first : nil
        }
        let used = Set(lines.indices.filter { box.contains(CGPoint(x: lines[$0].rect.midX, y: lines[$0].rect.midY)) })
        return .init(observations: [.init(role: .list, label: heading?.text ?? "", bounds: box, key: key,
                                         multiSelect: selectedCount >= 2 ? true : nil, evidenceRect: heading?.rect)] + items, usedText: used, bounds: box)
    }
}
