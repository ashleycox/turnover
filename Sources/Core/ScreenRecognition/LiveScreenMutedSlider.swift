// SPDX-License-Identifier: GPL-3.0-or-later
import CoreGraphics
import Foundation

extension LiveScreenPixels {
    /// A neutral thumb can be too close to its background for Vision to find. In that case it parts
    /// the two thin rails. Verify both rails and a wider centre mark before offering a drag point.
    nonisolated func mutedSliders(in frame: CGRect, excluding existing: [CGRect]) -> [(LiveScreenSlider, CGRect)] {
        guard frame.height > 22, frame.width > 64 else { return [] }
        var result: [(LiveScreenSlider, CGRect)] = []
        let starts = frame.minX + 1
        let step = 3.0

        for y in stride(from: frame.minY + 11, to: frame.maxY - 11, by: 2) {
            guard !Task.isCancelled else { return [] }
            var start: CGFloat?
            var previous: (start: CGFloat, end: CGFloat)?
            for x in stride(from: starts, to: frame.maxX, by: step) {
                let positions = CGPoint(x: x, y: y)
                if railSample(at: positions) {
                    if start == nil { start = x }
                    continue
                }
                guard let first = start else { continue }
                start = nil
                let end = x - step
                guard end - first >= 27 else { continue }
                if let previous, (9...30).contains(first - previous.end), (60...420).contains(end - previous.start) {
                    let footprint = CGRect(x: previous.start, y: y - 10, width: end - previous.start, height: 20)
                    let known = existing.contains { $0.intersects(footprint) } || result.contains { $0.1.intersects(footprint) }
                    if !known, let slider = mutedSlider(left: previous, right: (first, end), y: y) {
                        result.append((slider, footprint))
                    }
                }
                previous = (first, end)
            }
        }
        return result
    }

    nonisolated private func railSample(at point: CGPoint) -> Bool {
        guard let center = colour(at: point),
              let above = colour(at: CGPoint(x: point.x, y: point.y - 9)),
              let below = colour(at: CGPoint(x: point.x, y: point.y + 9)) else { return false }
        return above.distance(to: below) <= 0.032 && center.distance(to: above) >= 0.055
    }

    nonisolated private func mutedSlider(left: (start: CGFloat, end: CGFloat), right: (start: CGFloat, end: CGFloat),
                                         y: CGFloat) -> LiveScreenSlider? {
        let sampleX = [(left.start + left.end) / 2, (right.start + right.end) / 2]
        let edges = sampleX.compactMap { x -> (top: CGFloat, bottom: CGFloat)? in
            guard let background = colour(at: CGPoint(x: x, y: y + 9)) else { return nil }
            let mark = stride(from: y - 8, through: y + 8, by: 1).filter { sy in
                colour(at: CGPoint(x: x, y: sy)).map { $0.distance(to: background) >= 0.055 } == true
            }
            guard let top = mark.first, let bottom = mark.last, top <= y, bottom >= y,
                  (2...8).contains(bottom - top), CGFloat(mark.count) == bottom - top + 1 else { return nil }
            return (top, bottom)
        }
        guard edges.count == 2, abs(edges[0].top - edges[1].top) <= 2,
              abs(edges[0].bottom - edges[1].bottom) <= 2 else { return nil }
        let centerY = ((edges[0].top + edges[1].top + edges[0].bottom + edges[1].bottom) / 4).rounded()
        let centerX = (left.end + right.start) / 2
        guard let background = colour(at: CGPoint(x: centerX, y: centerY - 10)),
              let below = colour(at: CGPoint(x: centerX, y: centerY + 10)),
              let thumb = colour(at: CGPoint(x: centerX, y: centerY)), background.distance(to: below) <= 0.032
        else { return nil }
        let rails = sampleX.compactMap { colour(at: CGPoint(x: $0, y: centerY)) }
        guard rails.count == 2, rails.allSatisfy({ $0.distance(to: thumb) >= 0.055 }) else { return nil }
        // The thumb must continue above and below the rails, with the same fill as its centre.
        guard [-5.0, 5.0].allSatisfy({ dy in
            let samples = (-2...2).compactMap { dx in colour(at: CGPoint(x: centerX + CGFloat(dx), y: centerY + dy)) }
            return samples.filter { $0.distance(to: background) >= 0.03 && $0.distance(to: thumb) <= 0.055 }.count >= 4
        }), let extent = track(from: left.start, to: right.end, y: centerY, background: background) else { return nil }
        return LiveScreenSlider(start: extent.start, end: extent.end, thumb: CGPoint(x: centerX, y: centerY))
    }
}
