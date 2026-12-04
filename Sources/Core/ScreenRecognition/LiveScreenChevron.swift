// SPDX-License-Identifier: GPL-3.0-or-later
import CoreGraphics
import Foundation

/// Measures two diagonal strokes converging at the bottom of a glyph.
nonisolated enum LiveScreenChevron {
    static func down(in area: CGRect, pixels: LiveScreenPixels, wide: Bool) -> CGRect? {
        let step = max(0.5, pixels.sampleSpacing)
        let xs = Array(stride(from: area.minX + step / 2, to: area.maxX, by: step))
        let ys = Array(stride(from: area.minY + step / 2, to: area.maxY, by: step))
        guard xs.count >= 5, ys.count >= 7 else { return nil }
        let rimPoints = xs.flatMap { [CGPoint(x: $0, y: ys[0]), CGPoint(x: $0, y: ys[ys.count - 1])] }
            + ys.flatMap { [CGPoint(x: xs[0], y: $0), CGPoint(x: xs[xs.count - 1], y: $0)] }
        let rim = rimPoints.compactMap(pixels.colour)
        guard rim.count == rimPoints.count else { return nil }
        let ordered = rim.sorted { $0.r + $0.g + $0.b < $1.r + $1.g + $1.b }
        let base = ordered[ordered.count / 2]
        guard rim.filter({ $0.distance(to: base) < 0.085 }).count * 5 >= rim.count * 4 else { return nil }
        let rows = ys.map { y in xs.indices.filter {
            pixels.colour(at: CGPoint(x: xs[$0], y: y)).map { $0.distance(to: base) >= 0.17 } == true
        } }
        guard let top = rows.firstIndex(where: { $0.count >= (wide ? 2 : 1) }), let bottom = rows.lastIndex(where: { !$0.isEmpty }),
              let first = rows.compactMap(\.first).min(), let last = rows.compactMap(\.last).max()
        else { return nil }
        let width = CGFloat(last - first + 1) * step, height = CGFloat(bottom - top + 1) * step
        let widths = wide ? 5.0...16.0 : 3.5...9.0
        let heights = wide ? 2.2...8.0 : 2.5...6.5
        let aspects = wide ? 1.45...4.4 : 1.25...2.2
        guard widths.contains(width), heights.contains(height), aspects.contains(width / height) else { return nil }
        let center = CGFloat(first + last) / 2
        let tip = Int(center.rounded())
        let active = rows[top...bottom]
        let endLength = max(1, active.count / 3)
        guard active.prefix(endLength).allSatisfy({ !$0.contains(tip) }), rows[bottom].contains(tip) else { return nil }
        let spans = active.compactMap { row -> Int? in
            guard let first = row.first, let last = row.last,
                  abs(CGFloat(first + last) / 2 - center) * step <= (wide ? 1.4 : 1) else { return nil }
            return last - first + 1
        }
        let edgeTolerance = wide ? Int((1 / step).rounded(.up)) : 1
        guard spans.count == active.count, zip(spans, spans.dropFirst()).allSatisfy({ $1 <= $0 + edgeTolerance }),
              spans.prefix(endLength).reduce(0, +) * 5 >= spans.suffix(endLength).reduce(0, +) * 8 else { return nil }
        return CGRect(x: xs[first] - step / 2, y: ys[top] - step / 2, width: width, height: height)
    }
}
